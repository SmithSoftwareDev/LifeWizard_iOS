import Foundation
import XCTest
@testable import LifeWizard

final class ConversationScrollFollowPolicyTests: XCTestCase {
    private func key(_ value: Int, time: Double? = nil) -> ConversationScrollKey {
        ConversationScrollKey(ConversationMessage(
            id: UUID(uuidString: String(format: "00000000-0000-4000-8000-%012x", value))!,
            role: .user, content: "Synthetic", createdAt: Date(timeIntervalSince1970: time ?? Double(value))))
    }

    func testOrdinaryAndRollingAppend() {
        let a = key(1), b = key(2), c = key(3), d = key(4)
        XCTAssertTrue(ConversationScrollFollowPolicy.isAppend(previous: [a, b], current: [a, b, c]))
        XCTAssertTrue(ConversationScrollFollowPolicy.isAppend(previous: [a, b, c], current: [b, c, d]))
    }

    func testMutationsAndDisjointWindowsAreNotAppends() {
        let a = key(1), b = key(2), c = key(3), d = key(4)
        for current in [[a, b], [a, c, b], [a, b, c], [key(1, time: 0), a, b, c],
                        [a, b, b, c], [b, c], [d], [a, c, d]] {
            XCTAssertFalse(ConversationScrollFollowPolicy.isAppend(previous: [a, b, c], current: current))
        }
        XCTAssertFalse(ConversationScrollFollowPolicy.isAppend(previous: [a, b], current: [a, key(2, time: 10), d]))
    }

    func testEqualTimestampUsesUUIDAsTieBreaker() {
        let a = key(1, time: 100), b = key(2, time: 100), c = key(3, time: 100)
        XCTAssertTrue(ConversationScrollFollowPolicy.isAppend(previous: [a, b], current: [a, b, c]))
        XCTAssertFalse(ConversationScrollFollowPolicy.isAppend(previous: [b, a], current: [b, a, c]))
    }

    func testGestureAndAttachmentInvalidateRequestsAndObservations() throws {
        var state = ConversationScrollState()
        let first = state.attach()
        let target = UUID()
        let request = try XCTUnwrap(state.request(target, intent: .initial))
        state.beginInteraction()
        XCTAssertFalse(state.permits(request, currentTarget: target, usableLayout: true))
        state.detach()
        let positionedBefore = state.positioned
        state.observe(distance: 0, attachment: first, target: target, requestToken: request.token)
        XCTAssertEqual(state.positioned, positionedBefore)
        XCTAssertFalse(state.followsLatest)
        let second = state.attach()
        XCTAssertNotEqual(first, second)
        let current = try XCTUnwrap(state.request(target, intent: .initial))
        state.didDispatch(current)
        state.observe(distance: 0, attachment: first, target: target, requestToken: current.token)
        XCTAssertFalse(state.followsLatest)
        XCTAssertNotNil(state.pending)
        state.observe(distance: 0, attachment: second, target: target, requestToken: current.token)
        XCTAssertTrue(state.positioned)
        state.observe(distance: 60, attachment: second, target: target, requestToken: nil)
        state.observe(distance: 0, attachment: second, target: target, requestToken: current.token)
        XCTAssertFalse(state.followsLatest, "An old command's geometry cannot undo browsing")
    }

    func testFlickAndAssistiveScrollingChangeFollowFromGeometry() throws {
        var state = ConversationScrollState()
        let attachment = state.attach(), target = UUID()
        let initial = try XCTUnwrap(state.request(target, intent: .initial))
        state.didDispatch(initial)
        state.observe(distance: 0, attachment: attachment, target: target, requestToken: initial.token)
        state.observe(distance: 30, attachment: attachment, target: target, requestToken: nil)
        XCTAssertFalse(state.followsLatest)
        state.beginInteraction()
        state.endInteraction()
        state.observe(distance: 2, attachment: attachment, target: target, requestToken: nil)
        XCTAssertTrue(state.followsLatest)
        state.observe(distance: 15, attachment: attachment, target: target, requestToken: nil)
        XCTAssertTrue(state.followsLatest, "Small fluctuations stay in the hysteresis band")
    }

