import Foundation
import PinnaceProtocol
import Testing

private func json(_ text: String) -> Data { Data(text.utf8) }

private let sessionOptions = #""options":{"display":{"pixelWidth":1180,"pixelHeight":2556},"maxBitrate":20000000,"decodesFullChroma":true,"highDynamicRange":false,"fitsContent":true,"videoCodecs":["hevc"],"audioCodecs":["aac-eld"]}"#

@Test func knownRequestsDecode() throws {
  #expect(try ControlRequest.decode(json(#"{"takeControl":{}}"#)) == .takeControl)
  #expect(try ControlRequest.decode(json(#"{"resizeDisplay":{"pixelWidth":1180,"pixelHeight":2556}}"#))
    == .resizeDisplay(pixelWidth: 1180, pixelHeight: 2556))
  #expect(try ControlRequest.decode(json(#"{"beginSession":{\#(sessionOptions),"role":"control"}}"#))
    == .beginSession(options: SessionOptions(
      display: DisplayGeometry(pixelWidth: 1180, pixelHeight: 2556), maxBitrate: 20_000_000,
      decodesFullChroma: true, highDynamicRange: false, maxFrameRate: nil, fitsContent: true,
      videoCodecs: [.hevc], audioCodecs: [.aacELD]
    ), role: .control))
}

@Test func unknownRequestIsRefused() {
  #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(json(#"{"noSuchMessage":{}}"#)) }
}

@Test func unknownFieldOfAFieldlessRequestIsRefused() {
  #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(json(#"{"takeControl":{"force":true}}"#)) }
}

@Test func unknownFieldOfARequestIsRefused() {
  #expect(throws: WireError.malformed(.control)) {
    try ControlRequest.decode(json(#"{"resizeDisplay":{"pixelWidth":1180,"pixelHeight":2556,"scale":2}}"#))
  }
}

@Test func unknownFieldInANestedModelIsRefused() {
  let nested = #"{"beginSession":{"options":{"display":{"pixelWidth":1180,"pixelHeight":2556,"scale":2},"#
    + #""maxBitrate":20000000,"decodesFullChroma":true,"highDynamicRange":false,"fitsContent":true,"#
    + #""videoCodecs":["hevc"],"audioCodecs":["aac-eld"]},"role":"control"}}"#
  #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(json(nested)) }
}

@Test func nullIsReadAsAnAbsentOptional() throws {
  let withNull = #"{"beginSession":{"options":{"display":{"pixelWidth":1180,"pixelHeight":2556},"maxBitrate":20000000,"#
    + #""decodesFullChroma":true,"highDynamicRange":false,"maxFrameRate":null,"fitsContent":true,"#
    + #""videoCodecs":["hevc"],"audioCodecs":["aac-eld"]},"role":"control"}}"#
  let withoutNull = #"{"beginSession":{\#(sessionOptions),"role":"control"}}"#
  #expect(try ControlRequest.decode(json(withNull)) == ControlRequest.decode(json(withoutNull)))
  #expect(try ControlResponse.decode(json(#"{"textInputFocus":{"state":null}}"#)) == .textInputFocus(state: nil))
}

@Test func nullForARequiredFieldIsRefused() {
  #expect(throws: WireError.malformed(.control)) { try ControlRequest.decode(json(#"{"openApp":{"path":null}}"#)) }
}

@Test func unknownFieldInAResponseIsRefused() {
  let hello = #"{"hello":{"capabilities":{"computerName":"Studio","platform":"macos","features":["launcher"],"#
    + #""version":2}}}"#
  #expect(throws: WireError.malformed(.control)) { try ControlResponse.decode(json(hello)) }
}

@Test func knownResponsesDecode() throws {
  #expect(try ControlResponse.decode(json(#"{"hello":{"capabilities":{"computerName":"Studio","platform":"macos","features":["launcher"]}}}"#))
    == .hello(capabilities: HostCapabilities(computerName: "Studio", platform: .macos, features: [.launcher], controller: nil)))
  #expect(try ControlResponse.decode(json(#"{"textInputFocus":{}}"#)) == .textInputFocus(state: nil))
}
