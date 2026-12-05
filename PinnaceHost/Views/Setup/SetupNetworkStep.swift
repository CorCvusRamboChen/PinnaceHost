import Foundation
import SwiftUI

/// How phones find this Mac: the addresses on its own network, of which the person keeps those phones are given, and
/// signing in to Cloudflare for phones elsewhere.
struct SetupNetworkStep: View {
  let model: HostModel
  @State private var hidden = LocalMac.hiddenIPs

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      SetupHeader(title: .Setup.networkTitle, detail: .Setup.networkDetail)
      SetupSection(title: .Setup.localNetwork, footer: .Setup.localNetworkFooter) {
        // Addresses change as the Mac joins another network or gets a new lease.
        TimelineView(.periodic(from: .now, by: 2)) { _ in localNetwork }
      }
      if let tailscale = model.tailscale {
        SetupSection(title: .Setup.tailscaleTitle) { tailscaleCard(tailscale) }
      }
      if let remote = model.remote {
        SetupSection(title: .Setup.cloudflareTitle) { cloudflare(remote) }
      }
    }
  }

  @ViewBuilder private var localNetwork: some View {
    if let failure = model.relayFailure {
      SetupRow {
        Label { Text(failure.message) } icon: { Image(systemName: "xmark.octagon.fill") }
          .foregroundStyle(.red)
      }
      Divider()
    }
    SetupRow {
      Text(.Setup.localName)
      Spacer()
      if let name = LocalMac.localName { CopyableText(text: name) } else { Text(.Setup.notSet).foregroundStyle(.secondary) }
    }
    let ips = LocalMac.ips
    ForEach(ips, id: \.self) { ip in
      Divider()
      SetupRow {
        Toggle(isOn: Binding(get: { !hidden.contains(ip) }, set: { hide(ip, !$0) })) {
          Text(ip).monospaced()
        }
        .toggleStyle(.checkbox)
        Spacer()
        Text(.Setup.ipAddress).foregroundStyle(.secondary)
      }
    }
    if ips.isEmpty {
      Divider()
      SetupRow {
        Label { Text(.Setup.noNetwork) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
          .foregroundStyle(.orange)
      }
    }
  }

  private func hide(_ ip: String, _ hides: Bool) {
    if hides { hidden.insert(ip) } else { hidden.remove(ip) }
    LocalMac.hiddenIPs = hidden
    // Phones get the change now rather than at the next listing.
    model.remote?.relist()
    if let trust = model.trust { Task { await trust.syncAccount() } }
  }

  @ViewBuilder private func tailscaleCard(_ tailscale: TailscaleAccess) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if case .off = tailscale.phase {
        HStack(spacing: 14) {
          Image(systemName: "point.3.filled.connected.trianglepath.dotted")
            .font(.title2)
            .foregroundStyle(.blue)
          Text(.Setup.tailscaleIntro)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 12)
          Button(String(localized: .Remote.customServer)) { tailscale.configure() }
          Button(String(localized: .Setup.signInTailscale)) { tailscale.signIn(custom: false) }
            .buttonStyle(.borderedProminent)
        }
        if let failure = tailscale.failure {
          Text(failure.message)
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
      } else {
        TailscaleSection(tailscale: tailscale)
      }
    }
    .padding(14)
  }

  @ViewBuilder private func cloudflare(_ remote: RemoteAccess) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if case .off = remote.phase {
        HStack(spacing: 14) {
          Image(systemName: "cloud.fill")
            .font(.title2)
            .foregroundStyle(.orange)
          Text(
            model.cloudKitChannel != nil ? LocalizedStringResource.Setup.cloudflareIntroWithICloud : .Setup.cloudflareIntro
          )
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 12)
          Button(String(localized: .Setup.signInCloudflare)) { remote.confirm() }
        }
        if let failure = remote.failure {
          Text(failure)
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
      } else {
        RemoteSection(remote: remote)
      }
    }
    .padding(14)
  }
}
