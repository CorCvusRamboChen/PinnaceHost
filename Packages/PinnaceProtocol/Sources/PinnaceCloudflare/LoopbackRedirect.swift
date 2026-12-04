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
        let raw = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
        if raw.hasPrefix("GET /favicon.ico") {
          let empty = Data("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n".utf8)
          connection.send(content: empty, completion: .contentProcessed { _ in connection.cancel() })
          return
        }
        let query = Self.query(inRequest: raw)
        connection.send(content: Self.page(query: query), completion: .contentProcessed { _ in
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

  private static func escapeHTML(_ text: String) -> String {
    text
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
  }

  private static func page(query: [String: String]?) -> Data {
    let signedIn = query?["code"] != nil
    let title = signedIn ? "已登录 Cloudflare" : "未完成 Cloudflare 登录"
    let detail = signedIn
      ? "授权已完成，Pinnace 正在自动完成远程连接配置。现在可以关闭此标签页并回到应用。"
      : "授权已取消或未完成，请关闭此页面并回到 Pinnace 重新尝试。"
    let reason = signedIn ? nil : (query?["error_description"] ?? query?["error"]).map(escapeHTML)
    let reasonHTML = reason.map { "<p class=\"reason\">\($0)</p>" } ?? ""
    let statusClass = signedIn ? "ok" : "warn"
    let statusGlyph = signedIn
      ? "<svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.4\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M5.5 12.5l4.2 4.2L18.5 7.8\"/></svg>"
      : "<svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.3\" stroke-linecap=\"round\"><path d=\"M12 7.5v5.5\"/><circle cx=\"12\" cy=\"16.8\" r=\"0.6\" fill=\"currentColor\"/></svg>"

    let body = """
      <!doctype html>
      <html lang="zh-Hans">
      <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width,initial-scale=1">
      <title>\(title) · Pinnace</title>
      <style>
      :root{
        --bg:#06101d;
        --sky:radial-gradient(120% 85% at 50% -10%,#1b4f79 0%,#0c2740 44%,#06101d 82%);
        --card:rgba(13,25,44,.84);
        --fg:#edf5ff;
        --muted:rgba(226,238,255,.68);
        --faint:rgba(203,221,245,.46);
        --line:rgba(148,184,228,.16);
        --shadow:0 28px 60px -18px rgba(0,0,0,.65),0 10px 24px -10px rgba(0,0,0,.42);
        --pill:rgba(148,184,228,.09);
        --ok:#22c55e;
        --ok-bg:rgba(34,197,94,.14);
        --warn:#f59e0b;
        --warn-bg:rgba(245,158,11,.14);
        color-scheme:dark light;
      }
      @media (prefers-color-scheme:light){
        :root{
          --bg:#f4f7fb;
          --sky:radial-gradient(120% 85% at 50% -10%,#cbe6fb 0%,#e6f1fa 44%,#f4f7fb 82%);
          --card:rgba(255,255,255,.92);
          --fg:#0b1b2e;
          --muted:#47596e;
          --faint:#708296;
          --line:rgba(11,27,46,.1);
          --shadow:0 24px 52px -18px rgba(13,42,69,.16),0 8px 20px -10px rgba(13,42,69,.08);
          --pill:rgba(11,27,46,.04);
          --ok:#16a34a;
          --ok-bg:rgba(22,163,74,.11);
          --warn:#d97706;
          --warn-bg:rgba(217,119,6,.11);
        }
      }
      *{box-sizing:border-box;margin:0;padding:0}
      body{
        min-height:100svh;
        display:grid;
        place-items:center;
        padding:24px;
        font-family:-apple-system,BlinkMacSystemFont,"SF Pro Display","SF Pro Text","PingFang SC","Helvetica Neue",sans-serif;
        -webkit-font-smoothing:antialiased;
        background:var(--sky),var(--bg);
        color:var(--fg);
      }
      .card{
        width:min(420px,100%);
        padding:36px 32px 30px;
        border-radius:24px;
        background:var(--card);
        border:1px solid var(--line);
        box-shadow:var(--shadow);
        backdrop-filter:saturate(180%) blur(20px);
        -webkit-backdrop-filter:saturate(180%) blur(20px);
        text-align:center;
        animation:rise .42s cubic-bezier(.22,1,.36,1) both;
      }
      @keyframes rise{from{opacity:0;transform:translateY(12px) scale(.985)}to{opacity:1;transform:none}}
      .bridge{
        display:inline-flex;
        align-items:center;
        gap:12px;
        margin-bottom:22px;
      }
      .app-mark,.cf-mark{
        width:48px;height:48px;border-radius:13px;
        display:grid;place-items:center;
        border:1px solid var(--line);
      }
      .app-mark{
        background:linear-gradient(160deg,#0f2d4a 0%,#08182b 100%);
        box-shadow:0 8px 18px -6px rgba(2,132,199,.35);
      }
      .app-mark svg{width:27px;height:27px}
      .cf-mark{background:rgba(255,122,47,.12);color:#ff7a2f}
      .cf-mark svg{width:25px;height:25px}
      .status-dot{
        width:28px;height:28px;border-radius:99px;
        display:grid;place-items:center;
      }
      .status-dot svg{width:16px;height:16px}
      .status-dot.ok{color:var(--ok);background:var(--ok-bg)}
      .status-dot.warn{color:var(--warn);background:var(--warn-bg)}
      h1{font-size:20px;font-weight:680;letter-spacing:-.02em;margin-bottom:8px}
      p.lead{font-size:14px;line-height:1.6;color:var(--muted)}
      p.reason{
        margin-top:14px;padding:8px 12px;border-radius:10px;
        background:var(--pill);border:1px solid var(--line);
        font:12px/1.5 ui-monospace,"SF Mono",Menlo,monospace;color:var(--muted);
        word-break:break-word;
      }
      .foot{
        margin-top:22px;padding-top:16px;border-top:1px solid var(--line);
        display:flex;align-items:center;justify-content:center;gap:6px;
        font-size:12px;color:var(--faint);
      }
      .foot svg{width:13px;height:13px;opacity:.8}
      @media (prefers-reduced-motion:reduce){.card{animation:none}}
      </style>
      </head>
      <body>
      <main class="card">
        <div class="bridge" aria-hidden="true">
          <div class="app-mark">
            <svg viewBox="262 238 490 520">
              <path fill="#38bdf8" d="M 392.98 260.43 A 25 25 0 0 1 436.9 250.51 A 726.16 726.16 0 0 1 594.81 711.16 A 26 26 0 0 1 567.76 736.83 A 3446.5 3446.5 0 0 0 298.9 736.42 A 26 26 0 0 1 273.1 702.71 A 6187.17 6187.17 0 0 0 392.98 260.43 Z"/>
              <path fill="#bae6fd" fill-opacity=".88" d="M 491.12 433.15 A 23 23 0 0 1 526.73 415.96 A 514.68 514.68 0 0 1 740.22 713.83 A 26 26 0 0 1 714.03 746.44 A 3005.12 3005.12 0 0 0 469.9 746.52 A 24 24 0 0 1 445.56 717.04 A 1989 1989 0 0 0 491.12 433.15 Z"/>
            </svg>
          </div>
          <div class="status-dot \(statusClass)">\(statusGlyph)</div>
          <div class="cf-mark">
            <svg viewBox="0 0 24 24" fill="currentColor">
              <path d="M16.5 17.5h-9a3.5 3.5 0 0 1-.4-6.98A5.2 5.2 0 0 1 17 9.8a3.86 3.86 0 0 1-.5 7.7Z"/>
            </svg>
          </div>
        </div>
        <h1>\(title)</h1>
        <p class="lead">\(detail)</p>
        \(reasonHTML)
        <div class="foot">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="5" y="11" width="14" height="10" rx="2.5"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/></svg>
          <span>端到端加密 · 本机直连回调</span>
        </div>
      </main>
      </body>
      </html>
      """
    return Data(("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n"
      + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body).utf8)
  }
}
