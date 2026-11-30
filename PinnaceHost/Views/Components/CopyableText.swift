import AppKit
import SwiftUI

/// Text that is copied to the pasteboard with a click, and says so for a moment.
struct CopyableText: View {
  let text: String
  @State private var copied = false

  var body: some View {
    Button {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(text, forType: .string)
      copied = true
      Task {
        try? await Task.sleep(for: .seconds(1.2))
        copied = false
      }
    } label: {
      HStack(spacing: 6) {
        Text(text).monospaced()
        Image(systemName: copied ? "checkmark" : "doc.on.doc")
          .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.tertiary))
          .contentTransition(.symbolEffect(.replace))
      }
    }
    .buttonStyle(.plain)
    .help("拷贝")
  }
}