    func testLatestRetargetsAcrossMultipleArrivalsAndGestureCancels() throws {
        let a = key(1), b = key(2), c = key(3), d = key(4)
        var state = ConversationScrollState()
        let attachment = state.attach()
        let initial = try XCTUnwrap(state.request(b.id, intent: .initial))
        state.didDispatch(initial)
        state.observe(distance: 0, attachment: attachment, target: b.id, requestToken: initial.token)
        state.observe(distance: 50, attachment: attachment, target: b.id, requestToken: nil)
        let old = try XCTUnwrap(state.request(b.id, intent: .latest))
        XCTAssertEqual(state.messagesChanged(previous: [a, b], current: [a, b, c]), .latest)
        let middle = try XCTUnwrap(state.request(c.id, intent: .latest))
        XCTAssertEqual(state.messagesChanged(previous: [a, b, c], current: [b, c, d]), .latest)
        let current = try XCTUnwrap(state.request(d.id, intent: .latest))
        XCTAssertFalse(state.permits(old, currentTarget: d.id, usableLayout: true))
        XCTAssertFalse(state.permits(middle, currentTarget: d.id, usableLayout: true))
        state.didDispatch(current)
        state.observe(distance: 100, attachment: attachment, target: d.id, requestToken: current.token)
        XCTAssertNotNil(state.pending)
        state.beginInteraction()
        XCTAssertNil(state.pending)
        state.observe(distance: 0, attachment: attachment, target: d.id, requestToken: current.token)
        XCTAssertFalse(state.followsLatest)
    }

    func testInitialRequestWaitsForLayoutAndFreshMeasurement() throws {
        var state = ConversationScrollState()
        let attachment = state.attach(), target = UUID()
        let request = try XCTUnwrap(state.request(target, intent: .initial))
        XCTAssertFalse(state.permits(request, currentTarget: target, usableLayout: false))
        XCTAssertTrue(state.permits(request, currentTarget: target, usableLayout: true))
        state.observe(distance: 0, attachment: attachment, target: target, requestToken: request.token)
        XCTAssertFalse(state.positioned, "A pre-dispatch sample cannot acknowledge a scroll")
        state.didDispatch(request)
        state.observe(distance: 0, attachment: attachment, target: target, requestToken: nil)
        XCTAssertFalse(state.positioned)
        state.observe(distance: -300, attachment: attachment, target: target, requestToken: request.token)
        XCTAssertTrue(state.positioned, "A short transcript may end above the viewport")
    }

    func testInvalidTargetAndUnrelatedReplacementNeverFollow() throws {
        let a = key(1), b = key(2), c = key(3)
        XCTAssertNil(ConversationScrollState.validTarget([a, b, b]))
        XCTAssertEqual(ConversationScrollState.validTarget([a, b]), b.id)
        var state = ConversationScrollState()
        let attachment = state.attach()
        let initial = try XCTUnwrap(state.request(b.id, intent: .initial))
        state.didDispatch(initial)
        state.observe(distance: 0, attachment: attachment, target: b.id, requestToken: initial.token)
        _ = try XCTUnwrap(state.request(b.id, intent: .latest))
        XCTAssertNil(state.messagesChanged(previous: [a, b], current: [c]))
        XCTAssertNil(state.pending)
    }

    func testDragEndsAfterFinalBottomObservation() throws {
        var state = ConversationScrollState()
        let attachment = state.attach(), target = UUID()
        let initial = try XCTUnwrap(state.request(target, intent: .initial))
        state.didDispatch(initial)
        state.observe(distance: 0, attachment: attachment, target: target, requestToken: initial.token)
        state.beginInteraction()
        state.observe(distance: 0, attachment: attachment, target: target, requestToken: nil)
        XCTAssertFalse(state.followsLatest)
        state.endInteraction()
        XCTAssertTrue(state.followsLatest, "A final observation before finger lift remains valid")
    }

    func testUnrelatedReplacementCancelsUnpositionedLatestIntent() throws {
        let a = key(1), b = key(2)
        var state = ConversationScrollState()
        _ = state.attach()
        _ = try XCTUnwrap(state.request(a.id, intent: .latest))
        XCTAssertNil(state.messagesChanged(previous: [a], current: [b]))
        XCTAssertNil(state.pending)
    }

