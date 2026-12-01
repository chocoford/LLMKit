import Foundation
import LLMCore
import Testing
@testable import LLMKit

@Suite("BYOK request isolation")
struct LLMBYOKTests {
    private let credentials = LLMBYOKCredentials(configuration: .openRouter, apiKey: "test-user-key")

    @Test("Auxiliary requests omit only search opt-in while retaining the key and connection")
    func auxiliarySearchCredentials() throws {
        let selected = LLMBYOKCredentials(configuration: try .dashScope.withWebSearch(), apiKey: "snapshotted-key")
        let auxiliary = try selected.withoutHostedSearch()
        #expect(selected.configuration.webSearch?.isEnabled == true)
        #expect(auxiliary.configuration.webSearch?.isEnabled == false)
        #expect(auxiliary.configuration.hasSameConnection(as: selected.configuration))
        #expect(try auxiliary.validatedAPIKey() == selected.validatedAPIKey())
    }

    @Test("Explicit search requires backend acknowledgement, never silently ignored", arguments: [false, true], [false, true])
    func hostedSearchAcknowledgement(acknowledged: Bool, streaming: Bool) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BYOKMetadataProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let networking = LLMNetworking(session: session)
        await networking.setToken(acknowledged ? "search-supported" : "old-server")
        let selected = LLMBYOKCredentials(configuration: try .openAI.withWebSearch(), apiKey: "synthetic-key")
        var received = 0
        do {
            if streaming {
                for try await event in try await networking.streamInference("/chat/stream", body: ["model": "any-model"], credentials: selected) {
                    if case .message = event { received += 1 }
                }
            } else {
                let response: APIResponse<ChatMessageContent> = try await networking.postInference("/chat",
                    body: ["model": "any-model"], credentials: selected)
                if response.data != nil { received += 1 }
            }
            #expect(acknowledged)
        } catch LLMError.server(let code, _) {
            #expect(!acknowledged && code == 501)
        }
        #expect(received == (acknowledged ? 1 : 0))
    }

    @Test("Model discovery does not require search acknowledgement")
    func discoveryDoesNotInvokeSearch() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BYOKMetadataProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let networking = LLMNetworking(session: session)
        let response: APIResponse<ChatMessageContent> = try await networking.postInference("/chat/models", body: ["probe": true],
            credentials: .init(configuration: try .openAI.withWebSearch(), apiKey: "synthetic-key"))
        #expect(response.data != nil)
    }

    @Test("Backend citations and tool meters need no search configuration or acknowledgement", arguments: [false, true])
    func upstreamMetadata(streaming: Bool) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BYOKMetadataProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let networking = LLMNetworking(session: session)
        await networking.setToken("app-token")
        let selected = LLMBYOKCredentials(configuration: .openAI, apiKey: "synthetic-key")
        var messages: [ChatMessageContent] = []
        if streaming {
            let stream = try await networking.streamInference("/chat/stream", body: ["model": "any-model"], credentials: selected)
            for try await event in stream {
                if case .message(let message) = event { messages.append(message) }
            }
        } else {
            let response: APIResponse<ChatMessageContent> = try await networking.postInference("/chat",
                body: ["model": "any-model"], credentials: selected)
            messages.append(try #require(response.data))
        }
        #expect(messages.count == 1)
        let message = try #require(messages.first)
        #expect(message.citations?.first?.url.absoluteString == "https://example.com/news")
        #expect(message.usageSummary.providerToolUsage?["web_search_requests"] == 2)
        #expect(message.usageSummary.tokens?.totalTokens == 3)
        #expect(message.usage == nil)
        let restored = try JSONDecoder().decode(ChatMessageContent.self, from: JSONEncoder().encode(message))
        #expect(restored.citations == message.citations)
        #expect(restored.inferenceUsage == message.inferenceUsage)
    }

    @Test("Keys travel in headers, never in the body, and don't replace app authentication")
    func credentialsStayOutOfBody() async throws {
        let networking = LLMNetworking()
        await networking.setToken("app-login-token")
        let request = try await networking.makeRequest(
            endpoint: "/chat", method: "POST", body: ["prompt": "hello"], credentials: credentials
        )
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer app-login-token")
        #expect(request.value(forHTTPHeaderField: "X-LLM-BYOK-Provider") == nil)
        #expect(try configuration(in: request) == .openRouter)
        #expect(request.value(forHTTPHeaderField: "X-LLM-BYOK-Key") == "test-user-key")
        #expect(request.url?.path == "/chat/byok")
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        let body = try #require(request.httpBody)
        #expect(!String(decoding: body, as: UTF8.self).contains("test-user-key"))

        let toolRequest = try await networking.makeRequest(
            endpoint: "/tools/web-search", method: "POST", body: ["arguments": "hello"]
        )
        #expect(toolRequest.value(forHTTPHeaderField: "X-LLM-BYOK-Key") == nil)
        #expect(toolRequest.value(forHTTPHeaderField: "X-LLM-BYOK-Configuration") == nil)
        let platformRequest = try await networking.makeRequest(endpoint: "/chat", method: "POST", body: ["prompt": "next"])
        #expect(platformRequest.value(forHTTPHeaderField: "X-LLM-BYOK-Key") == nil)
        #expect(platformRequest.value(forHTTPHeaderField: "X-LLM-BYOK-Configuration") == nil)
    }

    @Test("Only model endpoints can receive credentials", arguments: ["/auth/iap", "/tools/web-search", "/upload/r2-presign"])
    func rejectNonModelEndpoints(path: String) throws {
        var request = URLRequest(url: URL(string: "https://llm.chocoford.com\(path)")!)
        request.httpMethod = "POST"
        #expect(throws: LLMBYOKConfigurationError.self) { try credentials.apply(to: &request) }
    }

    @Test("Every inference method uses a route that old servers cannot platform-bill", arguments: [
        ("/chat", "/chat/byok"), ("/chat/stream", "/chat/byok/stream"), ("/chat/ask", "/chat/byok/ask"),
        ("/schemes/invoke", "/schemes/byok/invoke"), ("/schemes/stream", "/schemes/byok/stream")
    ])
    func dedicatedInferenceRoutes(endpoint: String, expectedPath: String) async throws {
        let request = try await LLMNetworking().makeRequest(
            endpoint: endpoint, method: "POST", body: ["prompt": "hello"], credentials: credentials
        )
        #expect(request.url?.path == expectedPath)
    }

    @Test("Empty and header-injection keys fail locally", arguments: ["", "  ", "key\r\nX-Other: value", String(repeating: "a", count: 4097)])
    func rejectInvalidKeys(key: String) throws {
        var request = URLRequest(url: URL(string: "https://llm.chocoford.com/chat/byok")!)
        request.httpMethod = "POST"
        let invalid = LLMBYOKCredentials(configuration: .openRouter, apiKey: key)
        #expect(throws: LLMBYOKConfigurationError.self) { try invalid.apply(to: &request) }
    }

    @Test("Plain HTTP is restricted to loopback development")
    func rejectInsecureTransport() throws {
        var remote = URLRequest(url: URL(string: "http://example.com/chat/byok")!)
        remote.httpMethod = "POST"
        #expect(throws: LLMBYOKConfigurationError.self) { try credentials.apply(to: &remote) }
        var local = URLRequest(url: URL(string: "http://127.0.0.1:8080/chat/byok")!)
        local.httpMethod = "POST"
        try credentials.apply(to: &local)
        #expect(local.value(forHTTPHeaderField: "X-LLM-BYOK-Key") == "test-user-key")
    }

    @Test("Credential descriptions are redacted")
    func redactedDescriptions() {
        #expect(!String(describing: credentials).contains("test-user-key"))
        #expect(!String(reflecting: credentials).contains("test-user-key"))
    }

    @Test("Each preset is just a connection configuration", arguments: LLMBYOKPreset.allCases)
    func providerHeaders(provider: LLMBYOKPreset) async throws {
        let networking = LLMNetworking()
        await networking.setToken("app-token")
        let request = try await networking.makeRequest(
            endpoint: "/chat", method: "POST", body: ["prompt": "hello"],
            credentials: .init(configuration: provider.configuration, apiKey: "synthetic-provider-key")
        )
        #expect(try configuration(in: request) == provider.configuration)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer app-token")
        #expect(!String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("synthetic-provider-key"))
    }

    @Test("A model-aware callback selects first-party keys without platform fallback")
    func modelAwareCredentials() async throws {
        let client = LLMClient(authProvider: NoAuthProvider(), byokModelCredentialsProvider: { model in
            switch model {
            case .gpt4o: return .init(configuration: .openAI, apiKey: "openai-test-key")
            case .claudeSonnet4_6: return .init(configuration: .anthropic, apiKey: "anthropic-test-key")
            case .gemini3FlashPreview: return .init(configuration: .gemini, apiKey: "gemini-test-key")
            default: throw LLMBYOKConfigurationError.invalidAPIKey
            }
        })
        #expect(try await client.inferenceCredentials(for: .gpt4o)?.configuration == .openAI)
        #expect(try await client.inferenceCredentials(for: .claudeSonnet4_6)?.configuration == .anthropic)
        #expect(try await client.inferenceCredentials(for: .gemini3FlashPreview)?.configuration == .gemini)
        do {
            _ = try await client.inferenceCredentials(for: .gpt35Turbo)
            Issue.record("A missing BYOK key must throw, not return platform mode")
        } catch LLMBYOKConfigurationError.invalidAPIKey {}
    }

    @Test("An explicit platform selection does not consult the legacy key callback")
    func modelCallbackTakesPrecedence() async throws {
        let client = LLMClient(
            authProvider: NoAuthProvider(),
            byokCredentialsProvider: { throw LLMBYOKConfigurationError.invalidAPIKey },
            byokModelCredentialsProvider: { _ in nil }
        )
        #expect(try await client.inferenceCredentials(for: .gpt4o) == nil)
    }

    @Test("A custom connection uses the same BYOK provider and never serializes its key")
    func customConfiguredProvider() async throws {
        let custom = LLMBYOKConfiguration(
            baseURL: URL(string: "https://gateway.example.com/v1/")!,
            defaultModel: "custom-model",
            modelMapping: .init(aliases: ["logical-model": "custom-model"])
        )
        let provider = LLMBYOKProvider(configuration: custom) { "custom-secret-key" }
        let client = LLMClient(authProvider: NoAuthProvider(), byokProvider: provider)
        let credentials = try #require(try await client.inferenceCredentials(for: .other("logical-model")))
        let request = try await LLMNetworking().makeRequest(
            endpoint: "/chat", method: "POST", body: ["model": "logical-model"], credentials: credentials
        )
        #expect(try configuration(in: request) == custom)
        #expect(request.url?.host != custom.baseURL.host) // Always sent to our backend.
        #expect(request.value(forHTTPHeaderField: "X-LLM-BYOK-Key") == "custom-secret-key")
        #expect(!String(decoding: try JSONEncoder().encode(custom), as: UTF8.self).contains("custom-secret-key"))
        #expect(!String(reflecting: provider).contains("custom-secret-key"))
    }

    @Test("Unknown model IDs stay in the request and are not replaced by platform defaults")
    func unrestrictedModelRequest() async throws {
        let model = SupportedModel.other("future-family/model-v99:preview")
        let client = LLMClient(authProvider: NoAuthProvider(), byokProvider: .init(configuration: .openAI) { "synthetic-key" })
        let credentials = try #require(try await client.inferenceCredentials(for: model))
        let request = try await LLMNetworking().makeRequest(
            endpoint: "/chat", method: "POST", body: ["model": model.rawValue], credentials: credentials
        )
        let body = try #require(request.httpBody)
        let payload = try JSONDecoder().decode([String: String].self, from: body)
        #expect(payload["model"] == model.rawValue)
        #expect(request.url?.path == "/chat/byok")
        #expect(try configuration(in: request) == .openAI)
    }

    private func configuration(in request: URLRequest) throws -> LLMBYOKConfiguration {
        let encoded = try #require(request.value(forHTTPHeaderField: "X-LLM-BYOK-Configuration"))
        let data = try #require(Data(base64Encoded: encoded))
        return try JSONDecoder().decode(LLMBYOKConfiguration.self, from: data)
    }

    @Test("An SSE error is thrown even after HTTP 200")
    func streamFailureIsNotASuccessfulPartialAnswer() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BYOKStreamErrorProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let networking = LLMNetworking(session: session)
        let stream = try await networking.streamInference("/chat/stream", body: ["prompt": "hello"], credentials: credentials)
        do {
            for try await _ in stream {
                Issue.record("The error frame must not be emitted as a chat message")
            }
            Issue.record("Expected the BYOK SSE error to terminate with an error")
        } catch LLMError.server(let code, let message) {
            #expect(code == 502)
            #expect(message == "Your BYOK OpenRouter account has insufficient credits.")
        }
    }

    @Test("Partial text/tool arguments and an unterminated DONE frame must not succeed", arguments: [
        BYOKStreamFixture.partialText, .partialTool, .truncatedDone, .unterminatedDone, .empty
    ])
    func prematureEOFIsAnError(fixture: BYOKStreamFixture) async throws {
        let session = fixtureSession()
        defer { session.invalidateAndCancel() }
        let stream = try await fixtureStream(fixture, session: session)
        var received: [ChatMessageContent] = []
        do {
            for try await frame in stream {
                if case .message(let message) = frame { received.append(message) }
            }
            Issue.record("A missing completion marker must not be accepted as success")
        } catch LLMError.network(let underlying) {
            #expect(underlying as? LLMStreamError == .interruptedStream)
        }
        #expect(received.count == (fixture == .empty ? 0 : 1))
        if fixture == .partialTool {
            #expect(received.first?.toolCalls?.first?.arguments == #"{"ops":"#)
        }
    }

    @Test("Damaged frames fail even when followed by DONE", arguments: [
        BYOKStreamFixture.invalidJSON, .invalidSchema, .invalidSSE, .invalidUTF8
    ])
    func damagedFramesAreNotSkipped(fixture: BYOKStreamFixture) async throws {
        let session = fixtureSession()
        defer { session.invalidateAndCancel() }
        let stream = try await fixtureStream(fixture, session: session)
        var received = 0
        do {
            for try await _ in stream { received += 1 }
            Issue.record("A damaged frame must not be skipped to reach DONE")
        } catch LLMError.decoding(let underlying) {
            #expect(underlying as? LLMStreamError == .invalidFrame)
        }
        #expect(received == 1)
    }

    @Test("A complete DONE frame succeeds, including byte-sized transport chunks", arguments: [
        BYOKStreamFixture.complete, .chunkedComplete
    ])
    func completedStreamSucceeds(fixture: BYOKStreamFixture) async throws {
        let session = fixtureSession()
        defer { session.invalidateAndCancel() }
        let stream = try await fixtureStream(fixture, session: session)
        var received = 0
        for try await _ in stream { received += 1 }
        #expect(received == 1)
    }

    @Test("Platform streams retain their legacy EOF compatibility")
    func platformEOFRemainsCompatible() async throws {
        let session = fixtureSession()
        defer { session.invalidateAndCancel() }
        let stream = try await fixtureStream(.partialText, session: session, byok: false)
        var received = 0
        for try await _ in stream { received += 1 }
        #expect(received == 1)
    }

    @Test("New platform scheme streams require DONE too", arguments: [BYOKStreamFixture.partialText, .invalidJSON, .complete])
    func strictPlatformSchemeStream(fixture: BYOKStreamFixture) async throws {
        let session = fixtureSession()
        defer { session.invalidateAndCancel() }
        let stream = try await fixtureStream(fixture, session: session, byok: false, endpoint: "/schemes/stream")
        do {
            for try await _ in stream {}
            #expect(fixture == .complete)
        } catch LLMError.network(let underlying) {
            #expect(fixture == .partialText)
            #expect(underlying as? LLMStreamError == .interruptedStream)
            #expect(LLMError.network(underlying: underlying).localizedDescription == underlying.localizedDescription)
        } catch LLMError.decoding(let underlying) {
            #expect(fixture == .invalidJSON)
            #expect(underlying as? LLMStreamError == .invalidFrame)
        }
    }

    @Test("Shared stream failures have billing-neutral presentation without transport prefixes", arguments: [
        LLMStreamError.interruptedStream, .invalidFrame
    ])
    func sharedStreamErrorPresentation(failure: LLMStreamError) {
        let error: LLMError = failure == .interruptedStream
            ? .network(underlying: failure) : .decoding(underlying: failure)
        #expect(error.localizedDescription == failure.localizedDescription)
        #expect(!error.localizedDescription.contains("BYOK"))
        #expect(!error.localizedDescription.contains("Network error:"))
        #expect(!error.localizedDescription.contains("Decoding failed:"))
    }

    @Test("Direct mode rejects server schemes before reading any provider key")
    func directRejectsSchemes() async throws {
        let client = LLMClient(directBYOK: .init(configuration: .openAI) { throw LLMBYOKConfigurationError.invalidAPIKey })
        do {
            _ = try await client.getSchemes()
            Issue.record("Direct must never query server schemes")
        } catch is LLMDirectError {}
        do {
            _ = try await client.invokeScheme(.init(schemeID: "feature"), billing: .byok(model: .other("own-model")), metadata: EmptyMetadata())
            Issue.record("Direct must never invoke server schemes")
        } catch is LLMDirectError {}
    }

    @Test("Explicit Scheme BYOK cannot use a nil credential callback as platform fallback")
    func schemeRequiresBYOKKey() async throws {
        let client = LLMClient(authProvider: NoAuthProvider(), byokModelCredentialsProvider: { _ in nil })
        do {
            _ = try await client.invokeScheme(.init(schemeID: "feature"), billing: .byok(model: .other("own-model")), metadata: EmptyMetadata())
            Issue.record("A missing key must fail before network/upload")
        } catch LLMBYOKConfigurationError.providerRequired {}
    }

    @Test("SSE comments, multiline data and standard line endings are supported", arguments: ["\n", "\r\n", "\r"])
    func validFraming(lineEnding: String) throws {
        let lines = [": heartbeat", "", "data:{\"id\":\"m\",", "data: \"content\":\"你好\"}", "", "data: [DONE]", "", ""]
        var decoder = LLMServerStreamDecoder<ChatMessageContent>()
        var received: [ChatMessageContent] = []
        for byte in lines.joined(separator: lineEnding).utf8 {
            if decoder.isComplete { break }
            if let message = try decoder.append(byte) { received.append(message) }
        }
        try decoder.validateEnd()
        #expect(received.count == 1)
        #expect(received.first?.content == "你好")
    }

    private func fixtureSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BYOKFixtureProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func fixtureStream(
        _ fixture: BYOKStreamFixture,
        session: URLSession,
        byok: Bool = true,
        endpoint: String = "/chat/stream"
    ) async throws -> AsyncThrowingStream<StreamChatResponse, Error> {
        let networking = LLMNetworking(session: session)
        await networking.setToken(fixture.rawValue)
        return try await networking.streamInference(
            endpoint, body: ["prompt": "hello"], credentials: byok ? credentials : nil
        )
    }
}

