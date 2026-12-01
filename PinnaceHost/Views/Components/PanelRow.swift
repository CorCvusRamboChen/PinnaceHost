import SwiftUI

/// A row as in the system's menu bar menus: a symbol in a circle, filled with the accent colour when what it stands for
/// is on, a title and a detail, and a highlight under the pointer. `trailing` is told whether the pointer is over it.
struct PanelRow<Trailing: View>: View {
  let symbol: String
  var active = false
  var tint: Color?
  let title: String
  var detail: String?
  @ViewBuilder var trailing: (_ hovered: Bool) -> Trailing
  @State private var hovered = false

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: symbol)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(active ? AnyShapeStyle(.white) : tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary))
        .frame(width: 26, height: 26)
        .background(active ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), in: .circle)
      VStack(alignment: .leading, spacing: 1) {
        Text(title)
        if let detail {
          Text(detail)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      .lineLimit(1)
      Spacer(minLength: 8)
      trailing(hovered)
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 4)
    .background(hovered ? AnyShapeStyle(.quaternary.opacity(0.7)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 8))
    .contentShape(.rect)
    .onHover { hovered = $0 }
  }
}

extension PanelRow where Trailing == EmptyView {
  init(symbol: String, active: Bool = false, tint: Color? = nil, title: String, detail: String? = nil) {
    self.init(symbol: symbol, active: active, tint: tint, title: title, detail: detail) { _ in EmptyView() }
  }
}
