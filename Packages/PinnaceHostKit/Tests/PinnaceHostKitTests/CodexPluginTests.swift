import Foundation
@testable import PinnaceHostKit
import PinnaceProtocol
import Testing

@Test(arguments: [5, 300, 70_000])
func webSocketFramesRoundTrip(length: Int) {
  let payload = (0..<length).map { UInt8(truncatingIfNeeded: $0) }
  var reader = WebSocketReader(buffer: Array(WebSocketReader.frame(.text, payload)))
  #expect(reader.next() == .message(payload))
  #expect(reader.next() == nil)
  #expect(reader.buffer.isEmpty)
}

@Test func webSocketReaderJoinsFragmentsAroundPingsAndWaitsForWholeFrames() {
  // Server frames are unmasked: FIN bit, opcode, length, payload.
  let bytes: [UInt8] = [0x01, 2] + Array("ab".utf8) + [0x89, 1, 7] + [0x80, 1] + Array("c".utf8) + [0x81, 3]
  var reader = WebSocketReader(buffer: bytes)
  #expect(reader.next() == .ping([7]))
  #expect(reader.next() == .message(Array("abc".utf8)))
  #expect(reader.next() == nil)
  reader.buffer += Array("def".utf8) + [0x88, 0]
  #expect(reader.next() == .message(Array("def".utf8)))
  #expect(reader.next() == .close)
}

@Test func chatGPTAppTitlesMatchTheirThreads() {
  // The app collapses whitespace and cuts long previews short; a name the namer cut short ends in "…" either way.
  #expect(CodexDesktop.shows("Fix the  build", "Fix the\nbuild"))
  #expect(CodexDesktop.shows("Pinnace question test. Before anything else, call request_user_input w",
    "Pinnace question test. Before anything else, call request_user_input with one question"))
  #expect(CodexDesktop.shows("重构流程…", "重构流程…"))
  #expect(!CodexDesktop.shows("ChatGPT", "Fix the build"))
  #expect(!CodexDesktop.shows("", "Fix the build"))
}

@Test func codexItemsBecomeBlocks() throws {
  let items = """
    [
      {"type": "userMessage", "id": "u", "content": [{"type": "text", "text": "Fix it"}, {"type": "image", "url": "x"}]},
      {"type": "agentMessage", "id": "a", "text": "Done.", "phase": null},
      {"type": "reasoning", "id": "r", "summary": [], "content": []},
      {"type": "commandExecution", "id": "c", "command": "ls", "cwd": "/tmp", "status": "inProgress",
       "commandActions": [], "aggregatedOutput": null, "exitCode": null},
      {"type": "fileChange", "id": "f", "status": "completed",
       "changes": [{"path": "/src/a.swift", "kind": {"type": "update"}, "diff": "@@ -1 +1 @@"}]},
      {"type": "webSearch", "id": "w", "query": "swift"}
    ]
    """
  let blocks = try JSONDecoder().decode([CodexItem].self, from: Data(items.utf8)).map(\.block)
  #expect(blocks == [
    SurfaceBlock(id: "u", body: .input(text: "Fix it")),
    SurfaceBlock(id: "a", body: .markdown(text: "Done.")),
    SurfaceBlock(id: "r", body: .thought(text: "")),
    SurfaceBlock(id: "c", body: .command(command: "ls", cwd: "/tmp", output: "", exitCode: nil, isRunning: true)),
    SurfaceBlock(id: "f", body: .patch(files: ["a.swift"], diff: "/src/a.swift\n@@ -1 +1 @@")),
    nil,
  ])
}
