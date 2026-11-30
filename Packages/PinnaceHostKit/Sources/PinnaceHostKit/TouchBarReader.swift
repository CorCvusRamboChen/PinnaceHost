import AppKit
import ApplicationServices
import PinnaceProtocol
import UniformTypeIdentifiers

/// Reads what an app shows on the Touch Bar, on Macs with or without Touch Bar hardware.
///
/// Apps only build their `NSTouchBar` while TouchBarServer reports a Touch Bar session.
/// `DFRTouchBarSimulatorCreate` (private, DFRFoundation) starts a virtual session without
/// entitlements; the items are then exposed through the public `AXFunctionRowTopLevelElements`
/// attribute. Reading requires the Accessibility permission. Pixels are not available: the simulator's display stream
/// delivers no frames on current macOS, so images are matched to SF Symbols by `TouchBarSymbols`.
public final class TouchBarReader: @unchecked Sendable {
  /// Held only so the simulator lives as long as the reader; the reads use none of its state, so they run off the main actor.
  private let simulator: AnyObject
  private let invalidateSimulator: @convention(c) (AnyObject) -> Void

  /// Returns nil when DFRFoundation or its simulator symbols are missing on this OS.
  public init?() {
    guard
      let handle = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_NOW),
      let createSymbol = dlsym(handle, "DFRTouchBarSimulatorCreate"),
      let invalidateSymbol = dlsym(handle, "DFRTouchBarSimulatorInvalidate")
    else { return nil }
    let create = unsafeBitCast(
      createSymbol, to: (@convention(c) (Int, AnyObject?, Int) -> Unmanaged<AnyObject>?).self
    )
    // The generation of the Touch Bar to simulate, passed twice; 3 is the second generation. Ownership of the result
    // is undocumented, so take it unretained: at worst one object leaks, never an over-release.
    guard let simulator = create(3, nil, 3)?.takeUnretainedValue() else { return nil }
    self.simulator = simulator
    invalidateSimulator = unsafeBitCast(invalidateSymbol, to: (@convention(c) (AnyObject) -> Void).self)
  }

  deinit {
    invalidateSimulator(simulator)
  }

  public static var isTrusted: Bool {
    AXIsProcessTrusted()
  }

  /// Shows the system prompt that sends the user to Accessibility settings.
  public static func requestTrust() {
    // The string value of kAXTrustedCheckOptionPrompt; the imported global is not concurrency-safe.
    AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
  }

  @concurrent
  public func snapshot(of processIdentifier: pid_t, bundleIdentifier: String?) async throws(TouchBarReadError) -> TouchBarSnapshot {
    let root = AXUIElementCreateApplication(processIdentifier)
    var raw: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(root, "AXFunctionRowTopLevelElements" as CFString, &raw)
    switch error {
    case .success:
      let elements = (raw as? [AXUIElement] ?? []).shownBars.map(\.touchBarElement)
      return TouchBarSnapshot(bundleIdentifier: bundleIdentifier, elements: elements)
    case .noValue, .attributeUnsupported:
      return TouchBarSnapshot(bundleIdentifier: bundleIdentifier, elements: [])
    case .apiDisabled:
      throw .notTrusted
    default:
      throw .accessibility(error)
    }
  }

  /// Presses the item at `path`: an index into the top-level items, then into each one's children.
  @concurrent
  public func press(_ path: [Int], in processIdentifier: pid_t) async throws(TouchBarReadError) {
    var raw: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(
      AXUIElementCreateApplication(processIdentifier), "AXFunctionRowTopLevelElements" as CFString, &raw
    )
    guard error == .success else { throw error == .apiDisabled ? .notTrusted : .accessibility(error) }
    var items = (raw as? [AXUIElement] ?? []).shownBars
    var element: AXUIElement?
    for index in path {
      guard items.indices.contains(index) else { throw .itemNotFound }
      element = items[index]
      items = items[index].touchBarChildren
    }
    guard let element else { throw .itemNotFound }
    let pressed = AXUIElementPerformAction(element, kAXPressAction as CFString)
    guard pressed == .success else { throw .accessibility(pressed) }
  }

  /// A JPEG of the page `app`'s focused window shows, as the preview of the selected item of its tab scrubber, such as
  /// Safari's.
  ///
  /// The app draws its previews into the Touch Bar's layers itself, and neither Accessibility nor any stream without a
  /// private entitlement hands out those pixels, so the selected tab's page is captured from its window instead. Nil
  /// when the bar has no selected scrubber item, the window shows no web page, or Screen Recording is not allowed.
  @concurrent
  public func selectedTabPreview(
    of processIdentifier: pid_t, in snapshot: TouchBarSnapshot
  ) async -> (title: String, jpeg: Data)? {
    guard CGPreflightScreenCaptureAccess(),
          let title = snapshot.elements.selectedScrubberItemTitle,
          let window = AXUIElementCreateApplication(processIdentifier).attribute(kAXFocusedWindowAttribute),
          CFGetTypeID(window) == AXUIElementGetTypeID()
    else { return nil }
    let element = window as! AXUIElement
    var windowID = CGWindowID(0)
    guard axWindowID(element, &windowID) == .success,
          let page = element.pageViewport(depth: 8),
          let source = (CGSHWCaptureWindowList(CGSMainConnectionID(), &windowID, 1, captureOptions)?.takeRetainedValue()
            as? [CGImage])?.first
    else { return nil }
    let windowFrame = element.frame
    let scale = Double(source.width) / windowFrame.width
    // The top of the page at the Touch Bar's 16:10 tiles, whether the window is wide or as tall as the phone.
    let pageFrame = page.frame.offsetBy(dx: -windowFrame.minX, dy: -windowFrame.minY)
    let crop = CGRect(
      x: pageFrame.minX, y: pageFrame.minY,
      width: min(pageFrame.width, pageFrame.height * 1.6), height: min(pageFrame.height, pageFrame.width / 1.6)
    )
    let width = 288
    let height = 180
    guard let cropped = source.cropping(to: CGRect(
            x: crop.minX * scale, y: crop.minY * scale, width: crop.width * scale, height: crop.height * scale
          )),
          let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          )
    else { return nil }
    context.interpolationQuality = .high
    context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = context.makeImage(), let jpeg = encoded(image, as: .jpeg, quality: 0.6) else { return nil }
    return (title, jpeg)
  }
}

