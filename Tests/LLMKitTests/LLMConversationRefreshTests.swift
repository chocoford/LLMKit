import Foundation
import Testing
import LLMCore
@testable import LLMKit

#if DEBUG && canImport(SwiftUI)
@MainActor
@Suite("Conversation cache refresh coordination")
struct LLMConversationRefreshTests {
    @Test("Background reads keep loaded history usable and share one read", arguments: ConversationRefreshTestStateKind.allCases)
    func backgroundRefresh(kind: ConversationRefreshTestStateKind) async throws {
        let conversation = sampleConversation()
        let persistence = ConversationRefreshTestStore([conversation])
        let state = makeConversationRefreshTestState(kind, persistence: persistence)
        await state.refreshConversations()
        let blocked = await persistence.pauseNextRestore()
        let first = Task { await state.refreshConversations() }
        await blocked.entered.wait()
        defer { Task { await blocked.release.signal() } }

        #expect(state.conversations.state == .loaded)
        #expect(state.conversations.value == [conversation])
        // This child can only release the read after the second caller has joined it.
        let release = Task {
            #expect(await persistence.readCount == 2)
            await blocked.release.signal()
        }
        await state.refreshConversations()
        await first.value
        await release.value
        #expect(await persistence.readCount == 2)
        #expect(state.conversations.state == .loaded)
        #expect(state.conversationCache.refreshTask == nil)
    }

    @Test("A stale snapshot never overwrites local messages, titles, additions or deletions", arguments: ConversationRefreshTestStateKind.allCases)
    func staleSnapshot(kind: ConversationRefreshTestStateKind) async throws {
        let first = sampleConversation(id: "first")
        let deleted = sampleConversation(id: "deleted")
        let persistence = ConversationRefreshTestStore([first, deleted])
        let state = makeConversationRefreshTestState(kind, persistence: persistence)
        await state.refreshConversations()
        let blocked = await persistence.pauseNextRestore()
        let refresh = Task { await state.refreshConversations() }
        await blocked.entered.wait()
        defer { Task { await blocked.release.signal() } }

        state.conversations.transform {
            $0[0].title = "Locally renamed"
            $0[0].messages.append(.content(.init(role: .assistant, content: "Live partial reply")))
            $0.removeAll { $0.id == deleted.id }
            $0.insert(sampleConversation(id: "new"), at: 0)
        }
        let expected = state.conversations.value
        await blocked.release.signal()
        await refresh.value
        #expect(state.conversations.value == expected)
        #expect(state.conversations.state == .loaded)
        #expect(await persistence.readCount == 2)
    }

    @Test("Refreshes requested inside nested operations coalesce until the outer operation exits", arguments: ConversationRefreshTestStateKind.allCases)
    func deferredRefresh(kind: ConversationRefreshTestStateKind) async throws {
        let conversation = sampleConversation()
        let persistence = ConversationRefreshTestStore([conversation])
        let state = makeConversationRefreshTestState(kind, persistence: persistence)
        await state.refreshConversations()
        let blocked = await persistence.pauseNextRestore()
        defer { Task { await blocked.release.signal() } }

        try await state.withConversationCache {
            await state.refreshConversations()
            try await state.withConversationCache {
                await state.refreshConversations()
            }
            #expect(await persistence.readCount == 1)
            #expect(state.conversations.state == .loaded)
            #expect(state.conversationCache.operationCount == 1)
        }
        await blocked.entered.wait()
        #expect(await persistence.readCount == 2)
        let refresh = try #require(state.conversationCache.refreshTask)
        await blocked.release.signal()
        await refresh.value
        #expect(state.conversationCache.operationCount == 0)
        #expect(state.conversationCache.refreshTask == nil)
        #expect(state.conversations.value == [conversation])
    }

    @Test("An earlier read cannot reorder history while an operation is suspended", arguments: ConversationRefreshTestStateKind.allCases)
    func refreshFinishesDuringOperation(kind: ConversationRefreshTestStateKind) async throws {
        let conversation = sampleConversation()
        let persistence = ConversationRefreshTestStore([conversation])
        let state = makeConversationRefreshTestState(kind, persistence: persistence)
        await state.refreshConversations()
        await persistence.replaceSaved([sampleConversation(id: "other"), conversation])
        let blocked = await persistence.pauseNextRestore()
        let refresh = Task { await state.refreshConversations() }
        await blocked.entered.wait()
        defer { Task { await blocked.release.signal() } }

        try await state.withConversationCache {
            await blocked.release.signal()
            await refresh.value
            #expect(state.conversations.value == [conversation])
            state.conversations.transform { $0[0].messages.append(.error(UUID(), "Keep this local error")) }
        }
        #expect(state.conversations.value?.first?.messages.count == 1)
        #expect(await persistence.readCount == 2)
    }

