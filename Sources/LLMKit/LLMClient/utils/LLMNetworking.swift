//
//  LLMNetworking.swift
//  LLMKit
//
//  Created by Chocoford on 9/12/25.
//

import Foundation
import LLMCore
import Logging

private struct EmptyBody: Encodable {}

public actor LLMNetworking {
    private let id = UUID()
    private let baseURL: URL
    private let session: URLSession
    private let permitsServerRequests: Bool
    private(set) var token: String?
    
    private let logger = Logger(label: "LLMNetworking")
    
    public init(
        session: URLSession = .shared
    ) {
#if DEBUG
        self.baseURL = URL(string: "http://127.0.0.1:8080")!
#else
        self.baseURL = URL(string: "https://llm.chocoford.com")!
#endif
        self.session = session
        self.permitsServerRequests = true
    }

    #if DEBUG
    public init(
        baseURL: URL,
        session: URLSession = .shared
    ) {
        self.baseURL = baseURL
        self.session = session
        self.permitsServerRequests = true
    }
    #endif

    /// Defence in depth: even an accidentally registered backend tool must not send a request.
    init(serverRequestsDisabled: Void) {
        self.baseURL = URL(string: "https://llm.chocoford.com")!
        self.session = .shared
        self.permitsServerRequests = false
    }
    
    let jsonDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    // 设置 / 更新 token（由 AuthManager 调用）
    public func setToken(_ token: String?) {
        self.token = token
    }

    // GET 请求
    public func get<T: Decodable>(
        _ endpoint: String
    ) async throws -> T {
        let body: EmptyBody? = nil
        let request = try makeRequest(endpoint: endpoint, method: "GET", body: body)
        let (data, response) = try await session.data(for: request)
        try validate(response: response, data: data)
        return try decode(T.self, from: data)
    }

    // POST 请求
    public func post<T: Encodable, U: Decodable>(
        _ endpoint: String,
        body: T,
    ) async throws -> U {
        let request = try makeRequest(endpoint: endpoint, method: "POST", body: body)
        let (data, response) = try await session.data(for: request)
        try validate(response: response, data: data)
        return try decode(U.self, from: data)
    }

    func postInference<T: Encodable, U: Decodable>(
        _ endpoint: String,
        body: T,
        credentials: LLMBYOKCredentials?
    ) async throws -> U {
        let request = try makeRequest(endpoint: endpoint, method: "POST", body: body, credentials: credentials)
        let delegate: (any URLSessionTaskDelegate)? = credentials == nil ? nil : LLMBYOKRedirectDelegate()
        let (data, response) = try await session.data(for: request, delegate: delegate)
        try validate(response: response, data: data)
        if request.url?.path.hasSuffix("/models") != true {
            try Self.validateSearchAcknowledgement(response, expected: credentials?.configuration.webSearch)
        }
        return try decode(U.self, from: data)
    }

    public func delete<T: Encodable>(
        _ endpoint: String,
        body: T
    ) async throws {
        let request = try makeRequest(endpoint: endpoint, method: "DELETE", body: body)
        let (data, response) = try await session.data(for: request)
        try validate(response: response, data: data)
    }
    
    // MARK: - 新增: 流式请求
    public func stream<T: Encodable>(
        _ endpoint: String,
        body: T
    ) throws -> AsyncThrowingStream<StreamChatResponse, Error> {
        let request = try makeRequest(endpoint: endpoint, method: "POST", body: body)
        return responseStream(for: request)
    }

    func streamInference<T: Encodable>(
        _ endpoint: String,
        body: T,
        credentials: LLMBYOKCredentials?
    ) throws -> AsyncThrowingStream<StreamChatResponse, Error> {
        let request = try makeRequest(endpoint: endpoint, method: "POST", body: body, credentials: credentials)
        return responseStream(for: request, expectedSearch: credentials?.configuration.webSearch)
    }

    private func responseStream(for request: URLRequest, expectedSearch: LLMBYOKWebSearch? = nil) -> AsyncThrowingStream<StreamChatResponse, Error> {
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    let usesBYOK = request.value(forHTTPHeaderField: "X-LLM-BYOK-Key") != nil
                    let delegate: (any URLSessionTaskDelegate)? = usesBYOK ? LLMBYOKRedirectDelegate() : nil
                    let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
                    defer { bytes.task.cancel() }
                    if let http = response as? HTTPURLResponse,
                       !(200..<300).contains(http.statusCode) {
                        // 非 2xx: 把 body 收完(错误响应通常很短的 JSON)再抛 LLMError,
                        // 这样 402 / 401 / 429 等都能被调用方按 case 区分,
                        // 且能拿到服务端 reason 用于日志。
                        var bodyData = Data()
                        for try await byte in bytes {
                            bodyData.append(byte)
                            if bodyData.count > 64 * 1024 { break }   // 4xx/5xx body 不应这么大
                        }
                        throw LLMError.fromHTTP(statusCode: http.statusCode, body: bodyData)
                    }
                    try Self.validateSearchAcknowledgement(response, expected: expectedSearch)

                    if usesBYOK || request.url?.path == "/schemes/stream" {
                        var decoder = LLMServerStreamDecoder<StreamChatResponse>()
                        for try await byte in bytes {
                            if let decoded = try decoder.append(byte) {
                                continuation.yield(decoded)
                            }
                            if decoder.isComplete { break }
                        }
                        try Task.checkCancellation()
                        try decoder.validateEnd()
                        continuation.finish()
                        return
                    }

                    // Preserve the existing EOF/decode tolerance for platform-billed streams.
                    for try await line in bytes.lines {
                        // print("Received line: \(line)")
                        if line.hasPrefix("data: ") {
                            let jsonPart = String(line.dropFirst(6))
                            if jsonPart == "[DONE]" {
                                continuation.finish()
                                break
                            }

                            // 尝试解码成目标类型
                            if !jsonPart.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                let data = jsonPart.data(using: .utf8) {
                                if let failure = try? JSONDecoder().decode(LLMStreamErrorEnvelope.self, from: data) {
                                    throw LLMError.fromHTTP(statusCode: failure.error.code, body: data)
                                }
                                do {
                                    let decoded = try JSONDecoder().decode(StreamChatResponse.self, from: data)
                                    continuation.yield(decoded)
                                } catch {
                                    print(error)
                                    continue
                                }
                            }
                        } else {

                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            // Consumer 释放 stream 时取消 producer。producer 内的 URLSession.bytes 是
            // cancellation-aware 的, Task.cancel 后它会立刻关 SSE 连接, 服务端
            // onTermination 接力关 OpenRouter, 整条链路停。
            continuation.onTermination = { @Sendable _ in
                producer.cancel()
            }
        }
    }

    // MARK: - Helpers
    private static func validateSearchAcknowledgement(_ response: URLResponse, expected: LLMBYOKWebSearch?) throws {
        guard let expected, expected.isEnabled else { return }
        guard (response as? HTTPURLResponse)?.value(forHTTPHeaderField: LLMBYOKWebSearch.acknowledgementHeader) == expected.adapter.rawValue else {
            throw LLMError.server(statusCode: 501, message: "This LLMServer version did not acknowledge upstream web search. The request may already have incurred upstream charges. No fallback was attempted.")
        }
    }

    private func decode<T: Decodable>(
        _ type: T.Type,
        from data: Data
    ) throws -> T {
        do {
            return try jsonDecoder.decode(type, from: data)
        } catch {
            // 记录原始 JSON 以便调试
            if let jsonString = String(data: data, encoding: .utf8) {
                logger.error("Failed to decode \(String(describing: type)). Raw JSON: \(jsonString)")
            } else {
                logger.error("Failed to decode \(String(describing: type)). Could not convert data to string.")
            }
            throw error
        }
    }

    
    func makeRequest<T: Encodable>(
        endpoint: String,
        method: String,
        body: T? = nil,
        credentials: LLMBYOKCredentials? = nil
    ) throws -> URLRequest {
        guard permitsServerRequests else { throw LLMDirectError.unsupportedCapability("LLMServer endpoints") }
        let resolvedEndpoint: String
        if credentials != nil {
            // An old server must return 404, never ignore the headers and bill its own key.
            let byokEndpoints = [
                "/chat": "/chat/byok", "/chat/stream": "/chat/byok/stream",
                "/chat/ask": "/chat/byok/ask", "/chat/models": "/chat/byok/models",
                "/schemes/invoke": "/schemes/byok/invoke", "/schemes/stream": "/schemes/byok/stream"
            ]
            guard let byokEndpoint = byokEndpoints[endpoint] else {
                throw LLMBYOKConfigurationError.unsupportedEndpoint
            }
            resolvedEndpoint = byokEndpoint
        } else {
            resolvedEndpoint = endpoint
        }
        guard let url = URL(string: resolvedEndpoint, relativeTo: baseURL) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        // print("[LLMNetworking<\(id)>] makeRequest to:", url.absoluteString, "token: ", token)
        if let token {
            request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        
        if let body = body {
            request.httpBody = try JSONEncoder().encode(body)
        }
        try credentials?.apply(to: &request)
        return request
    }

    private func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        if !(200..<300).contains(http.statusCode) {
            throw LLMError.fromHTTP(statusCode: http.statusCode, body: data)
        }
    }
}

/// Never forward a user's credential to a redirect destination.
private final class LLMBYOKRedirectDelegate: NSObject, URLSessionDataDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        willCacheResponse proposedResponse: CachedURLResponse,
        completionHandler: @escaping @Sendable (CachedURLResponse?) -> Void
    ) {
        completionHandler(nil)
    }
}
