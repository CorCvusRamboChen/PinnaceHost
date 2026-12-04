import Foundation
@testable import PinnaceProtocol
import Testing

@Test func `touch bar items survive a CBOR round trip`() throws {
  let bar = ControlResponse.touchBar(
    pid: 501,
    items: [
      .buttons([
        TouchBarButton(path: [0, 0, 0], symbol: "chevron.left", isEnabled: false),
        TouchBarButton(path: [0, 0, 1], symbol: "chevron.right"),
      ]),
      .scrubber(
        id: [0, 1],
        items: [
          TouchBarButton(path: [0, 1, 0], symbol: "circle.slash"),
          TouchBarButton(path: [0, 1, 1], color: 0xFF2600, isSelected: true),
        ]
      ),
      .slider(
        TouchBarSlider(path: [0, 2], title: "透明度", value: 0.75, color: 0x0088FF)
      ),
    ]
  )
  let decoded = try ControlResponse.decode(CBOREncoder().encode(bar))
  #expect(decoded == bar)
}
