#if os(macOS)
import Foundation
import SQLite3

// Keep remote ChatGPT IDs under their original accounts. Only reference local
// Codex projects in another profile's sidebar, using the existing folder roots.
struct ProjectSync {
    let db: OpaquePointer
    let home: URL
    private static let orderKey = "unified-sidebar-project-order-v1"

    struct Changes: Codable {
        var links: [String: String] = [:]
        var added: [String: [String]] = [:]
        var created: Set<String> = []
    }

    private func sql(_ text: String, _ args: [String] = []) throws -> [[String]] {
        var pointer: OpaquePointer?
        guard sqlite3_prepare_v2(db, text, -1, &pointer, nil) == SQLITE_OK, let stmt = pointer else {
            throw SyncFailure.database
        }
        defer { sqlite3_finalize(stmt) }
        for (i, arg) in args.enumerated() {
            guard sqlite3_bind_text(stmt, Int32(i+1), arg, -1,
                                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
            else { throw SyncFailure.database }
        }
        var rows: [[String]] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return rows
            case SQLITE_ROW:
                rows.append((0..<sqlite3_column_count(stmt)).map {
                    sqlite3_column_text(stmt, $0).map { String(cString: $0) } ?? ""
                })
            default: throw SyncFailure.database
            }
        }
    }

    func attach() throws -> Bool {
        let file = home.appending(path: ".codex-global-state.sqlite")
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        _ = try sql("ATTACH DATABASE ? AS sidebar", [file.path])
        return true
    }

    private func setting(_ key: String, scope: String = "global") throws -> String? {
        try sql("SELECT value FROM sidebar.settings WHERE scope=? AND key=?", [scope,key]).first?.first
    }

    private func saveOrder(_ order: [String], scope: String) throws {
        let value = String(decoding: try JSONEncoder().encode(order), as: UTF8.self)
        _ = try sql("""
            INSERT INTO sidebar.settings(scope,key,value) VALUES(?,?,?)
            ON CONFLICT(scope,key) DO UPDATE SET value=excluded.value
            """, [scope,Self.orderKey,value])
    }

    private struct Backing: Decodable { let accountId, userId: String }
    private struct Assignment: Decodable { let projectKind, projectId: String? }
    private struct Project {
        let id, local: String
        let owner: ChatOwner
    }

    func apply(owners: Set<ChatOwner>, target: ChatOwner, restore: Bool, eligible: Set<String>) throws -> Int {
        let directory = home.appending(path: "chat-sync")
        let file = directory.appending(path: "project-changes.json")
        let decoder = JSONDecoder()
        var history = Changes()
        if FileManager.default.fileExists(atPath: file.path) {
            do { history = try decoder.decode(Changes.self, from: Data(contentsOf: file)) }
            catch { throw SyncFailure.backup }
        }
        var count = 0
        if restore {
            for (id, project) in history.links {
                _ = try sql("UPDATE threads SET project_id=NULL WHERE id=? AND project_id=?", [id,project])
                count += Int(sqlite3_changes(db))
            }
            for (scope, entries) in history.added {
                guard let raw = try setting(Self.orderKey, scope: scope) else { continue }
                let order = try decoder.decode([String].self, from: Data(raw.utf8))
                let filtered = order.filter { !entries.contains($0) }
                if filtered == order { continue }
                if filtered.isEmpty && history.created.contains(scope) {
                    _ = try sql("DELETE FROM sidebar.settings WHERE scope=? AND key=?", [scope,Self.orderKey])
                } else { try saveOrder(filtered, scope: scope) }
                count += order.count - filtered.count
            }
            return count
        }

        guard !(try sql("SELECT 1 FROM sqlite_master WHERE type='table' AND name='projects'")).isEmpty
        else { return 0 }
        let rows = try sql("""
            SELECT p.id, json_extract(p.metadata,'$."codex.localProjectId"'),
                   json_extract(p.metadata,'$."codex.chatGptBacking"'), r.path
            FROM projects p JOIN project_roots r ON p.id=r.project_id ORDER BY p.position,p.id
            """)
        var projects: [Project] = []
        var roots: [String: Set<String>] = [:]
        for row in rows {
            if row[3].hasPrefix("/") { roots[row[3], default: []].insert(row[0]) }
            guard !row[1].isEmpty, !row[2].isEmpty,
                  let backing = try? decoder.decode(Backing.self, from: Data(row[2].utf8)) else { continue }
            let owner = ChatOwner(account: backing.accountId, user: backing.userId)
            if owners.contains(owner), !projects.contains(where: { $0.id == row[0] }) {
                projects.append(Project(id: row[0], local: row[1], owner: owner))
            }
        }
        guard !projects.isEmpty else { return 0 }
        let scopes = try sql("""
            SELECT scope FROM sidebar.settings WHERE key='chatgpt-sidebar-state-v2'
            AND scope LIKE 'electron-owner-atoms:%' AND EXISTS
            (SELECT 1 FROM json_each(settings.value) AS entry WHERE entry.key=?)
            """, [target.account])
        guard scopes.count == 1 else { throw SyncFailure.sidebar }
        let scope = scopes[0][0]
        let previous = try setting(Self.orderKey, scope: scope)
        var order = try decoder.decode([String].self, from: Data((previous ?? "[]").utf8))
        for project in projects where project.owner != target {
            let item = "codex:project:" + project.local
            guard !order.contains(item) else { continue }
            if previous == nil { history.created.insert(scope) }
            order.append(item)
            history.added[scope, default: []].append(item)
            count += 1
        }
        if count > 0 { try saveOrder(order, scope: scope) }

        let assignments = try decoder.decode([String:Assignment].self,
            from: Data((try setting("thread-project-assignments") ?? "{}").utf8))
        let ungrouped = try decoder.decode(Set<String>.self,
            from: Data((try setting("projectless-thread-ids") ?? "[]").utf8))
        for row in try sql("SELECT id,cwd FROM threads WHERE archived=0 AND project_id IS NULL") {
            let id = row[0]
            guard eligible.contains(id), !ungrouped.contains(id) else { continue }
            let project: Project?
            if let assignment = assignments[id] {
                guard assignment.projectKind == "local" else { continue }
                project = projects.first { $0.local == assignment.projectId }
            } else {
                let cwd = row[1]
                guard let root = roots.keys.filter({ cwd == $0 || cwd.hasPrefix($0 + "/") })
                    .max(by: { $0.count < $1.count }), let matches = roots[root], matches.count == 1
                else { continue }
                project = projects.first { matches.contains($0.id) }
            }
            guard let project else { continue }
            history.links[id] = project.id
            _ = try sql("UPDATE threads SET project_id=? WHERE id=? AND project_id IS NULL", [project.id,id])
            count += 1
        }
        if count > 0 {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(history).write(to: file, options: .atomic)
            } catch { throw SyncFailure.backup }
        }
        return count
    }
}
#endif