    @Test("A deferred refresh preserves local replies and deletions even when storage is behind", arguments: ConversationRefreshTestStateKind.allCases)
    func deferredSnapshotPreservesLocalWork(kind: ConversationRefreshTestStateKind) async throws {
        let conversation = sampleConversation()
        let deleted = sampleConversation(id: "deleted")
        let discovered = sampleConversation(id: "another-window")
        let persistence = ConversationRefreshTestStore([conversation, deleted])
        let state = makeConversationRefreshTestState(kind, persistence: persistence)
        await state.refreshConversations()
        await persistence.replaceSaved([conversation, deleted, discovered])
        let blocked = await persistence.pauseNextRestore()
        defer { Task { await blocked.release.signal() } }

        try await state.withConversationCache {
            await state.refreshConversations()
            state.conversations.transform {
                $0[0].messages.append(.content(.init(role: .assistant, content: "Not yet saved")))
                $0[0].messages.append(.error(UUID(), "Storage write failed"))
                $0.removeAll { $0.id == deleted.id }
                $0.insert(sampleConversation(id: "new-local"), at: 0)
            }
        }
        let local = try #require(state.conversations.value)
        await blocked.entered.wait()
        let refresh = try #require(state.conversationCache.refreshTask)
        await blocked.release.signal()
        await refresh.value
        #expect(state.conversations.value == local + [discovered])
    }

    @Test("Background failures retain usable history; a later explicit refresh can recover", arguments: ConversationRefreshTestStateKind.allCases)
    func refreshFailure(kind: ConversationRefreshTestStateKind) async throws {
        let conversation = sampleConversation()
        let persistence = ConversationRefreshTestStore([conversation])
        let state = makeConversationRefreshTestState(kind, persistence: persistence)
        await state.refreshConversations()
        await persistence.failNextRestore()
        await state.refreshConversations()
        #expect(state.conversations.state == .loaded)
        try await state.withConversationCache { #expect(state.conversations.value == [conversation]) }

        let updated = sampleConversation(id: "updated")
        await persistence.replaceSaved([updated])
        await state.refreshConversations()
        #expect(state.conversations.value == [updated])
    }

    @Test("Cold operations wait for the existing initial read instead of failing NotReady", arguments: ConversationRefreshTestStateKind.allCases)
    func initialLoad(kind: ConversationRefreshTestStateKind) async throws {
        let conversation = sampleConversation()
        let persistence = ConversationRefreshTestStore([conversation])
        let blocked = await persistence.pauseNextRestore()
        let state = makeConversationRefreshTestState(kind, persistence: persistence)
        let refresh = Task { await state.refreshConversations() }
        await blocked.entered.wait()
        defer { Task { await blocked.release.signal() } }

        let release = Task { await blocked.release.signal() }
        try await state.withConversationCache {
            #expect(state.conversations.value == [conversation])
        }
        await refresh.value
        await release.value
        #expect(await persistence.readCount == 1)
    }

    @Test("Cancellation while waiting for initial history never enters the operation", arguments: ConversationRefreshTestStateKind.allCases)
    func cancelledInitialLoad(kind: ConversationRefreshTestStateKind) async throws {
        let persistence = ConversationRefreshTestStore([])
        let blocked = await persistence.pauseNextRestore()
        let state = makeConversationRefreshTestState(kind, persistence: persistence)
        let operation = Task {
            try await state.withConversationCache { Issue.record("A cancelled operation must not run") }
        }
        await blocked.entered.wait()
        operation.cancel()
        await blocked.release.signal()
        do {
            try await operation.value
            Issue.record("The cold operation must observe cancellation")
        } catch is CancellationError {}
        #expect(state.conversations.state == .loaded)
        #expect(state.conversationCache.operationCount == 0)
    }

    @Test("Incurred auxiliary usage is saved even if the calling generation was cancelled", arguments: ConversationRefreshTestStateKind.allCases)
    func cancelledAuxiliaryAccounting(kind: ConversationRefreshTestStateKind) async throws {
        let message = ChatMessage.content(.init(role: .user, content: "Hello"))
        var conversation = sampleConversation()
        conversation.messages = [message]
        let persistence = ConversationRefreshTestStore([conversation])
        let state = makeConversationRefreshTestState(kind, persistence: persistence)
        await state.refreshConversations()
        let ready = ConversationRefreshTestSignal()
        let operation = Task {
            await ready.wait()
            try await state.recordAuxiliaryUsage([
                .init(responseID: "title-response", modelID: "title-model",
                    tokens: .init(promptTokens: 7, completionTokens: 3, totalTokens: 10), isComplete: true)
            ], in: conversation.id, messageID: message.id)
        }
        operation.cancel()
        await ready.signal()
        try await operation.value
        let restored = try await persistence.restoreConversations()
        #expect(state.conversations.value?.first?.usageSummary.tokens?.totalTokens == 10)
        #expect(restored.first?.usageSummary.tokens?.totalTokens == 10)
    }

    @Test("Initial persistence failures keep their cause rather than becoming a generic NotReady", arguments: ConversationRefreshTestStateKind.allCases)
    func initialLoadFailure(kind: ConversationRefreshTestStateKind) async throws {
        let persistence = ConversationRefreshTestStore([])
        await persistence.failNextRestore()
        let state = makeConversationRefreshTestState(kind, persistence: persistence)
        do {
            try await state.withConversationCache { Issue.record("History was not restored") }
            Issue.record("An initial restoration failure must be surfaced")
        } catch {
            #expect(!(error is ConversationNotReadyError))
            #expect(state.conversations.state == .failed)
        }
    }

    @Test("An invalidated provider cannot overwrite the newly configured provider", arguments: ConversationRefreshTestStateKind.allCases)
    func changedPersistenceProvider(kind: ConversationRefreshTestStateKind) async throws {
        let old = ConversationRefreshTestStore([sampleConversation(id: "old")])
        let state = makeConversationRefreshTestState(kind, persistence: old)
        await state.refreshConversations()
        let blocked = await old.pauseNextRestore()
        let refresh = Task { await state.refreshConversations() }
        await blocked.entered.wait()
        defer { Task { await blocked.release.signal() } }

        let newConversation = sampleConversation(id: "new-provider")
        let replacement = ConversationRefreshTestStore([newConversation])
        state._configurePersistenceProvider(replacement)
        await state.refreshConversations()
        await blocked.release.signal()
        await refresh.value
        #expect(state.conversations.value == [newConversation])
    }

    @Test("A cold operation follows the new provider if its initial read is replaced", arguments: ConversationRefreshTestStateKind.allCases)
    func changedProviderDuringInitialLoad(kind: ConversationRefreshTestStateKind) async throws {
        let old = ConversationRefreshTestStore([sampleConversation(id: "old")])
        let oldRead = await old.pauseNextRestore()
        let state = makeConversationRefreshTestState(kind, persistence: old)
        let operation = Task {
            try await state.withConversationCache {
                #expect(state.conversations.value?.first?.id == "replacement")
            }
        }
        await oldRead.entered.wait()
        defer { Task { await oldRead.release.signal() } }

        let replacement = ConversationRefreshTestStore([sampleConversation(id: "replacement")])
        let newRead = await replacement.pauseNextRestore()
        defer { Task { await newRead.release.signal() } }
        state._configurePersistenceProvider(replacement)
        await newRead.entered.wait()
        await oldRead.release.signal()
        await newRead.release.signal()
        try await operation.value
        #expect(state.conversationCache.operationCount == 0)
    }

    private func sampleConversation(id: String = "existing") -> Conversation {
        .init(id: id, type: .regular, title: "Saved", createdAt: .now, lastChatAt: .now)
    }
}

enum ConversationRefreshTestStateKind: String, CaseIterable, Sendable {
    case observableObject, observable
}

@MainActor
func makeConversationRefreshTestState(
    _ kind: ConversationRefreshTestStateKind,
    client: LLMClient? = nil,
    persistence: any PersistenceProvider
) -> any LLMStatable {
    let client = client ?? LLMClient(authProvider: NoAuthProvider())
    if kind == .observable, #available(macOS 14.0, iOS 17.0, *) {
        return LLMState(llmClient: client, persistenceProvider: persistence)
    }
    return LLMStateObject(llmClient: client, persistenceProvider: persistence)
}

