import Foundation

/// Lifecycle state of an agent or terminal thread (`Host/Protocol/v1.md`, section 5.3).
public enum SurfaceStatus: Codable, Hashable, Sendable {
  case idle
  case running(detail: String?)
  case awaitingApproval(id: String, command: String, reason: String?)
  case completed(detail: String?)
  case failed(message: String)

  public var isActive: Bool {
    switch self {
    case .running, .awaitingApproval: true
    case .idle, .completed, .failed: false
    }
  }

  private enum CodingKeys: Int, CodingKey {
    case idle, running, awaitingApproval, completed, failed
  }
  private enum RunningCodingKeys: Int, CodingKey { case detail }
  private enum AwaitingApprovalCodingKeys: Int, CodingKey { case id, command, reason }
  private enum CompletedCodingKeys: Int, CodingKey { case detail }
  private enum FailedCodingKeys: Int, CodingKey { case message }
}

/// Summary of one structured thread (an AI agent conversation or a block-capable terminal tab).
public struct SurfaceThread: Codable, Hashable, Sendable, Identifiable {
  /// Plugin identifier, such as `"codex"`, `"claude"`, `"warp"`, or `"terminal"`.
  public var provider: String
  /// Provider-scoped thread identifier.
  public var id: String
  public var title: String
  public var cwd: String?
  /// Unix epoch seconds of the most recent update.
  public var updatedAt: Int64
  public var status: SurfaceStatus
  /// Bundle path of the owning desktop app, keyed like `LauncherApp.path` so `appIcon` blobs apply directly.
  public var appPath: String?

  public var key: String { "\(provider):\(id)" }

  public init(
    provider: String,
    id: String,
    title: String,
    cwd: String? = nil,
    updatedAt: Int64,
    status: SurfaceStatus = .idle,
    appPath: String? = nil
  ) {
    self.provider = provider
    self.id = id
    self.title = title
    self.cwd = cwd
    self.updatedAt = updatedAt
    self.status = status
    self.appPath = appPath
  }

  private enum CodingKeys: Int, CodingKey {
    case provider, id, title, cwd, updatedAt, status, appPath
  }
}

/// One structured turn item inside a thread. A later block with the same `id` replaces the earlier one in place.
public struct SurfaceBlock: Codable, Hashable, Sendable, Identifiable {
  public var id: String
  public var body: SurfaceBlockBody

  public init(id: String, body: SurfaceBlockBody) {
    self.id = id
    self.body = body
  }

  private enum CodingKeys: Int, CodingKey {
    case id, body
  }
}

/// Content variants shared across coding agents and block-based terminals.
public enum SurfaceBlockBody: Codable, Hashable, Sendable {
  /// User prompt or submitted shell command line.
  case input(text: String)
  /// Assistant prose / Markdown reply.
  case markdown(text: String)
  /// Collapsible reasoning summary.
  case thought(text: String)
  /// Tool execution or terminal command block.
  case command(command: String, cwd: String?, output: String, exitCode: Int32?, isRunning: Bool)
  /// File modification summary and unified diff text.
  case patch(summary: String, diff: String)

  private enum CodingKeys: Int, CodingKey {
    case input, markdown, thought, command, patch
  }
  private enum InputCodingKeys: Int, CodingKey { case text }
  private enum MarkdownCodingKeys: Int, CodingKey { case text }
  private enum ThoughtCodingKeys: Int, CodingKey { case text }
  private enum CommandCodingKeys: Int, CodingKey { case command, cwd, output, exitCode, isRunning }
  private enum PatchCodingKeys: Int, CodingKey { case summary, diff }
}

/// Discrete client → host action on a structured surface.
public enum SurfaceAction: Codable, Hashable, Sendable {
  case send(text: String)
  case create(cwd: String?, text: String)
  case approve(approvalID: String, allow: Bool)
  case interrupt

  private enum CodingKeys: Int, CodingKey {
    case send, create, approve, interrupt
  }
  private enum SendCodingKeys: Int, CodingKey { case text }
  private enum CreateCodingKeys: Int, CodingKey { case cwd, text }
  private enum ApproveCodingKeys: Int, CodingKey { case approvalID, allow }
}
