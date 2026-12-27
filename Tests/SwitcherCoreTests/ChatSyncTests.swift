#if os(macOS)
import Foundation
import SQLite3
import Testing
@testable import SwitcherCore

struct ChatSyncTests {
    let a = ChatOwner(account: "a", user: "one")
    let b = ChatOwner(account: "b", user: "two")

    private func fixture(_ test: (URL, OpaquePointer) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        var handle: OpaquePointer?
        try #require(sqlite3_open(home.appending(path: "state_5.sqlite").path, &handle) == SQLITE_OK)
        let db = try #require(handle)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, """
            CREATE TABLE threads(id TEXT PRIMARY KEY, creator_account_id TEXT, creator_user_id TEXT, archived INTEGER);
            INSERT INTO threads VALUES ('1','a','one',0),('2','b','two',0),('3','b','two',1),
              ('4','b','other',0),('5','b','two',0);
            """, nil, nil, nil) == SQLITE_OK)
        try test(home, db)
    }

    private func rows(_ db: OpaquePointer) throws -> String {
        var stmt: OpaquePointer?
        try #require(sqlite3_prepare_v2(db, "SELECT group_concat(creator_account_id || creator_user_id) FROM (SELECT * FROM threads ORDER BY id)", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        try #require(sqlite3_step(stmt) == SQLITE_ROW)
        return String(cString: sqlite3_column_text(stmt, 0))
    }

    @Test func switchesAndRestores() throws {
        try fixture { home, db in
            let initial = try rows(db)
            func run(_ target: ChatOwner, restore: Bool = false) throws -> Int {
                try ChatSync.run(home: home, owners: [a,b], target: target, restore: restore)
            }
            #expect(try run(a) == 2)
            #expect(try rows(db) == "aone,aone,btwo,bother,aone")
            #expect(try run(a) == 0)
            #expect(try run(b) == 3)
            #expect(try run(b, restore: true) == 1)
            #expect(try rows(db) == initial)
        }
    }

    @Test func sidebarAndFolderMembership() throws {
        try fixture { home, db in
            var global: OpaquePointer?
            try #require(sqlite3_open(home.appending(path: ".codex-global-state.sqlite").path, &global) == SQLITE_OK)
            defer { sqlite3_close(global) }
            try #require(sqlite3_exec(global, """
                CREATE TABLE settings(scope TEXT,key TEXT,value TEXT,PRIMARY KEY(scope,key));
                INSERT INTO settings VALUES
                  ('electron-owner-atoms:x','chatgpt-sidebar-state-v2','{"a":{}}'),
                  ('electron-owner-atoms:x','unified-sidebar-project-order-v1','["chatgpt:project:original"]'),
                  ('global','thread-project-assignments','{"2":{"projectId":"local1","projectKind":"local"}}');
                """, nil, nil, nil) == SQLITE_OK)
            try #require(sqlite3_exec(db, """
                ALTER TABLE threads ADD COLUMN cwd TEXT DEFAULT '/work/repo/src';
                ALTER TABLE threads ADD COLUMN project_id TEXT;
                UPDATE threads SET cwd='/shared' WHERE id IN ('1','2');
                UPDATE threads SET creator_account_id='a', creator_user_id='one' WHERE id IN ('2','5');
                CREATE TABLE projects(id TEXT,metadata TEXT,position INTEGER);
                CREATE TABLE project_roots(project_id TEXT,path TEXT);
                INSERT INTO projects VALUES
                  ('p1',json_object('codex.localProjectId','local1','codex.chatGptBacking','{"accountId":"b","userId":"two"}'),1),
                  ('p2',json_object('codex.localProjectId','local2','codex.chatGptBacking','{"accountId":"a","userId":"one"}'),2);
                INSERT INTO project_roots VALUES ('p1','/work/repo'),('p1','/shared'),('p2','/shared');
                """, nil, nil, nil) == SQLITE_OK)
            func run(_ restore: Bool = false) throws -> Int {
                try ChatSync.run(home: home, owners: [a,b], target: a, restore: restore)
            }
            func read(_ connection: OpaquePointer?, _ query: String) throws -> String {
                var stmt: OpaquePointer?
                try #require(sqlite3_prepare_v2(connection,query,-1,&stmt,nil) == SQLITE_OK)
                defer { sqlite3_finalize(stmt) }
                try #require(sqlite3_step(stmt) == SQLITE_ROW)
                return String(cString: sqlite3_column_text(stmt, 0))
            }
            let order = "SELECT value FROM settings WHERE key='unified-sidebar-project-order-v1'"
            let links = "SELECT group_concat(id) FROM threads WHERE project_id='p1'"
            let initial = try read(global, order)
            #expect(try run() == 3)
            #expect(try read(db,links) == "2,5")
            #expect(try read(global,order) == #"["chatgpt:project:original","codex:project:local1"]"#)
            #expect(try run() == 0)
            #expect(try run(true) == 3)
            #expect(try read(global, order) == initial)
            #expect(try read(db,"SELECT count(*) FROM threads WHERE project_id IS NOT NULL") == "0")
            try #require(sqlite3_exec(db, """
                CREATE TRIGGER reject BEFORE UPDATE ON threads WHEN old.id='5'
                BEGIN SELECT raise(ABORT,'test'); END;
                """,nil,nil,nil) == SQLITE_OK)
            #expect(throws: SyncFailure.database) { try run() }
            #expect(try read(global,order) == initial)
        }
    }

    @Test func failsClosed() throws {
        try fixture { home, db in
            let initial = try rows(db)
            try #require(sqlite3_exec(db, """
                CREATE TRIGGER reject BEFORE UPDATE ON threads WHEN old.id='5'
                BEGIN SELECT raise(ABORT,'test'); END;
                """, nil, nil, nil) == SQLITE_OK)
            #expect(throws: SyncFailure.database) {
                try ChatSync.run(home: home, owners: [a,b], target: a, restore: false)
            }
            #expect(try rows(db) == initial)
            try Data("invalid".utf8).write(to: home.appending(path: "chat-sync/original-owners.json"))
            #expect(throws: SyncFailure.backup) {
                try ChatSync.run(home: home, owners: [a,b], target: a, restore: false)
            }
            #expect(try rows(db) == initial)
        }
    }
}
#endif