actor ConversationRefreshTestSignal {
    private var signalled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func signal() {
        signalled = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
    func wait() async {
        if signalled { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

struct ConversationRefreshTestRead: Sendable {
    let entered = ConversationRefreshTestSignal()
    let release = ConversationRefreshTestSignal()
}

actor ConversationRefreshTestStore: PersistenceProvider {
    private var saved: [Conversation]
    private var blockedRead: ConversationRefreshTestRead?
    private var failsNextRead = false
    private(set) var readCount = 0
    private enum Failure: Error { case read }

    init(_ saved: [Conversation]) { self.saved = saved }
    func replaceSaved(_ value: [Conversation]) { saved = value }
    func failNextRestore() { failsNextRead = true }
    func pauseNextRestore() -> ConversationRefreshTestRead {
        let read = ConversationRefreshTestRead()
        blockedRead = read
        return read
    }
    func restoreConversations() async throws -> [Conversation] {
        readCount += 1
        let snapshot = saved
        let fails = failsNextRead
        let read = blockedRead
        failsNextRead = false
        blockedRead = nil
        if let read {
            await read.entered.signal()
            await read.release.wait()
        }
        if fails { throw Failure.read }
        return snapshot
    }
    func updateConversation(action: ConversationUpdateAction) {
        switch action {
        case .insert(let conversation): saved.insert(conversation, at: 0)
        case .delete(let id): saved.removeAll { $0.id == id }
        case .update(let id, let change):
            guard let index = saved.firstIndex(where: { $0.id == id }) else { return }
            switch change {
            case .updateTitle(let title): saved[index].title = title
            case .delete(let ids): saved[index].messages.removeAll { ids.contains($0.id) }
            case .update(let message):
                if let messageIndex = saved[index].messages.firstIndex(where: { $0.id == message.id }) {
                    saved[index].messages[messageIndex] = message
                }
            case .insert(let messages):
                for message in messages {
                    if let messageIndex = saved[index].messages.firstIndex(where: { $0.id == message.id }) {
                        saved[index].messages[messageIndex] = message
                    } else { saved[index].messages.append(message) }
                }
            }
        }
    }
}
#endif
