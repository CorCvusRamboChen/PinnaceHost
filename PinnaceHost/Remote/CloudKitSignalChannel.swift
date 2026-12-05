import AppKit
import Foundation
import Observation
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private let log = Logger.host("CloudKitSignal")

/// Watches the private CloudKit `Signals` zone for ICE offers from devices on this Mac's iCloud account, woken at once
/// by silent APNs zone pushes (`CKRecordZoneSubscription`), and reading the zone anyway now and then in case a push
/// was lost (see `fallbackDelay`).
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
    let pushesAtLaunch = CloudKitMailbox.pushCount
    while !Task.isCancelled {
      let seen = CloudKitMailbox.pushCount
      await drain()
      await CloudKitMailbox.waitForPush(after: seen, upTo: fallbackDelay(pushesArrive: seen != pushesAtLaunch))
    }
  }

  /// How long to wait for a push before reading the zone anyway. Until a push has shown they reach this Mac (a
  /// Developer ID build or a throttled `apsd` may get none), every 3 s, as a phone waits on it; after, a poll only
  /// catches a lost push, so every 15 s. While a phone is connected a second rarely comes: every 30 s. Each read is a
  /// small request (`CloudKitMailbox.takeSignals` reads only changes), but it used to be the whole zone every 3 s.
  private func fallbackDelay(pushesArrive: Bool) -> Duration {
    if hasSessions() { return .seconds(30) }
    return pushesArrive ? .seconds(15) : .seconds(3)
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
          await responder.respond(to: offer, from: envelope.sender, via: "cloudkit") { answer in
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
