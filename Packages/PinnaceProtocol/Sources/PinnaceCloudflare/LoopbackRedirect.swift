import Foundation
import Network

/// The OAuth redirect to http://127.0.0.1:<port>, caught by listening there on a port of the system's choosing until
/// the browser comes back with it. Cloudflare matches a loopback redirect whatever its port, so long as it has no path.
final class LoopbackRedirect: Sendable {
  let url: URL
  private let listener: NWListener
  private let queries: AsyncStream<[String: String]>

  private init(url: URL, listener: NWListener, queries: AsyncStream<[String: String]>) {
    self.url = url
    self.listener = listener
    self.queries = queries
  }

  static func start() async throws -> LoopbackRedirect {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    let (queries, continuation) = AsyncStream.makeStream(of: [String: String].self)
    listener.newConnectionHandler = { connection in
      connection.start(queue: .global())
      connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, _, _ in
        // Only the request line matters, which comes in the first read. A browser may ask for more, like a favicon,
        // which has no query.
        let query = data.flatMap { query(inRequest: String(decoding: $0, as: UTF8.self)) }
        connection.send(content: page(signedIn: query?["code"] != nil), completion: .contentProcessed { _ in
          connection.cancel()
        })
        if let query { continuation.yield(query) }
      }
    }
    let port = try await withCheckedThrowingContinuation { (ready: CheckedContinuation<UInt16, Error>) in
      listener.stateUpdateHandler = { state in
        switch state {
        case .ready:
          listener.stateUpdateHandler = nil
          ready.resume(returning: listener.port?.rawValue ?? 0)
        case .failed(let error):
          listener.stateUpdateHandler = nil
          ready.resume(throwing: error)
        default: break
        }
      }
      listener.start(queue: .global())
    }
    return LoopbackRedirect(url: URL(string: "http://127.0.0.1:\(port)")!, listener: listener, queries: queries)
  }

  /// The query of the redirect that carries `state`, as the authorization request was made with. Throws once the task
  /// is cancelled.
  func query(state: String) async throws -> [String: String] {
    for await query in queries where query["state"] == state { return query }
    throw CancellationError()
  }

  func stop() {
    listener.cancel()
  }

  /// The query items of an HTTP request's target, from `GET /?code=…&state=… HTTP/1.1`.
  static func query(inRequest request: String) -> [String: String]? {
    let line = request.prefix { $0 != "\r" && $0 != "\n" }.split(separator: " ")
    guard line.count >= 2, line[0] == "GET",
          let items = URLComponents(string: String(line[1]))?.queryItems, !items.isEmpty
    else { return nil }
    return Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
  }

  private static func page(signedIn: Bool) -> Data {
    let message = signedIn ? "已登录 Cloudflare，可以关闭这个页面，回到 Pinnace。" : "没有完成登录，回到 Pinnace 再试一次。"
    let body = "<!doctype html><meta charset=utf-8><title>Pinnace</title>"
      + "<body style=\"font:16px -apple-system;text-align:center;padding-top:20vh\">\(message)</body>"
    return Data(("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\n"
      + "Connection: close\r\n\r\n" + body).utf8)
  }
}
