import SwiftUI

@main
struct PinnaceHostApp: App {
  @State private var model = HostModel()

  var body: some Scene {
    MenuBarExtra("Pinnace", image: "MenuBarIcon") {
      HostPanel(model: model)
    }
    .menuBarExtraStyle(.window)
  }
}
