import Foundation
import Testing
@testable import PinnaceProtocol

struct SignalingTests {
  @Test func stunServersIncludeThreeDistinctProviders() {
    #expect(StunServers.defaults.count == 3)
    #expect(StunServers.entry.username == nil)
    #expect(StunServers.entry.credential == nil)
  }

  @Test func cloudKitMailboxPushWakesWaiter() async {
    let seen = CloudKitMailbox.pushCount
    let waiter = Task {
      let started = ContinuousClock.now
      await CloudKitMailbox.waitForPush(after: seen, upTo: .seconds(10))
      return ContinuousClock.now - started
    }
    try? await Task.sleep(for: .milliseconds(20))
    CloudKitMailbox.postPush()
    #expect(await waiter.value < .seconds(5))
  }

  @Test func cloudKitMailboxPushBeforeWaitIsNotMissed() async {
    let seen = CloudKitMailbox.pushCount
    CloudKitMailbox.postPush()
    let started = ContinuousClock.now
    await CloudKitMailbox.waitForPush(after: seen, upTo: .seconds(10))
    #expect(ContinuousClock.now - started < .seconds(5))
  }

  @Test func offerWithRelayCandidates() {
    let relayed = SignalBody.Ice(
      attempt: "a", ufrag: "u", pwd: "p",
      candidates: ["candidate:1 1 udp 16777215 203.0.113.9 50000 typ relay raddr 0.0.0.0 rport 0"], nat: .unknown
    )
    let direct = SignalBody.Ice(
      attempt: "a", ufrag: "u", pwd: "p",
      candidates: ["candidate:1 1 udp 2130706431 192.168.1.20 61234 typ host"], nat: .independent
    )
    #expect(relayed.hasRelayCandidates)
    #expect(!direct.hasRelayCandidates)
  }
}
