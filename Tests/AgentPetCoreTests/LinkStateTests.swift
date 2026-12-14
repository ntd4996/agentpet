import XCTest
@testable import AgentPetCore

final class LinkStateTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testMakeGivesDistinct64HexValues() {
        let a = LinkState.make(now: t0), b = LinkState.make(now: t0)
        XCTAssertNotEqual(a.value, b.value)
        XCTAssertNotNil(a.value.range(of: "^[0-9a-f]{64}$", options: .regularExpression))
    }

    func testAcceptsMatchingStateWithinLifetime() {
        let s = LinkState.make(now: t0)
        XCTAssertTrue(s.accepts(s.value, now: t0))
        XCTAssertTrue(s.accepts(s.value, now: t0.addingTimeInterval(LinkState.lifetime)))
    }

    func testRejectsMissingWrongOrExpiredState() {
        let s = LinkState.make(now: t0)
        XCTAssertFalse(s.accepts(nil, now: t0))
        XCTAssertFalse(s.accepts("", now: t0))
        XCTAssertFalse(s.accepts(String(s.value.dropLast()), now: t0))
        XCTAssertFalse(s.accepts(String(s.value.dropLast()) + (s.value.hasSuffix("0") ? "1" : "0"), now: t0))
        XCTAssertFalse(s.accepts(s.value.uppercased() == s.value ? "x" : s.value.uppercased(), now: t0))
        XCTAssertFalse(s.accepts(s.value, now: t0.addingTimeInterval(LinkState.lifetime + 1)))
        XCTAssertFalse(s.accepts(s.value, now: t0.addingTimeInterval(-1)), "clock moved backwards")
    }

    func testRoundTripsThroughCodable() throws {
        let s = LinkState.make(now: t0)
        let back = try JSONDecoder().decode(LinkState.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        XCTAssertTrue(back.accepts(s.value, now: t0))
    }

    private final class Box { var data: Data? }

    private func freshStore() -> LinkStateStore {
        let box = Box()
        return LinkStateStore(load: { box.data }, save: { box.data = $0 })
    }

    func testStoreRejectsWhenNothingIsPending() {
        XCTAssertFalse(freshStore().consume("a", now: t0))
    }

    func testWrongStateDoesNotBurnThePendingOne() {
        let store = freshStore()
        let s = store.issue(now: t0)
        XCTAssertFalse(store.consume(nil, now: t0))
        XCTAssertFalse(store.consume(String(repeating: "0", count: 64), now: t0))
        XCTAssertTrue(store.consume(s.value, now: t0.addingTimeInterval(60)))
    }

    func testReplayAfterSuccessIsRejected() {
        let store = freshStore()
        let s = store.issue(now: t0)
        XCTAssertTrue(store.consume(s.value, now: t0))
        XCTAssertFalse(store.consume(s.value, now: t0))
    }

    func testExpiredStateIsRejected() {
        let store = freshStore()
        let s = store.issue(now: t0)
        XCTAssertFalse(store.consume(s.value, now: t0.addingTimeInterval(LinkState.lifetime + 1)))
    }

    func testNewSignInReplacesTheOldState() {
        let store = freshStore()
        let old = store.issue(now: t0)
        let new = store.issue(now: t0)
        XCTAssertFalse(store.consume(old.value, now: t0))
        XCTAssertTrue(store.consume(new.value, now: t0))
    }
}
