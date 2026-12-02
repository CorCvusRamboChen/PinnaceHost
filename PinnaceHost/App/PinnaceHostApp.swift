import PinnaceHostKit
import SwiftUI

/// Runs the app, unless the executable was run to build the Touch Bar symbol index, which ends before any UI.
@main
enum Main {
  static func main() {
    if CommandLine.arguments.contains(TouchBarSymbols.indexArgument) { return TouchBarSymbols.writeIndex() }
    PinnaceHostApp.main()
  }
}

struct PinnaceHostApp: App {
  @State private var model = HostModel()
  @State private var permissions = HostPermissions()
  @State private var updater = HostUpdater()
  @NSApplicationDelegateAdaptor private var delegate: HostAppDelegate
  @AppStorage(SetupView.finishedKey) private var setupFinished = false
  @AppStorage(SetupView.resumesKey) private var setupResumes = false

  var body: some Scene {
    MenuBarExtra("Pinnace", image: "MenuBarIcon") {
      HostPanel(model: model, permissions: permissions, updater: updater)
    }
    .menuBarExtraStyle(.window)

    // Only a menu bar app otherwise: this window comes up by itself until setup is finished once, or when the app quit
    // with it open, and afterwards from the panel.
    Window("设置 Pinnace Host", id: SetupView.windowID) {
      SetupView(model: model, permissions: permissions)
    }
    .windowResizability(.contentSize)
    .windowStyle(.hiddenTitleBar)
    .restorationBehavior(.disabled)
    .defaultLaunchBehavior(setupFinished && !setupResumes ? .suppressed : .presented)
  }
}
