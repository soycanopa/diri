@testable import DiriPhone
import XCTest

/// The full-screen Sessions list nests a thread under the thread that
/// started it, as the sidebar does (`SidebarOutline.nested`).
final class SessionNestingTests: XCTestCase {
    private func session(_ id: String, project: String = "p1", updated: Double = 0, archived: Double? = nil, extra: [String: Any] = [:]) throws -> SessionRecord {
        var row: [String: Any] = [
            "id": id, "kind": ["claudeCode": [String: String]()], "cwd": "/repo", "projectID": project, "title": id,
            "status": ["idle": [String: String]()], "createdAt": 0, "updatedAt": updated, "lastSeenAt": updated, "pinned": false,
        ]
        if let archived { row["archivedAt"] = archived; row["settled"] = true }
        row.merge(extra) { $1 }
        return try JSONDecoder().decode(SessionRecord.self, from: JSONSerialization.data(withJSONObject: row))
    }

    private func nested(_ list: [SessionRecord]) -> [String] {
        SessionsController.nested(list).map { "\($0.session.id) \($0.depth)" }
    }

    func testChildSitsUnderItsParentEvenWhenNewer() throws {
        // Input is newest first, as `reload()` sorts it: the child comes
        // first here, and must still land under its parent.
        let list = try [
            session("child", updated: 9, extra: ["parentID": "parent"]),
            session("parent", updated: 5),
        ]
        XCTAssertEqual(nested(list), ["parent 0", "child 1"])
    }

    func testGrandchildIsSecondLevelAndDeeperCapsAtTwo() throws {
        let list = try [
            session("great", updated: 9, extra: ["parentID": "grand"]),
            session("grand", updated: 8, extra: ["parentID": "child"]),
            session("child", updated: 7, extra: ["parentID": "parent"]),
            session("parent", updated: 6),
        ]
        XCTAssertEqual(nested(list), ["parent 0", "child 1", "grand 2", "great 2"])
    }

    func testParentOrderAndSiblingOrderFollowTheInput() throws {
        let list = try [
            session("other", updated: 10),
            session("second-child", updated: 9, extra: ["parentID": "parent"]),
            session("first-child", updated: 8, extra: ["parentID": "parent"]),
            session("parent", updated: 7),
        ]
        XCTAssertEqual(nested(list), ["other 0", "parent 0", "second-child 1", "first-child 1"])
    }

    func testOrphanAndSelfParentStayOnTop() throws {
        let list = try [
            session("orphan", updated: 3, extra: ["parentID": "gone"]),
            session("selfish", updated: 2, extra: ["parentID": "selfish"]),
            session("plain", updated: 1),
        ]
        XCTAssertEqual(nested(list), ["orphan 0", "selfish 0", "plain 0"])
    }

    func testLegacyParentKeyAlsoNests() throws {
        let list = try [
            session("child", updated: 9, extra: ["parent": "parent"]),
            session("parent", updated: 5),
        ]
        XCTAssertEqual(nested(list), ["parent 0", "child 1"])
    }

    func testALoopOfParentsIsStillListedOnceEach() throws {
        let list = try [
            session("a", updated: 2, extra: ["parentID": "b"]),
            session("b", updated: 1, extra: ["parentID": "a"]),
        ]
        let result = SessionsController.nested(list)
        XCTAssertEqual(Set(result.map(\.session.id)), ["a", "b"])
        XCTAssertEqual(result.count, 2)
    }

    func testEmptyListStaysEmpty() {
        XCTAssertTrue(SessionsController.nested([]).isEmpty)
    }

    /// Nested within one project's bucket, as the grouped list does it.
    func testGroupedByProjectNestsInsideTheProjectOnly() throws {
        let list = try [
            session("child", project: "p1", updated: 9, extra: ["parentID": "parent"]),
            session("away", project: "p2", updated: 8, extra: ["parentID": "parent"]),
            session("parent", project: "p1", updated: 5),
        ]
        func bucket(_ project: String) -> [String] {
            nested(list.filter { $0.projectID == project })
        }
        XCTAssertEqual(bucket("p1"), ["parent 0", "child 1"])
        // The parent is in another project: no nesting across sections.
        XCTAssertEqual(bucket("p2"), ["away 0"])
    }

    /// Nested in the settled shelf's archived-at order, as `reload()` does it.
    func testSettledNestsInArchivedOrder() throws {
        let settled = try [
            session("child", updated: 1, archived: 9, extra: ["parentID": "parent"]),
            session("parent", updated: 1, archived: 5),
            session("other", updated: 1, archived: 7),
        ]
        let ordered = settled.sorted { ($0.archivedAt ?? $0.updatedAt, $0.id) > ($1.archivedAt ?? $1.updatedAt, $1.id) }
        XCTAssertEqual(nested(ordered), ["other 0", "parent 0", "child 1"])
    }
}
