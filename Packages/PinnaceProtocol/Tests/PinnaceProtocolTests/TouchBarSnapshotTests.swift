import CoreGraphics
import Foundation
@testable import PinnaceProtocol
import Testing

@Test func `snapshot survives a CBOR round trip`() throws {
  let snapshot = TouchBarSnapshot(
    bundleID: "com.apple.Music",
    elements: [
      TouchBarElement(
        role: "AXFunctionRowTopLevelElement",
        frame: CGRect(x: 80, y: 0, width: 685, height: 30),
        children: [
          TouchBarElement(
            role: "AXButton", title: "上一个", label: "上一个", symbol: "backward.end.fill", isPressable: true,
            isEnabled: false, frame: CGRect(x: 79, y: -1, width: 66, height: 32)),
          TouchBarElement(role: "AXSlider", label: "时间线", value: "〇秒", frame: CGRect(x: 290, y: 0, width: 470, height: 30)),
        ]
      )
    ]
  )
  let decoded = try CBORDecoder().decode(TouchBarSnapshot.self, from: CBOREncoder().encode(snapshot))
  #expect(decoded == snapshot)
}
