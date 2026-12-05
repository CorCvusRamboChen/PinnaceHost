import AppKit
import Foundation
import Observation
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private let log = Logger.host("CloudKitSignal")

/// Watches the private CloudKit `Signals` zone for ICE offers from devices on this Mac's iCloud account, woken at once
/// by silent APNs zone pushes (`CKRecordZoneSubscription`) with a lightweight poll fallback for Developer ID builds and
/// `apsd` rate-limiting.
@Observable
final class CloudKitSignalChannel {
  private(set) var failure: String?

  private let mailbox: CloudKitMailbox
  private let deviceKey: String
  private let hasSessions: () -> Bool
  private let responder: AfarResponder
  @ObservationIgnored private var loopTask: Task<Void, Never>?
  @ObservationIgnored private var wakeTask: Task<Void, Never>?

  init(
    containerIdentifier: String,
    deviceKey: String,
    hasSessions: @escaping () -> Bool = { false },
    responder: AfarResponder
  ) {
    mailbox = CloudKitMailbox(containerIdentifier: containerIdentifier)
    self.deviceKey = deviceKey
    self.hasSessions = hasSessions
    self.responder = responder
    loopTask = Task { [weak self] in
      await self?.runLoop()
    }
    wakeTask = Task { [weak self] in
      for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification) {
        guard let self else { return }
        NSApplication.shared.registerForRemoteNotifications()
        try? await self.mailbox.subscribe()
        CloudKitMailbox.postPush()
      }
    }
  }

  deinit {
    loopTask?.cancel()
    wakeTask?.cancel()
  }

  private func runLoop() async {
    do {
      try await mailbox.subscribe()
      failure = nil
    } catch where error.isCloudKitCancellation {
      return
    } catch {
      log.error("CloudKit signal subscription failed: \(String(describing: error), privacy: .public)")
      failure = "无法订阅 iCloud 连接通知：\(error.localizedDescription)"
    }
    while !Task.isCancelled {
      await drain()
      await Self.waitForPushOrDelay(hasSessions() ? .seconds(20) : .seconds(3))
    }
  }

  private static func waitForPushOrDelay(_ delay: Duration) async {
    await withTaskGroup(of: Void.self) { group in
      group.addTask { for await _ in CloudKitMailbox.pushes() { return } }
      group.addTask { try? await Task.sleep(for: delay) }
      await group.next()
      group.cancelAll()
    }
  }

  private func drain() async {
    do {
      let signals = try await mailbox.takeSignals(for: deviceKey)
      failure = nil
      for envelope in signals {
        guard case .offer(let offer) = envelope.body else { continue }
        let mailbox = self.mailbox
        let deviceKey = self.deviceKey
        let responder = self.responder
        Task {
          await responder.respond(to: offer, from: envelope.sender, via: "cloudkit", servers: [StunServers.entry]) {
            answer in
            try await mailbox.send(.answer(answer), from: deviceKey, to: envelope.sender)
          }
        }
      }
    } catch where error.isCloudKitCancellation {
      return
    } catch {
      log.error("Reading CloudKit signals failed: \(String(describing: error), privacy: .public)")
    }
  }
}
