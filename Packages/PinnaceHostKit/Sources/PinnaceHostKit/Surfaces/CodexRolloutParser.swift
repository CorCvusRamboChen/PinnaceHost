import Foundation
import PinnaceProtocol

/// Incremental state machine for OpenAI Codex rollout `.jsonl` session transcripts (`~/.codex/sessions/.../rollout-*.jsonl`).
public struct CodexRolloutState: Sendable {
  public private(set) var cursor: UInt64 = 0
  public private(set) var sessionID: String?
  public private(set) var cwd: String?
  public private(set) var firstPromptTitle: String?
  public private(set) var isSubagent = false
  public private(set) var approvalPolicy: String?
  public private(set) var status: SurfaceStatus = .idle
  public private(set) var pendingCall: (id: String, command: String, startedAt: ContinuousClock.Instant)?

  private var allBlocks: [SurfaceBlock] = []
  private var indexByID: [String: Int] = [:]

  public init() {}

  public var blocks: [SurfaceBlock] { allBlocks }

  /// Consumes raw bytes read from `startOffset`, stopping at the last newline so half-written trailing lines stay
  /// buffered on disk until completed. Returns only the blocks added or updated in this chunk.
  public mutating func consume(_ data: Data, from startOffset: UInt64) -> [SurfaceBlock] {
    guard !data.isEmpty else {
      cursor = max(cursor, startOffset)
      return []
    }
    var changedOrder: [String] = []
    var changedSet: Set<String> = []

    var offset = 0
    let bytes = [UInt8](data)
    while let newline = bytes[offset...].firstIndex(of: 0x0A) {
      let lineOffset = startOffset + UInt64(offset)
      let slice = Data(bytes[offset..<newline])
      offset = newline + 1
      cursor = startOffset + UInt64(offset)
      guard !slice.isEmpty,
            let root = (try? JSONSerialization.jsonObject(with: slice)) as? [String: Any],
            let outerType = root["type"] as? String
      else { continue }
      let payload = root["payload"] as? [String: Any] ?? [:]
      parseLine(
        outerType: outerType, payload: payload, lineOffset: lineOffset,
        changedOrder: &changedOrder, changedSet: &changedSet
      )
    }
    return changedOrder.compactMap { id in indexByID[id].map { allBlocks[$0] } }
  }

  private mutating func record(
    _ block: SurfaceBlock, changedOrder: inout [String], changedSet: inout Set<String>
  ) {
    if let idx = indexByID[block.id] {
      allBlocks[idx] = block
    } else {
      indexByID[block.id] = allBlocks.count
      allBlocks.append(block)
    }
    if changedSet.insert(block.id).inserted {
      changedOrder.append(block.id)
    }
  }

