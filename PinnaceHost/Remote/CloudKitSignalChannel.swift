import AppKit
import Foundation
import Observation
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private let log = Logger.host("CloudKitSignal")

/// Watches the private CloudKit `Signals` zone for ICE offers from devices on this Mac's iCloud account, woken by
/// silent APNs zone pushes (`CKRecordZoneSubscription`) and on wake from sleep—with zero background polling.
@Observable
final class CloudKitSignalChannel {
  private(set) var failure: String?

  private let mailbox: CloudKitMailbox
  private let deviceKey: String
  private let responder: AfarResponder
  @ObservationIgnored private var pushTask: Task<Void, Never>?
  @ObservationIgnored private var wakeTask: Task<Void, Never>?

  init(containerIdentifier: String, deviceKey: String, responder: AfarResponder) {
    mailbox = CloudKitMailbox(containerIdentifier: containerIdentifier)
    self.deviceKey = deviceKey
    self.responder = responder
    pushTask = Task { [weak self] in
      await self?.ensureSubscribedAndDrain()
      for await _ in CloudKitMailbox.pushes() {
        guard let self else { return }
        await self.drain()
      }
    }
    wakeTask = Task { [weak self] in
      for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification) {
        guard let self else { return }
        NSApplication.shared.registerForRemoteNotifications()
        await self.ensureSubscribedAndDrain()
      }
    }
  }

  deinit {
    pushTask?.cancel()
    wakeTask?.cancel()
  }

  private func ensureSubscribedAndDrain() async {
    do {
      try await mailbox.subscribe()
      failure = nil
    } catch where error.isCloudKitCancellation {
      return
    } catch {
      log.error("CloudKit signal subscription failed: \(String(describing: error), privacy: .public)")
      failure = "无法订阅 iCloud 连接通知：\(error.localizedDescription)"
    }
    await drain()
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
    } catch {
      log.error("Reading CloudKit signals failed: \(String(describing: error), privacy: .public)")
    }
  }
}
