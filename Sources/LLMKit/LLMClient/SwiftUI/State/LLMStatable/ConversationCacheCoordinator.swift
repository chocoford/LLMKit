import Foundation

/// Main-actor bookkeeping only; it is not observable or persisted conversation state.
@MainActor
final class ConversationCacheCoordinator {
    var refreshTask: Task<Void, Never>?
    var refreshID: UUID?
    private(set) var sourceID = UUID()
    private(set) var operationCount = 0
    private(set) var operationRevision: UInt64 = 0
    private var protectedIDs: Set<String> = []
    var needsRefresh = false
    var isRefreshScheduled = false

    func beginOperation(protecting ids: [String]) {
        protectedIDs.formUnion(ids)
        operationCount += 1
        operationRevision &+= 1
    }

    func endOperation(protecting ids: [String]) {
        protectedIDs.formUnion(ids)
        operationCount -= 1
        operationRevision &+= 1
    }

    func takeRefreshProtection() -> Set<String> {
        let result = protectedIDs
        protectedIDs.removeAll()
        return result
    }

    func clearProtectionIfIdle() {
        guard operationCount == 0, refreshTask == nil, !needsRefresh else { return }
        protectedIDs.removeAll()
    }

    func invalidateSource() {
        sourceID = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        refreshID = nil
        needsRefresh = false
        isRefreshScheduled = false
        clearProtectionIfIdle()
    }
}

extension LLMStatable {
    /// Do not replace/reorder the collection across an operation's suspension points.
    /// Nested send/overflow work shares this reservation; cancellation still unwinds it.
    func withConversationCache<Result>(operation: @MainActor () async throws -> Result) async throws -> Result {
        try Task.checkCancellation()
        while true {
            if case .loaded = conversations { break }
            await _refreshConversations()
            try Task.checkCancellation()
            if case .loaded = conversations { break }
            // The provider may have changed while an older shared read was awaited.
            if conversationCache.refreshTask != nil { continue }
            if let error = conversations.error { throw error }
            throw ConversationNotReadyError()
        }

        conversationCache.beginOperation(protecting: conversations.value?.map(\.id) ?? [])
        defer {
            conversationCache.endOperation(protecting: conversations.value?.map(\.id) ?? [])
            conversationCache.clearProtectionIfIdle()
            refreshConversationCacheIfIdle()
        }
        return try await operation()
    }

    func refreshConversationCacheIfIdle() {
        guard conversationCache.needsRefresh, conversationCache.operationCount == 0,
              conversationCache.refreshTask == nil, !conversationCache.isRefreshScheduled else { return }
        let sourceID = conversationCache.sourceID
        conversationCache.isRefreshScheduled = true
        Task { [weak self] in
            guard let self, self.conversationCache.sourceID == sourceID else { return }
            self.conversationCache.isRefreshScheduled = false
            guard self.conversationCache.needsRefresh else { return }
            await self._refreshConversations()
        }
    }
}
