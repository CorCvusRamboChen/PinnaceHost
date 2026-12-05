import PinnaceCore

// Agent and terminal threads (`SurfaceThread`, `SurfaceBlock`, `SurfaceAction`) are the Rust core's.

extension SurfaceStatus {
  /// The thread is working, or waiting on the person.
  public var isActive: Bool {
    switch self {
    case .running, .awaitingApproval: true
    case .idle, .completed, .failed: false
    }
  }
}

extension SurfaceThread: @retroactive Identifiable {
  /// The thread across providers: its id is only its provider's.
  public var key: String { "\(provider):\(id)" }

  /// A thread with nothing running yet.
  public init(provider: String, id: String, title: String, cwd: String? = nil, updatedAt: Int64, appPath: String? = nil) {
    self.init(provider: provider, id: id, title: title, cwd: cwd, updatedAt: updatedAt, status: .idle, appPath: appPath)
  }
}

extension SurfaceBlock: @retroactive Identifiable {}
