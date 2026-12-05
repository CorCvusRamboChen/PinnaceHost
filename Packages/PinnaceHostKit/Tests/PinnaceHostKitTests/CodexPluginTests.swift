import Foundation
@testable import PinnaceHostKit
import PinnaceProtocol
import SQLite3
import Testing

@Test func rolloutParserHandlesIncrementalLinesToolOutputsAndPatches() {
  var parser = CodexRolloutState()
  let header = """
    {"timestamp":"2026-12-04T12:00:00Z","type":"session_meta","payload":{"id":"019d0000-1111-7000-8000-000000000001","cwd":"/Users/dev/app","originator":"Codex Desktop"}}
    {"timestamp":"2026-12-04T12:00:01Z","type":"turn_context","payload":{"cwd":"/Users/dev/app","approval_policy":"on-request"}}
    {"timestamp":"2026-12-04T12:00:01Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}
    {"timestamp":"2026-12-04T12:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context><cwd>/Users/dev/app</cwd></environment_context>\\n## My request for Codex:\\nFix failing tests"}]}}
    {"timestamp":"2026-12-04T12:00:02Z","type":"response_item","payload":{"type":"reasoning","summary":[{"type":"summary_text","text":"Inspecting test suite"}]}}
    {"timestamp":"2026-12-04T12:00:03Z","type":"response_item","payload":{"type":"function_call","call_id":"call_1","name":"shell","arguments":"{\\"command\\":[\\"bash\\",\\"-lc\\",\\"swift test\\"],\\"workdir\\":\\"/Users/dev/app\\"}"}}

    """
  let partialLine = """
    {"timestamp":"2026-12-04T12:00:04Z","type":"response_item","payload":{"type":"function_call_output","call_id":"call_1","output":"{\\"output\\":\\"1 passed\\",\\"metadata\\":{\\"exit_code\\":0}}"}}
    """

  // Feed complete lines plus an unfinished trailing line without a newline.
  let firstChunk = Data((header + partialLine).utf8)
  let firstDelta = parser.consume(firstChunk, from: 0)
  #expect(parser.sessionID == "019d0000-1111-7000-8000-000000000001")
  #expect(parser.cwd == "/Users/dev/app")
  #expect(parser.firstPromptTitle == "Fix failing tests")
  #expect(parser.cursor == UInt64(header.utf8.count))
  #expect(firstDelta.count == 3)
  #expect(firstDelta[0].body == .input(text: "Fix failing tests"))
  #expect(firstDelta[1].body == .thought(text: "Inspecting test suite"))
  #expect(firstDelta[2].body == .command(command: "swift test", cwd: "/Users/dev/app", output: "", exitCode: nil, isRunning: true))
  #expect(parser.pendingCall?.id == "call_1")
  #expect(parser.status == .running(activity: .running(command: "swift test")))

  // Complete the buffered line, apply a patch, reply, and finish the turn.
  let finishChunk = """
    \(partialLine)
    {"timestamp":"2026-12-04T12:00:05Z","type":"response_item","payload":{"type":"custom_tool_call","call_id":"call_2","name":"apply_patch","input":"*** Begin Patch\\n*** Update File: Sources/App.swift\\n@@\\n-old\\n+new\\n*** End Patch"}}
    {"timestamp":"2026-12-04T12:00:06Z","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"call_2","output":"Success"}}
    {"timestamp":"2026-12-04T12:00:07Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"All tests pass now."}]}}
    {"timestamp":"2026-12-04T12:00:08Z","type":"event_msg","payload":{"type":"task_complete"}}

    """
  let secondDelta = parser.consume(Data(finishChunk.utf8), from: parser.cursor)
  #expect(parser.pendingCall == nil)
  #expect(parser.status == .completed(detail: nil))
  #expect(secondDelta.count == 3)
  #expect(secondDelta[0] == SurfaceBlock(
    id: "call:call_1",
    body: .command(command: "swift test", cwd: "/Users/dev/app", output: "1 passed", exitCode: 0, isRunning: false)
  ))
  #expect(secondDelta[1].id == "call:call_2")
  #expect(secondDelta[1].body == .patch(
    files: ["App.swift"], diff: "*** Begin Patch\n*** Update File: Sources/App.swift\n@@\n-old\n+new\n*** End Patch"
  ))
  #expect(secondDelta[2].body == .markdown(text: "All tests pass now."))
  #expect(parser.blocks.count == 5)
}

