import Foundation
import Observation

public struct AccountRow: Identifiable, Sendable {
    public var account: Account
    public var snapshot: UsageSnapshot?
    public var errorMessage: LocalizedText?
    public var refreshing = false
    public var restoredFromCache = false
    /// Runtime request identities let scheduling observe repeated failures and identical readings once.
    public private(set) var refreshAttemptID: UUID?
    public private(set) var completedRefreshID: UUID?
    public var id: UUID { account.id }
    public init(account: Account, snapshot: UsageSnapshot? = nil,
                errorMessage: LocalizedText? = nil) {
        self.account = account; self.snapshot = snapshot; self.errorMessage = errorMessage
    }

    fileprivate mutating func beginRefresh(_ id: UUID) { refreshAttemptID = id; refreshing = true }
    fileprivate mutating func completeRefresh(_ id: UUID, _ outcome: Result<UsageSnapshot, Error>) {
        refreshing = false
        switch outcome {
        case let .success(reading):
            snapshot = reading
            errorMessage = nil
            restoredFromCache = false
        case let .failure(error):
            if error is CancellationError { return }
            if error as? UsageError == .identityChanged {
                snapshot = nil
                restoredFromCache = false
            }
            errorMessage = ((error as? UsageError) ?? .network).message
        }
        completedRefreshID = id
    }
}

@MainActor @Observable
public final class AccountStore {
    public private(set) var rows: [AccountRow] = []
    public private(set) var storageMessage: LocalizedText?
    public var isRefreshing: Bool { rows.contains(where: \.refreshing) }
    @ObservationIgnored private let repository: AccountRepository?
    @ObservationIgnored private let fetcher: (any UsageFetching)?
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var loadTicket = UUID()

    public init(repository: AccountRepository, fetcher: any UsageFetching) {
        self.repository = repository; self.fetcher = fetcher
    }

    public init(demoRows: [AccountRow]) {
        self.repository = nil; self.fetcher = nil; rows = demoRows
    }

    public func load() async {
        guard let repository else { return }
        let ticket = UUID()
        loadTicket = ticket
        let accounts = await repository.accounts()
        let indices = Dictionary(uniqueKeysWithValues: rows.indices.map { (rows[$0].id, $0) })
        func existing(_ account: Account) -> AccountRow? {
            guard let index = indices[account.id], rows[index].account.identity.key == account.identity.key else { return nil }
            return rows[index]
        }
        let cached = await repository.restoreUsage(for: accounts.filter { existing($0) == nil })
        guard loadTicket == ticket else { return }
        // Only load changes row order. Read the current rows so in-flight refreshes survive the await.
        rows = accounts.map { account in
            if var row = existing(account) {
                row.account = account
                return row
            }
            var row = AccountRow(account: account, snapshot: cached[account.id])
            row.restoredFromCache = row.snapshot != nil
            return row
        }
    }

    public func refreshAll() { for index in rows.indices { refresh(at: index) } }

    public func refreshAutomatically() {
        for index in rows.indices where rows[index].account.automaticRefreshEnabled { refresh(at: index) }
    }

    public func setAutomaticRefreshEnabled(_ id: UUID, enabled: Bool) async {
        await update { try await $0.setAutomaticRefreshEnabled(id, enabled: enabled) }
    }

    public func move(_ id: UUID, by offset: Int) async {
        await update { try await $0.move(id, by: offset) }
    }

    public func refresh(_ id: UUID) {
        if let index = rows.firstIndex(where: { $0.id == id }) { refresh(at: index) }
    }

    @discardableResult func refresh(at index: Int) -> UUID? {
        let account = rows[index].account
        let id = account.id
        guard let fetcher, tasks[id] == nil else { return nil }
        let ticket = UUID()
        rows[index].beginRefresh(ticket)
        tasks[id] = Task { [weak self] in
            let outcome: Result<UsageSnapshot, Error>
            do { outcome = .success(try await fetcher.fetch(account)) }
            catch { outcome = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            var cacheMessage: LocalizedText?
            if let repository = self.repository {
                do {
                    switch outcome {
                    case let .success(snapshot): try await repository.cacheUsage(snapshot, for: account)
                    case let .failure(error) where error as? UsageError == .identityChanged: try await repository.clearUsage(id)
                    default: break
                    }
                } catch { cacheMessage = LocalizedText("storage.cache") }
            }
            guard !Task.isCancelled else { return }
            self.tasks[id] = nil
            guard let index = self.rows.firstIndex(where: { $0.id == id }) else { return }
            self.rows[index].completeRefresh(ticket, outcome)
            if let cacheMessage { self.storageMessage = cacheMessage }
            else if case .success = outcome, self.storageMessage == LocalizedText("storage.cache") {
                self.storageMessage = nil
            }
        }
        return ticket
    }

    public func waitForRefreshes() async {
        for task in tasks.values { await task.value }
    }

    public func cancel(_ id: UUID) {
        tasks.removeValue(forKey: id)?.cancel()
        if let index = rows.firstIndex(where: { $0.id == id }) { rows[index].refreshing = false }
    }

    public func remove(_ id: UUID) async {
        cancel(id)
        await update { try await $0.remove(id) }
    }

    public func rename(_ id: UUID, label: String) async {
        await update { try await $0.rename(id, label: label) }
    }

    private func update(_ change: (AccountRepository) async throws -> Void) async {
        guard let repository else { return }
        do { try await change(repository); storageMessage = nil }
        catch { storageMessage = UsageError.storage.message }
        await load()
    }
}