public enum TouchBarReadError: Error {
  case notTrusted
  case accessibility(AXError)
  /// The Touch Bar changed since it was read, and has no item at the path pressed.
  case itemNotFound
}

extension [AXUIElement] {
  /// The bars shown to the client, and the ones `press` paths start from: without empty ones, nor the popover some apps,
  /// such as Notes and WeChat in their search fields, open for an input method's candidates, which holds nothing but
  /// its Dismiss Popover button once they are left out.
  fileprivate var shownBars: [AXUIElement] {
    filter { !$0.touchBarChildren.allSatisfy(\.isDismissPopoverButton) }
  }
}

extension [TouchBarElement] {
  /// The title of the item a scrubber, such as Safari's tab scrubber, has selected.
  fileprivate var selectedScrubberItemTitle: String? {
    lazy.compactMap { element in
      element.role == "AXScrubberItem" && element.isSelected ? element.title : element.children.selectedScrubberItemTitle
    }.first
  }
}

extension AXUIElement {
  fileprivate var touchBarElement: TouchBarElement {
    let label = attribute(kAXDescriptionAttribute) as? String
    let isPressable = actions.contains(kAXPressAction)
    let children = attribute(kAXChildrenAttribute) as? [AXUIElement] ?? []
    let title = attribute(kAXTitleAttribute) as? String
    return TouchBarElement(
      role: attribute(kAXRoleAttribute) as? String ?? "",
      // A scrubber's text item keeps its text on the view it draws, not on itself.
      title: title?.isEmpty == false || !isPressable
        ? title : children.lazy.compactMap { $0.attribute(kAXValueAttribute) as? String }.first { !$0.isEmpty },
      label: label,
      value: attribute(kAXValueAttribute).map { $0 as? String ?? "\($0)" },
      symbol: label.flatMap(TouchBarSymbols.symbol(describedAs:)),
      isPressable: isPressable,
      isEnabled: attribute(kAXEnabledAttribute) as? Bool ?? true,
      isSelected: attribute(kAXSelectedAttribute) as? Bool ?? false,
      frame: frame,
      // What a pressable item draws inside, such as a tab under its scrubber item, can't be pressed on its own.
      children: isPressable ? [] : touchBarChildren.map(\.touchBarElement)
    )
  }