@Test func rolloutParserSaysWhatTheAgentDoesAsCases() {
  var parser = CodexRolloutState()
  func feed(_ line: String) {
    _ = parser.consume(Data((line + "\n").utf8), from: parser.cursor)
  }
  feed(#"{"type":"event_msg","payload":{"type":"task_started"}}"#)
  #expect(parser.status == .running(activity: .thinking))
  feed(#"{"type":"response_item","payload":{"type":"reasoning","summary":[{"type":"summary_text","text":"Reading the tests\nthen more"}]}}"#)
  #expect(parser.status == .running(activity: .reasoning(text: "Reading the tests")))
  feed(#"{"type":"response_item","payload":{"type":"custom_tool_call","call_id":"c","name":"apply_patch","input":"*** Begin Patch\n*** Add File: a/One.swift\n*** Delete File: Two.swift\n*** End Patch"}}"#)
  #expect(parser.status == .running(activity: .editing(files: ["One.swift", "Two.swift"])))
  #expect(parser.pendingCall?.command == "apply_patch One.swift Two.swift")
  feed(#"{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c","output":"Success"}}"#)
  #expect(parser.status == .running(activity: .continuing))
}

@Test func codexPluginReadsSQLiteThreadsAndStreamsLiveAppends() async throws {
  let root = FileManager.default.temporaryDirectory.appending(path: "codex-test-\(UUID().uuidString)")
  let dayDir = root.appending(path: "sessions/2026/12/04")
  try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }

  let threadID = "019d0000-2222-7000-8000-000000000002"
  let rolloutURL = dayDir.appending(path: "rollout-2026-12-04T21-00-00-\(threadID).jsonl")
  let initialLines = """
    {"timestamp":"2026-12-04T12:00:00Z","type":"session_meta","payload":{"id":"\(threadID)","cwd":"/tmp/demo"}}
    {"timestamp":"2026-12-04T12:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Hello Codex"}]}}

    """
  try Data(initialLines.utf8).write(to: rolloutURL)

  // Create `state_5.sqlite` matching Codex Desktop's schema.
  let dbURL = root.appending(path: "state_5.sqlite")
  var db: OpaquePointer?
  #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
  sqlite3_exec(db, """
    CREATE TABLE threads (
      id TEXT PRIMARY KEY,
      cwd TEXT,
      title TEXT,
      archived INTEGER,
      rollout_path TEXT,
      updated_at INTEGER
    );
    INSERT INTO threads VALUES ('\(threadID)', '/tmp/demo', 'Demo Task', 0, '\(rolloutURL.path)', 1764850000);
    """, nil, nil, nil)
  sqlite3_close(db)

  let plugin = CodexPlugin(codexHome: root)
  let listed = try await plugin.threads()
  #expect(listed.count == 1)
  #expect(listed[0].id == threadID)
  #expect(listed[0].title == "Demo Task")
  #expect(listed[0].cwd == "/tmp/demo")

  var iterator = plugin.watch(id: threadID, from: 0).makeAsyncIterator()
  let first = try #require(try await iterator.next())
  #expect(first.reset == true)
  #expect(first.blocks.count == 1)
  #expect(first.blocks[0].body == .input(text: "Hello Codex"))

  // Append an assistant reply and completion to the live rollout file and verify `kqueue` wakes immediately.
  let appended = """
    {"timestamp":"2026-12-04T12:00:02Z","type":"response_item","payload":{"type":"agent_message","message":"Hi from Mac!"}}
    {"timestamp":"2026-12-04T12:00:03Z","type":"event_msg","payload":{"type":"task_complete"}}

    """
  let handle = try FileHandle(forWritingTo: rolloutURL)
  try handle.seekToEnd()
  try handle.write(contentsOf: Data(appended.utf8))
  try handle.close()

  let second = try #require(try await iterator.next())
  #expect(second.reset == false)
  #expect(second.blocks.contains { $0.body == .markdown(text: "Hi from Mac!") })
  #expect(second.status == .completed(detail: nil))
}
