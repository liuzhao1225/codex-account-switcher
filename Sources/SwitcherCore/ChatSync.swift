#if os(macOS)
import Foundation
import SQLite3

struct ChatOwner: Codable, Hashable {
    let account: String
    let user: String

    static func read(home: URL, profile: AccountProfile) throws -> Self {
        let parsed = try ParsedCredential.decode(Data(contentsOf: home.appending(path: "auth.json")))
        guard let identity = parsed.localIdentity, identity.matches(profile),
              let account = identity.accountID, let user = parsed.userID else { throw SyncFailure.identity }
        return Self(account: account, user: user)
    }
}

enum SyncFailure: LocalizedError {
    case identity, database, backup, sidebar
    var errorDescription: String? {
        switch self {
        case .sidebar: "Open the project sidebar in this account once, then retry sync."
        case .identity: "Could not verify two saved Codex accounts. Sign in again and retry."
        case .database: "Chat sync failed. Check that the local Codex database is compatible and unlocked."
        case .backup: "Cannot read or save the original chat owners. Check the backup in .codex/chat-sync."
        }
    }
}

extension AccountStore {
    public func syncLocalChats(restore: Bool = false) throws -> Int {
        let registry = try loadRegistry()
        let profiles = registry.accounts.filter { $0.provider == .codex }
        guard let active = profiles.first(where: { $0.id == registry.activeAccountID }) else {
            throw SyncFailure.identity
        }
        let home = activeCodexHome()
        let target = try ChatOwner.read(home: home, profile: active)
        var owners: Set<ChatOwner> = [target]
        for profile in profiles where profile.id != active.id {
            if let owner = try? ChatOwner.read(home: profileHome(id: profile.id), profile: profile) {
                owners.insert(owner)
            }
        }
        guard owners.count > 1 else { throw SyncFailure.identity }
        return try ChatSync.run(home: home, owners: owners, target: target, restore: restore)
    }
}

enum ChatSync {
    static func run(home: URL, owners: Set<ChatOwner>, target: ChatOwner, restore: Bool) throws -> Int {
        let path = home.appending(path: "state_5.sqlite")
        guard try path.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw SyncFailure.database }
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(path.path, &handle, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(handle) }
        guard status == SQLITE_OK, let db = handle, owners.contains(target) else { throw SyncFailure.database }
        sqlite3_busy_timeout(db, 2000)
        func execute(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SyncFailure.database }
        }
        func statement(_ sql: String) throws -> OpaquePointer {
            var result: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &result, nil) == SQLITE_OK, let result else {
                throw SyncFailure.database
            }
            return result
        }
        let sidebar = ProjectSync(db: db, home: home)
        let hasSidebar = try sidebar.attach()
        try execute("BEGIN IMMEDIATE")
        defer { if sqlite3_get_autocommit(db) == 0 { try? execute("ROLLBACK") } }

        // Keep the first owner across repeated switches. No tokens or messages in this file.
        let directory = home.appending(path: "chat-sync")
        let backup = directory.appending(path: "original-owners.json")
        let fm = FileManager.default
        var originals: [String: ChatOwner] = [:]
        if fm.fileExists(atPath: backup.path) {
            do { originals = try JSONDecoder().decode([String: ChatOwner].self, from: Data(contentsOf: backup)) }
            catch { throw SyncFailure.backup }
        } else if restore { throw SyncFailure.backup }

        let query = try statement("""
            SELECT id, creator_account_id, creator_user_id FROM threads
            WHERE archived = 0 AND creator_account_id IS NOT NULL AND creator_user_id IS NOT NULL
            """)
        defer { sqlite3_finalize(query) }
        var eligible = Set<String>()
        var changes: [(String, ChatOwner)] = []
        while true {
            let code = sqlite3_step(query)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW, let key = sqlite3_column_text(query, 0),
                  let account = sqlite3_column_text(query, 1), let user = sqlite3_column_text(query, 2)
            else { throw SyncFailure.database }
            let id = String(cString: key)
            let current = ChatOwner(account: String(cString: account), user: String(cString: user))
            guard owners.contains(current) else { continue }
            let original = originals[id] ?? current
            let destination = restore ? original : target
            guard owners.contains(original) else { continue }
            eligible.insert(id)
            guard destination != current else { continue }
            originals[id] = original
            changes.append((id, destination))
        }
        let projectCount = hasSidebar ? try sidebar.apply(
            owners: owners, target: target, restore: restore, eligible: eligible
        ) : 0
        guard !changes.isEmpty || projectCount > 0 else { return 0 }
        if !restore {
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(originals).write(to: backup, options: .atomic)
            } catch { throw SyncFailure.backup }
        }
        let update = try statement("UPDATE threads SET creator_account_id=?, creator_user_id=? WHERE id=?")
        defer { sqlite3_finalize(update) }
        for (id, owner) in changes {
            sqlite3_reset(update)
            for (index, value) in [owner.account, owner.user, id].enumerated() {
                guard sqlite3_bind_text(update, Int32(index+1), value, -1,
                                        unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
                else { throw SyncFailure.database }
            }
            guard sqlite3_step(update) == SQLITE_DONE, sqlite3_changes(db) == 1 else { throw SyncFailure.database }
        }
        try execute("COMMIT")
        return changes.count + projectCount
    }
}
#endif
