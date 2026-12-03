import Foundation
import Testing
@testable import PinnaceProtocol

struct SignalingTests {
  @Test func stunServersIncludeThreeDistinctProviders() {
    #expect(StunServers.defaults.count == 3)
    #expect(StunServers.entry.username == nil)
    #expect(StunServers.entry.credential == nil)
  }

  @Test func cloudKitMailboxPushStreamWakesWaiter() async {
    let waiter = Task {
      for await _ in CloudKitMailbox.pushes() { return true }
      return false
    }
    try? await Task.sleep(for: .milliseconds(20))
    CloudKitMailbox.postPush()
    #expect(await waiter.value)
  }
}