enum BYOKStreamFixture: String, Sendable {
    case partialText, partialTool, truncatedDone, unterminatedDone, empty
    case invalidJSON, invalidSchema, invalidSSE, invalidUTF8
    case complete, chunkedComplete

    var chunks: [Data] {
        let text = Data("data: {\"id\":\"m\",\"role\":\"assistant\",\"content\":\"部分回答\"}\n\n".utf8)
        let done = Data("data: [DONE]\n\n".utf8)
        switch self {
        case .partialText: return [text]
        case .partialTool:
            let tool = #"{"id":"m","role":"assistant","toolCalls":[{"id":"call_1","name":"adjust_elements","arguments":"{\"ops\":"}]}"#
            return [Data("data: \(tool)\n\n".utf8)]
        case .truncatedDone: return [text, Data("data: [DON".utf8)]
        case .unterminatedDone: return [text, Data("data: [DONE]\n".utf8)]
        case .empty: return []
        case .invalidJSON: return [text, Data("data: {broken\n\n".utf8), done]
        case .invalidSchema: return [text, Data("data: {\"unexpected\":true}\n\n".utf8), done]
        case .invalidSSE: return [text, Data("dtaa: {}\n\n".utf8), done]
        case .invalidUTF8: return [text, Data("data: ".utf8) + Data([0xff, 10, 10]), done]
        case .complete: return [text, done]
        case .chunkedComplete: return (text + done).map { Data([$0]) }
        }
    }
}

