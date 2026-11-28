import AppKit
import CoreGraphics
import PinnaceProtocol

/// Drives the Mac's mouse for a remote pointer: moves, drags, presses with double-click counting, and scrolls.
public struct PointerInjector {
  private static let buttons: [(bit: UInt8, button: CGMouseButton, down: CGEventType, up: CGEventType, dragged: CGEventType)] = [
    (1 << 0, .left, .leftMouseDown, .leftMouseUp, .leftMouseDragged),
    (1 << 1, .right, .rightMouseDown, .rightMouseUp, .rightMouseDragged),
    (1 << 2, .center, .otherMouseDown, .otherMouseUp, .otherMouseDragged),
  ]

  private var held: UInt8 = 0
  private var clickCount: Int64 = 1
  private var lastDown: (location: CGPoint, time: ContinuousClock.Instant, button: CGMouseButton)?
  private var scrollResidual = CGVector.zero
  private var isHidden = false

  public init() {}

  /// Moves the pointer to `location`, in global display points, and presses or releases buttons until exactly
  /// `pressed` (bit 0 left, bit 1 right, bit 2 middle) are held.
  public mutating func move(to location: CGPoint, pressed: UInt8) {
    let changed = Self.buttons.filter { (held ^ pressed) & $0.bit != 0 }
    guard !changed.isEmpty else {
      let dragging = Self.buttons.first { held & $0.bit != 0 }
      return post(dragging?.dragged ?? .mouseMoved, at: location, button: dragging?.button ?? .left)
    }
    for entry in changed {
      if pressed & entry.bit != 0 {
        // Apps see a double click only when the second press says so.
        let now = ContinuousClock.now
        let repeated = lastDown.map {
          $0.button == entry.button
            && $0.time.duration(to: now) < .seconds(NSEvent.doubleClickInterval)
            && hypot($0.location.x - location.x, $0.location.y - location.y) < 8
        } ?? false
        clickCount = repeated ? clickCount + 1 : 1
        lastDown = (location, now, entry.button)
      }
      post(pressed & entry.bit != 0 ? entry.down : entry.up, at: location, button: entry.button)
    }
    held = pressed
  }

  /// Scrolls the content under `location` by `delta` points, positive right and down, as one event of a trackpad
  /// gesture in `phase`.
  public mutating func scroll(at location: CGPoint, by delta: CGVector, phase: ScrollGesturePhase) {
    // The scroll goes to the window under the pointer, so the pointer goes there first.
    if held == 0, phase == .began { post(.mouseMoved, at: location, button: .left) }
    // Events carry whole points; the rest waits for the next one so slow scrolls still move.
    let total = CGVector(dx: scrollResidual.dx + delta.dx, dy: scrollResidual.dy + delta.dy)
    let whole = CGVector(dx: total.dx.rounded(.towardZero), dy: total.dy.rounded(.towardZero))
    scrollResidual = CGVector(dx: total.dx - whole.dx, dy: total.dy - whole.dy)
    let (scrollPhase, momentumPhase): (UInt32, UInt32) = switch phase {
    case .began: (CGScrollPhase.began.rawValue, 0)
    case .changed: (CGScrollPhase.changed.rawValue, 0)
    case .ended: (CGScrollPhase.ended.rawValue, 0)
    case .momentumBegan: (0, CGMomentumScrollPhase.begin.rawValue)
    case .momentum: (0, CGMomentumScrollPhase.continuous.rawValue)
    case .momentumEnded: (0, CGMomentumScrollPhase.end.rawValue)
    }
    // Wheel deltas are positive when the content moves down or right, as on a trackpad with natural scrolling.
    let event = CGEvent(
      scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(whole.dy), wheel2: Int32(whole.dx),
      wheel3: 0
    )
    event?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    event?.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(scrollPhase))
    event?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentumPhase))
    // A new event is placed where the pointer was when it was made, before the move above has gone through, and the
    // whole gesture stays with the view its first event lands on: the last click's, not the finger's.
    event?.location = location
    event?.post(tap: .cghidEventTap)
  }

  /// Keeps the pointer hidden on every display, though this app is in the background. WindowServer shows it again
  /// whenever another app comes forward or a display is added, so this is called again for as long as it should stay
  /// hidden; it acts only while the pointer shows.
  public mutating func keepHidden() {
    guard cursorIsVisible() != 0 else { return }
    let connection = defaultConnection()
    // Without this, WindowServer hides the pointer only while this app is frontmost.
    _ = setConnectionProperty(connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    // Hiding counts, and the count may or may not have been reset when the pointer came back, so it goes to zero and
    // back to one.
    if isHidden { CGDisplayShowCursor(CGMainDisplayID()) }
    CGDisplayHideCursor(CGMainDisplayID())
    isHidden = true
  }

  public mutating func show() {
    guard isHidden else { return }
    CGDisplayShowCursor(CGMainDisplayID())
    isHidden = false
  }

  private func post(_ type: CGEventType, at location: CGPoint, button: CGMouseButton) {
    let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: location, mouseButton: button)
    event?.setIntegerValueField(.mouseEventClickState, value: clickCount)
    event?.post(tap: .cghidEventTap)
  }
}

// Private WindowServer calls.
@_silgen_name("_CGSDefaultConnection") private func defaultConnection() -> Int32
@_silgen_name("CGSSetConnectionProperty")
private func setConnectionProperty(_ connection: Int32, _ target: Int32, _ key: CFString, _ value: CFTypeRef) -> Int32
/// The SDK marks `CGCursorIsVisible` unavailable, but it still reports WindowServer's pointer state.
@_silgen_name("CGCursorIsVisible") private func cursorIsVisible() -> Int32
