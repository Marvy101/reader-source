import Foundation
import Observation

struct ChatIndex: Codable, Sendable {
    struct Entry: Codable, Sendable {
        let id: UUID
        let revision: Int
    }
    let threads: [Entry]
}

struct ChatWrite: Codable, Equatable, Sendable {
    var revision: Int
    let updated: Double
    let snapshot: ReaderAssistantSessionSnapshot
}

struct ChatReceipt: Codable, Sendable {
    let conflict: Bool
    let revision: Int
}

protocol ChatTransport: Sendable {
    func index(token: String) async throws -> ChatIndex
    func read(_ id: UUID, token: String) async throws -> ChatWrite
    func write(_ id: UUID, value: ChatWrite, token: String) async throws -> ChatReceipt
}

extension ReaderAssistantSessionSnapshot {
    // A device can finish a response while its peer is still streaming.
    // Preserve both sets of turns, with one copy of each message.
    func merging(_ other: Self?) -> Self {
        var messages = self.messages
        var indices = [UUID: Int]()
        for (i, message) in messages.enumerated() { indices[message.id] = i }
        for message in other?.messages ?? [] {
            if let index = indices[message.id] {
                if messages[index].text.count < message.text.count { messages[index] = message }
            } else {
                indices[message.id] = messages.count
                messages.append(message)
            }
        }
        return Self(source: source ?? other?.source, draftQuestion: "", messages: messages,
                    isPassageAttached: isPassageAttached, pendingAttachments: nil,
                    generatedTitle: generatedTitle ?? other?.generatedTitle, contextScope: contextScope)
    }
}

struct SyncedChat: Codable, Identifiable, Equatable {
    let id: UUID
    var value: ChatWrite
    var dirty: Bool
    var snapshot: ReaderAssistantSessionSnapshot { value.snapshot }
    var updated: Date { Date(timeIntervalSince1970: value.updated) }
}

@MainActor @Observable
final class ReaderChatSync {
    private(set) var threads: [SyncedChat] = []
    private(set) var paused = false
    @ObservationIgnored var onEdit: (() -> Void)?
    private var owner: String?
    private var syncing = false
    private let root: URL

    init(root: URL = URL.applicationSupportDirectory.appending(path: "ReaderChats")) {
        self.root = root
    }

    func use(_ user: String?) {
        guard owner != user else { return }
        owner = user
        threads = []
        paused = false
        guard let user, let data = try? Data(contentsOf: root.appending(path: user)) else { return }
        do { threads = try JSONDecoder().decode([SyncedChat].self, from: data) }
        catch { paused = true }
    }

    private func save() {
        guard let owner else { return }
        threads.sort { $0.updated > $1.updated }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try JSONEncoder().encode(threads).write(to: root.appending(path: owner), options: .atomic)
        } catch { paused = true }
    }

    func record(_ id: UUID, _ snapshot: ReaderAssistantSessionSnapshot, updated: Date = .now) {
        guard owner != nil, !snapshot.messages.isEmpty else { return }
        let old = threads.first { $0.id == id }
        guard old?.snapshot.messages != snapshot.messages ||
              old?.snapshot.generatedTitle != snapshot.generatedTitle else { return }
        let clean = snapshot.merging(old?.snapshot)
        guard clean != old?.snapshot else { return }
        let value = ChatWrite(revision: old?.value.revision ?? 0,
                              updated: updated.timeIntervalSince1970, snapshot: clean)
        threads.removeAll { $0.id == id }
        threads.append(SyncedChat(id: id, value: value, dirty: true))
        save()
        onEdit?()
    }

    func sync(using account: ReaderAccountModel) async {
        guard let owner, owner == account.session?.user.id, !syncing,
              let api = account.chatTransport else { return }
        syncing = true
        defer { syncing = false }
        do {
            let index = try await account.chatRequest(owner) { try await api.index(token: $0) }
            guard owner == self.owner else { return }
            paused = false
            for entry in index.threads {
                let id = entry.id
                guard entry.revision > (threads.first { $0.id == id }?.value.revision ?? 0) else { continue }
                do {
                    var value = try await account.chatRequest(owner) { try await api.read(id, token: $0) }
                    guard owner == self.owner else { return }
                    let local = threads.first { $0.id == id }
                    let merged = value.snapshot.merging(local?.dirty == true ? local?.snapshot : nil)
                    let dirty = merged != value.snapshot
                    if dirty {
                        value = ChatWrite(revision: value.revision, updated: max(value.updated, local?.value.updated ?? 0), snapshot: merged)
                    }
                    threads.removeAll { $0.id == id }
                    threads.append(SyncedChat(id: id, value: value, dirty: dirty))
                    save()
                } catch {
                    guard owner == self.owner, !Task.isCancelled else { return }
                    paused = true
                }
            }
            for sent in threads where sent.dirty {
                do {
                    let receipt = try await account.chatRequest(owner) {
                        try await api.write(sent.id, value: sent.value, token: $0)
                    }
                    guard owner == self.owner else { return }
                    // A stale write stays queued for the next pull and merge.
                    guard !receipt.conflict, let i = threads.firstIndex(where: { $0.id == sent.id }) else { continue }
                    threads[i].dirty = threads[i].value != sent.value
                    threads[i].value.revision = receipt.revision
                    save()
                } catch {
                    guard owner == self.owner, !Task.isCancelled else { return }
                    paused = true
                }
            }
        } catch { if owner == self.owner { paused = true } }
    }
}