private final class BYOKFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "Authorization")?.dropFirst("Bearer ".count),
              let fixture = BYOKStreamFixture(rawValue: String(token)) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in fixture.chunks { client?.urlProtocol(self, didLoad: chunk) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class BYOKStreamErrorProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let frame = "event: error\ndata: {\"error\":{\"code\":502,\"message\":\"Your BYOK OpenRouter account has insufficient credits.\"}}\n\n"
        client?.urlProtocol(self, didLoad: Data(frame.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class BYOKMetadataProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let message = #"{"id":"r","role":"assistant","content":"Answer","citations":[{"url":"https://example.com/news","title":"News"}],"inferenceUsage":[{"id":"usage-r","billingSource":"byok","purpose":"chat","tokens":{"prompt_tokens":1,"completion_tokens":2,"total_tokens":3},"isComplete":true,"providerToolUsage":{"web_search_requests":2}}]}"#
        let streaming = request.url?.path.hasSuffix("/stream") == true
        var headers = ["Content-Type": streaming ? "text/event-stream" : "application/json"]
        if request.value(forHTTPHeaderField: "Authorization") == "Bearer search-supported" {
            headers[LLMBYOKWebSearch.acknowledgementHeader] = LLMBYOKWebSearch.Adapter.openAI.rawValue
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body = streaming ? "data: \(message)\n\ndata: [DONE]\n\n" : "{\"data\":\(message)}"
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