  private mutating func parseLine(
    outerType: String,
    payload: [String: Any],
    lineOffset: UInt64,
    changedOrder: inout [String],
    changedSet: inout Set<String>
  ) {
    switch outerType {
    case "session_meta":
      if sessionID == nil, let id = payload["id"] as? String {
        sessionID = id
      }
      if let dir = payload["cwd"] as? String, !dir.isEmpty {
        cwd = dir
      }
      if payload["parent_thread_id"] != nil || (payload["thread_source"] as? String) == "subagent" {
        isSubagent = true
      }
      if let source = payload["source"] as? [String: Any], source["subagent"] != nil {
        isSubagent = true
      }

    case "turn_context":
      if let dir = payload["cwd"] as? String, !dir.isEmpty {
        cwd = dir
      }
      if let policy = payload["approval_policy"] as? String {
        approvalPolicy = policy
      }

    case "event_msg":
      let kind = payload["type"] as? String ?? ""
      switch kind {
      case "task_started":
        pendingCall = nil
        status = .running(activity: .thinking)
      case "task_complete":
        finishRunningCommands(changedOrder: &changedOrder, changedSet: &changedSet)
        pendingCall = nil
        status = .completed(detail: nil)
      case "turn_aborted":
        finishRunningCommands(changedOrder: &changedOrder, changedSet: &changedSet)
        pendingCall = nil
        status = .idle
      default:
        break
      }

    case "response_item":
      let kind = payload["type"] as? String ?? ""
      switch kind {
      case "message":
        let role = payload["role"] as? String ?? ""
        let text = Self.extractContentText(payload["content"])
        if role == "user" {
          let cleaned = Self.cleanUserPrompt(text)
          guard !cleaned.isEmpty else { return }
          if firstPromptTitle == nil {
            firstPromptTitle = Self.summarizeTitle(cleaned)
          }
          record(
            SurfaceBlock(id: "msg:\(lineOffset)", body: .input(text: cleaned)),
            changedOrder: &changedOrder, changedSet: &changedSet
          )
          status = .running(activity: .thinking)
        } else if role == "assistant" {
          let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !trimmed.isEmpty else { return }
          record(
            SurfaceBlock(id: "msg:\(lineOffset)", body: .markdown(text: trimmed)),
            changedOrder: &changedOrder, changedSet: &changedSet
          )
        }

      case "agent_message":
        let text = ((payload["message"] as? String) ?? (payload["text"] as? String) ?? "")
          .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        record(
          SurfaceBlock(id: "msg:\(lineOffset)", body: .markdown(text: text)),
          changedOrder: &changedOrder, changedSet: &changedSet
        )

      case "reasoning":
        let thought = Self.extractReasoningText(payload["summary"])
        guard !thought.isEmpty else { return }
        record(
          SurfaceBlock(id: "rsn:\(lineOffset)", body: .thought(text: thought)),
          changedOrder: &changedOrder, changedSet: &changedSet
        )
        if pendingCall == nil {
          status = .running(activity: .reasoning(text: Self.firstLine(of: thought, maxLength: 36)))
        }

      case "function_call":
        let callID = (payload["call_id"] as? String) ?? "line-\(lineOffset)"
        let name = payload["name"] as? String ?? "tool"
        let argsRaw = payload["arguments"] as? String ?? ""
        let args = (argsRaw.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any]
        if name == "apply_patch", let patch = (args?["patch"] as? String) ?? (args?["input"] as? String) {
          let files = Self.patchFiles(patch)
          record(
            SurfaceBlock(id: "call:\(callID)", body: .patch(files: files, diff: patch)),
            changedOrder: &changedOrder, changedSet: &changedSet
          )
          pendingCall = (callID, Self.patchCommand(files), .now)
          status = .running(activity: .editing(files: files))
        } else {
          let (command, workdir) = Self.extractCommand(name: name, args: args, fallbackRaw: argsRaw)
          record(
            SurfaceBlock(
              id: "call:\(callID)",
              body: .command(command: command, cwd: workdir, output: "", exitCode: nil, isRunning: true)
            ),
            changedOrder: &changedOrder, changedSet: &changedSet
          )
          pendingCall = (callID, command, .now)
          status = .running(activity: .running(command: Self.firstLine(of: command, maxLength: 40)))
        }

      case "function_call_output":
        let callID = (payload["call_id"] as? String) ?? ""
        let (output, exitCode) = Self.extractCallOutput(payload["output"])
        let blockID = "call:\(callID)"
        if pendingCall?.id == callID {
          pendingCall = nil
          status = .running(activity: .continuing)
        }
        if let idx = indexByID[blockID], case .command(let cmd, let dir, _, _, _) = allBlocks[idx].body {
          record(
            SurfaceBlock(
              id: blockID,
              body: .command(command: cmd, cwd: dir, output: output, exitCode: exitCode, isRunning: false)
            ),
            changedOrder: &changedOrder, changedSet: &changedSet
          )
        }

      case "custom_tool_call":
        let callID = (payload["call_id"] as? String) ?? "line-\(lineOffset)"
        let name = payload["name"] as? String ?? "tool"
        let input = (payload["input"] as? String) ?? ""
        if name == "apply_patch" || input.contains("*** Begin Patch") {
          let files = Self.patchFiles(input)
          record(
            SurfaceBlock(id: "call:\(callID)", body: .patch(files: files, diff: input)),
            changedOrder: &changedOrder, changedSet: &changedSet
          )
          pendingCall = (callID, Self.patchCommand(files), .now)
          status = .running(activity: .editing(files: files))
        } else {
          record(
            SurfaceBlock(
              id: "call:\(callID)",
              body: .command(
                command: "\(name) \(input)".trimmingCharacters(in: .whitespaces),
                cwd: cwd, output: "", exitCode: nil, isRunning: true
              )
            ),
            changedOrder: &changedOrder, changedSet: &changedSet
          )
          pendingCall = (callID, name, .now)
          status = .running(activity: .running(command: name))
        }

      case "custom_tool_call_output":
        let callID = (payload["call_id"] as? String) ?? ""
        if pendingCall?.id == callID {
          pendingCall = nil
          status = .running(activity: .continuing)
        }
        let blockID = "call:\(callID)"
        if let idx = indexByID[blockID], case .command(let cmd, let dir, _, _, _) = allBlocks[idx].body {
          let (output, exitCode) = Self.extractCallOutput(payload["output"])
          record(
            SurfaceBlock(
              id: blockID,
              body: .command(command: cmd, cwd: dir, output: output, exitCode: exitCode, isRunning: false)
            ),
            changedOrder: &changedOrder, changedSet: &changedSet
          )
        }

      default:
        break
      }

    default:
      break
    }
  }