  /// The children shown to the client, and the ones `press` paths index into: without AppKit's own text input items,
  /// which every focused text field adds to the app's bar.
  ///
  /// Accessibility carries no item identifiers, so the candidate bar is found by its Candidate Bar triangle. The bar
  /// lists the triangle and the candidates flat among the app's items, but each reports the candidate bar's own group as
  /// its parent, and that group lists them all, spelling corrections included, which are plain buttons.
  fileprivate var touchBarChildren: [AXUIElement] {
    let children = attribute(kAXChildrenAttribute) as? [AXUIElement] ?? []
    let candidateBar = children.filter(\.isCandidateBarTriangle).flatMap { triangle in
      triangle.attribute(kAXParentAttribute).flatMap { ($0 as! AXUIElement).attribute(kAXChildrenAttribute) } as? [AXUIElement]
        ?? []
    }
    return children.filter { !candidateBar.contains($0) && !$0.isTextInputItem }
  }

  /// An input method's candidate, which AppKit alone leaves without a role (`NSInputMethodUICandidateAccessibilityElement`)
  /// and also shows without a candidate bar, in a popover; or the emoji picker, known by its help in AppKit's strings.
  private var isTextInputItem: Bool {
    switch attribute(kAXRoleAttribute) as? String {
    case nil: true
    case kAXPopUpButtonRole: (attribute(kAXHelpAttribute) as? String).map(emojiPickerHelps.contains) ?? false
    default: false
    }
  }

  private var isCandidateBarTriangle: Bool {
    attribute(kAXRoleAttribute) as? String == kAXDisclosureTriangleRole
      && (attribute(kAXTitleAttribute) as? String).map(candidateBarTitles.contains) ?? false
  }

  /// The button that closes a Touch Bar popover, which AppKit adds to every one.
  fileprivate var isDismissPopoverButton: Bool {
    attribute(kAXRoleAttribute) as? String == kAXButtonRole
      && (attribute(kAXDescriptionAttribute) as? String).map(dismissPopoverLabels.contains) ?? false
  }

  private var actions: [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(self, &names) == .success else { return [] }
    return names as? [String] ?? []
  }

  /// The scroll area that shows a web page, found without descending into the page itself.
  fileprivate func pageViewport(depth: Int) -> AXUIElement? {
    let children = attribute(kAXChildrenAttribute) as? [AXUIElement] ?? []
    if children.contains(where: { $0.attribute(kAXRoleAttribute) as? String == "AXWebArea" }) { return self }
    guard depth > 0 else { return nil }
    return children.lazy.compactMap { $0.pageViewport(depth: depth - 1) }.first
  }

  fileprivate var frame: CGRect {
    var origin = CGPoint.zero
    var size = CGSize.zero
    if let raw = axValue(kAXPositionAttribute) { AXValueGetValue(raw, .cgPoint, &origin) }
    if let raw = axValue(kAXSizeAttribute) { AXValueGetValue(raw, .cgSize, &size) }
    return CGRect(origin: origin, size: size)
  }

  fileprivate func attribute(_ name: String) -> CFTypeRef? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(self, name as CFString, &raw) == .success else { return nil }
    return raw
  }

  private func axValue(_ name: String) -> AXValue? {
    guard let raw = attribute(name), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    return (raw as! AXValue)
  }
}

private let emojiPickerHelps = appKitStrings("Tap to choose special characters and emojis", in: "TextTouchBar")
private let candidateBarTitles = appKitStrings("Candidate Bar", in: "TouchBar")
private let dismissPopoverLabels = appKitStrings("Dismiss Popover", in: "TouchBar")

/// AppKit's text for `key` in every language it has, since the app shows AppKit's items in its own language.
private func appKitStrings(_ key: String, in table: String) -> Set<String> {
  guard let url = Bundle(identifier: "com.apple.AppKit")?.url(forResource: table, withExtension: "loctable"),
        let tables = NSDictionary(contentsOf: url) as? [String: [String: Any]]
  else { return [] }
  return Set(tables.values.compactMap { $0[key] as? String })
}
