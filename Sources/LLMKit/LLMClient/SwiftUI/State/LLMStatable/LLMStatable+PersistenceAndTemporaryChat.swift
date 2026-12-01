//
//  LLMStatable+PersistenceAndTemporaryChat.swift
//  LLMKit
//

import Foundation
import StoreKit
import LLMCore
import Logging
import ChocofordEssentials

extension LLMStatable {
    func _refreshConversations() async {
        let cache = conversationCache
        guard cache.operationCount == 0 else {
            cache.needsRefresh = true
            return
        }
        if let task = cache.refreshTask {
            await task.value
            return
        }
        guard let persistenceProvider else {
            cache.needsRefresh = false
            _ = cache.takeRefreshProtection()
            self.conversations.setAsLoaded(self.conversations.value ?? [])
            return
        }

        let previous = conversations.value
        // Only initial restoration blocks use. A background refresh (or its failure)
        // must not invalidate an already usable collection.
        if let previous {
            if case .loaded = conversations {} else { conversations.setAsLoaded(previous) }
        } else {
            conversations.setIsLoading()
        }
        let sourceID = cache.sourceID
        let refreshID = UUID()
        let revision = cache.operationRevision
        let protectedIDs = cache.takeRefreshProtection()
        cache.needsRefresh = false
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if cache.refreshID == refreshID {
                    cache.refreshTask = nil
                    cache.refreshID = nil
                    cache.clearProtectionIfIdle()
                    self.refreshConversationCacheIfIdle()
                }
            }
            self.logger.info("Refreshing conversations from persistence provider")
            do {
                let restored = try await persistenceProvider.restoreConversations()
                guard !Task.isCancelled, cache.sourceID == sourceID else { return }
                guard cache.operationCount == 0, cache.operationRevision == revision,
                      self.conversations.value == previous else {
                    // Includes newly inserted/deleted conversations, titles, usage and
                    // streamed messages. Never merge an old storage snapshot into them.
                    // Do not automatically re-read here: local state may contain a
                    // partial reply/error that intentionally has not been persisted.
                    return
                }
                if protectedIDs.isEmpty {
                    self.conversations.setAsLoaded(restored)
                } else {
                    // A deferred read can discover other saved conversations, but
                    // must not roll back the records just used by a local operation.
                    // This also preserves partial replies/usage after a failed write,
                    // and excludes deleted IDs even if storage deletion failed.
                    let live = self.conversations.value?.filter { protectedIDs.contains($0.id) } ?? []
                    self.conversations.setAsLoaded(live + restored.filter { !protectedIDs.contains($0.id) })
                }
            } catch {
                guard cache.sourceID == sourceID else { return }
                if self.conversations.value != nil {
                    self.logger.warning("Conversation refresh failed; keeping the current conversation cache.")
                } else {
                    self.conversations.setAsFailed(error)
                }
            }
        }
        cache.refreshID = refreshID
        cache.refreshTask = task
        await task.value
    }
    
    @discardableResult
    func _temporaryChat(
        model: SupportedModel,
        messages: [ChatMessage],
        stream: Bool = true,
        onUpdate: @escaping (_ message: ChatMessage) async throws -> Void,
        onFirstReply: @escaping (_ message: ChatMessage) async throws -> Void,
    ) async throws -> ChatMessage {
        let client = llmClient
        if stream {
            let stream = try await client.streamChat(
                model: model,
                messages: messages.contentMessages
            )
            var resMessage: ChatMessage?
            for try await result in stream {
                print("[_temporaryChat] Received stream result: \(String(describing: result).prefix(1024))")
                switch result {
                    case .message(let result):
                        if client.isDirectBYOK {
                            // Direct emits cumulative native-tool snapshots, not text deltas.
                            let isFirstReply = resMessage == nil
                            resMessage = .content(result)
                            if isFirstReply { try await onFirstReply(resMessage!) }
                        } else if case .content(let partial) = resMessage {
                            let newContent = (partial.content ?? "") + (result.content ?? "")
                            resMessage?.content = newContent
                            if var message = resMessage, case .content(var content) = message {
                                for record in result.inferenceUsage ?? [] { content.recordInferenceUsage(record) }
                                content.mergeCitations(result.citations ?? [])
                                message = .content(content)
                                resMessage = message
                            }
                        } else {
                            resMessage = ChatMessage.content(result)
                            try await onFirstReply(resMessage!)
                        }
                    case .settlement(let creditsResult):
                        resMessage?.usage = creditsResult
                        // update credits
                        self.updateCreditsInfo(CreditsInfo(
                            balance: creditsResult.remains,
                            periodicCredits: nil,
                            purchasedCredits: 0
                        ))
                }
                if let resMessage {
                    try await onUpdate(resMessage)
                }
            }
            try Task.checkCancellation()
            guard resMessage != nil else {
                logger.error("No response message received in streaming")
                throw NSError() // Should never called
            }
            return resMessage!
        } else {
            let result = try await client.chat(model: model, messages: messages.contentMessages)
            if let error = result.error { throw LLMError.server(statusCode: error.code, message: error.message) }
            guard var content = result.data else { throw LLMError.server(statusCode: 502, message: "No response received") }
            if content.inferenceUsage == nil {
                content.inferenceUsage = [.init(responseID: content.id, modelID: model.rawValue,
                    tokens: result.usage, isComplete: true)]
            }
            if let credits = result.credits {
                content.usage = credits
                self.updateCreditsInfo(CreditsInfo(balance: credits.remains, periodicCredits: nil, purchasedCredits: 0))
            }
            let message = ChatMessage.content(content)
            try await onFirstReply(message)
            try await onUpdate(message)
            return message
        }
    }

    /// Metadata only: auxiliaries reuse existing message persistence without new store actions.
    func recordAuxiliaryUsage(_ records: [LLMInferenceUsage], in conversationID: String, messageID: String) async throws {
        guard !records.isEmpty else { return }
        // Already incurred accounting must survive cancellation of the caller's run.
        try await Task { @MainActor in
            try await self.withConversationCache {
                try await self._recordAuxiliaryUsage(records, in: conversationID, messageID: messageID)
            }
        }.value
    }

    private func _recordAuxiliaryUsage(_ records: [LLMInferenceUsage], in conversationID: String, messageID: String) async throws {
        guard let index = conversations.value?.firstIndex(where: { $0.id == conversationID }),
              let messageIndex = conversations.value?[index].messages.firstIndex(where: { $0.id == messageID }),
              case .content(var content) = conversations.value![index].messages[messageIndex] else { return }
        for record in records { content.recordInferenceUsage(record) }
        let message = ChatMessage.content(content)
        conversations.transform { $0[index].messages[messageIndex] = message }
        try await persistenceProvider?.updateConversation(action: .update(conversationID, .update(message)))
    }
}