  private mutating func finishRunningCommands(
    changedOrder: inout [String], changedSet: inout Set<String>
  ) {
    let snapshot = allBlocks
    for block in snapshot {
      if case .command(let cmd, let dir, let output, let exit, true) = block.body {
        record(
          SurfaceBlock(
            id: block.id,
            body: .command(command: cmd, cwd: dir, output: output, exitCode: exit, isRunning: false)
          ),
          changedOrder: &changedOrder, changedSet: &changedSet
        )
      }
    }
  }

  // MARK: - Field Extraction Helpers

  private static func extractContentText(_ raw: Any?) -> String {
    if let text = raw as? String { return text }
    guard let parts = raw as? [[String: Any]] else { return "" }
    return parts.compactMap { part -> String? in
      let kind = part["type"] as? String ?? ""
      if kind == "input_text" || kind == "output_text" || kind == "text" || kind.isEmpty {
        return part["text"] as? String
      }
      return nil
    }.joined(separator: "\n")
  }

  private static func extractReasoningText(_ raw: Any?) -> String {
    if let text = raw as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard let parts = raw as? [[String: Any]] else { return "" }
    return parts.compactMap { $0["text"] as? String }
      .joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func cleanUserPrompt(_ raw: String) -> String {
    if let range = raw.range(of: "## My request for Codex:") {
      return String(raw[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var cleaned = raw
    let tags = ["environment_context", "INSTRUCTIONS", "user_instructions", "permissions instructions", "collaboration_mode"]
    for tag in tags {
      let open = "<\(tag)"
      let close = "</\(tag.split(separator: " ").first ?? Substring(tag))>"
      while let start = cleaned.range(of: open),
            let end = cleaned.range(of: close, range: start.lowerBound..<cleaned.endIndex) {
        cleaned.removeSubrange(start.lowerBound..<end.upperBound)
      }
    }
    return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func summarizeTitle(_ text: String) -> String {
    let singleLine = text.replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
    if singleLine.count <= 48 { return singleLine }
    return String(singleLine.prefix(48)) + "…"
  }

  private static func firstLine(of text: String, maxLength: Int) -> String {
    let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.count <= maxLength { return trimmed }
    return String(trimmed.prefix(maxLength)) + "…"
  }

  private static func extractCommand(
    name: String, args: [String: Any]?, fallbackRaw: String
  ) -> (command: String, cwd: String?) {
    let workdir = (args?["workdir"] as? String) ?? (args?["cwd"] as? String)
    if let cmdArray = args?["command"] as? [String] ?? args?["cmd"] as? [String], !cmdArray.isEmpty {
      if cmdArray.count == 3, (cmdArray[1] == "-lc" || cmdArray[1] == "-c") {
        return (cmdArray[2], workdir)
      }
      return (cmdArray.joined(separator: " "), workdir)
    }
    if let cmdString = (args?["cmd"] as? String) ?? (args?["command"] as? String), !cmdString.isEmpty {
      return (cmdString, workdir)
    }
    let compact = fallbackRaw.trimmingCharacters(in: .whitespacesAndNewlines)
    return (compact.isEmpty ? name : "\(name) \(compact)", workdir)
  }

  private static func extractCallOutput(_ raw: Any?) -> (output: String, exitCode: Int32?) {
    guard let text = raw as? String else {
      if let dict = raw as? [String: Any] {
        let out = (dict["output"] as? String) ?? ""
        let meta = dict["metadata"] as? [String: Any]
        let code = (meta?["exit_code"] as? Int).map(Int32.init)
        return (out, code)
      }
      return ("", nil)
    }
    if let data = text.data(using: .utf8),
       let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
       let innerOutput = json["output"] as? String {
      let meta = json["metadata"] as? [String: Any]
      let code = (meta?["exit_code"] as? Int).map(Int32.init)
      return (innerOutput, code)
    }
    if text.hasPrefix("Exit code: ") {
      let lines = text.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
      if let first = lines.first,
         let code = Int32(first.dropFirst("Exit code: ".count).trimmingCharacters(in: .whitespaces)) {
        let body = lines.dropFirst().joined(separator: "\n")
          .replacingOccurrences(of: "^Wall time: [^\n]+\nOutput:\n", with: "", options: .regularExpression)
        return (body, code)
      }
    }
    return (text, nil)
  }

  /// The names of the files a patch adds, changes or deletes, in its order.
  private static func patchFiles(_ patch: String) -> [String] {
    var files: [String] = []
    for line in patch.split(whereSeparator: \.isNewline) {
      for prefix in ["*** Update File: ", "*** Add File: ", "*** Delete File: "] where line.hasPrefix(prefix) {
        let path = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        files.append((path as NSString).lastPathComponent)
      }
    }
    return files
  }

  /// A patch as the command an approval asks about: the tool and the files it changes.
  private static func patchCommand(_ files: [String]) -> String {
    (["apply_patch"] + files).joined(separator: " ")
  }
}