    func testDragAlignmentNeverAuthorizesAnAppendWhileFingerIsDown() throws {
        let a = key(1), b = key(2), c = key(3)
        var state = ConversationScrollState()
        let attachment = state.attach()
        state.beginInteraction()
        state.observe(distance: 0, attachment: attachment, target: a.id, requestToken: nil)
        XCTAssertFalse(state.followsLatest)
        XCTAssertNil(state.request(a.id, intent: .following))
        XCTAssertNil(state.messagesChanged(previous: [a], current: [a, b]))
        state.observe(distance: 0, attachment: attachment, target: b.id, requestToken: nil)
        state.observe(distance: 60, attachment: attachment, target: b.id, requestToken: nil)
        state.endInteraction()
        XCTAssertFalse(state.followsLatest, "The final departure supersedes the earlier bottom sample")
        XCTAssertNil(state.messagesChanged(previous: [a, b], current: [a, b, c]))
        state.observe(distance: 2, attachment: attachment, target: c.id, requestToken: nil)
        XCTAssertEqual(state.messagesChanged(previous: [a, b, c], current: [a, b, c, key(4)]), .following)
    }

    func testSameTailMutationPreventsStaleLatestDispatchAndAcknowledgment() throws {
        let a = key(1), b = key(2), c = key(3)
        let original = [a, b, c], replacement = [a, c]
        var state = ConversationScrollState()
        let attachment = state.attach()
        let request = try XCTUnwrap(state.request(c.id, intent: .latest, history: original))
        XCTAssertTrue(state.permits(request, currentTarget: c.id, usableLayout: true, currentHistory: original))
        // A model update can be visible before the change handler revokes the request.
        XCTAssertFalse(state.permits(request, currentTarget: ConversationScrollState.validTarget(replacement),
                                     usableLayout: true, currentHistory: replacement))
        // A dispatch which actually occurred before the mutation still needs fresh evidence.
        state.didDispatch(request)
        state.observe(distance: 0, attachment: attachment,
                      target: ConversationScrollState.validTarget(replacement), requestToken: request.token,
                      currentHistory: replacement)
        XCTAssertFalse(state.positioned)
        XCTAssertFalse(state.followsLatest)
        XCTAssertEqual(state.pending, request)
        XCTAssertNil(state.messagesChanged(previous: original, current: replacement))
        XCTAssertNil(state.pending)
        state.observe(distance: 0, attachment: attachment, target: c.id, requestToken: request.token)
        XCTAssertFalse(state.positioned)
        XCTAssertFalse(state.followsLatest)
        let fresh = try XCTUnwrap(state.request(c.id, intent: .latest, history: replacement))
        XCTAssertTrue(state.permits(fresh, currentTarget: c.id, usableLayout: true, currentHistory: replacement))
        state.didDispatch(fresh)
        state.observe(distance: 0, attachment: attachment, target: c.id, requestToken: fresh.token,
                      currentHistory: replacement)
        XCTAssertTrue(state.positioned)
        XCTAssertTrue(state.followsLatest)
    }

    func testScrollRetriesNeedFreshGeometryAndCannotExpireAReplacement() throws {
        var state = ConversationScrollState()
        let attachment = state.attach()
        let history = [key(1), key(2)]
        let target = try XCTUnwrap(history.last?.id)
        let first = try XCTUnwrap(state.request(target, intent: .latest, history: history))
        for _ in 0..<3 {
            XCTAssertTrue(state.permits(first, currentTarget: target, usableLayout: true, currentHistory: history))
            state.didDispatch(first)
            state.observe(distance: 70, attachment: attachment, target: target, requestToken: first.token, currentHistory: history)
            XCTAssertFalse(state.followsLatest)
        }
        let retry = try XCTUnwrap(state.request(target, intent: .latest, history: history))
        state.expire(first)
        XCTAssertEqual(state.pending, retry)
        state.didDispatch(retry)
        state.observe(distance: 0, attachment: attachment, target: target, requestToken: first.token, currentHistory: history)
        XCTAssertFalse(state.followsLatest)
        state.expire(retry)
        XCTAssertNil(state.pending)
        XCTAssertFalse(state.followsLatest)
        XCTAssertFalse(state.permits(retry, currentTarget: target, usableLayout: true, currentHistory: history))
        state.observe(distance: 0, attachment: attachment, target: target, requestToken: retry.token, currentHistory: history)
        XCTAssertFalse(state.followsLatest)
    }

    func testResetDoesNotGrantPresentationAuthority() throws {
        var state = ConversationScrollState()
        let oldAttachment = state.attach()
        let request = try XCTUnwrap(state.request(UUID(), intent: .initial))
        state.reset()
        XCTAssertFalse(state.attached)
        XCTAssertFalse(state.positioned)
        XCTAssertFalse(state.permits(request, currentTarget: request.target, usableLayout: true))
        state.observe(distance: 0, attachment: oldAttachment, target: request.target, requestToken: request.token)
        XCTAssertFalse(state.positioned)
    }
}
