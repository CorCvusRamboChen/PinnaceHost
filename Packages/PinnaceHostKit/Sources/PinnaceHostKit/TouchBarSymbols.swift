import AppKit

/// Finds the SF Symbol that draws like a Touch Bar item's image.
///
/// Accessibility exposes no pixels, only the image's description, which AppKit localizes like this process (the
/// user's language, as the app was). Both the Touch Bar template images and SF Symbols carry such a description, so
/// the description leads back to the image's name. Building the index loads every symbol once, about two seconds.
public enum TouchBarSymbols {
  public static func symbol(describedAs description: String) -> String? {
    index[description]
  }

  /// Builds the index ahead of the first Touch Bar read.
  public static func prepare() {
    _ = index
  }

  private static let index: [String: String] = {
    let availability = NSDictionary(
      contentsOfFile: "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/name_availability.plist"
    )
    let names = (availability?["symbols"] as? [String: Any])?.keys.sorted { ($0.count, $0) < ($1.count, $1) } ?? []
    // Of the symbols sharing a description, the shortest name is the plain one: `chevron.left` before its variants.
    let symbols = names.reduce(into: [String: String]()) { index, name in
      guard let description = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.accessibilityDescription
      else { return }
      if index[description] == nil { index[description] = name }
    }
    let templates = templateSymbols.reduce(into: [String: String]()) { index, entry in
      guard let description = NSImage(named: entry.key)?.accessibilityDescription else { return }
      index[description] = entry.value
    }
    return symbols.merging(templates) { $1 }
  }()

  /// The Touch Bar's own template images, which predate SF Symbols, and the symbols that draw them.
  private static let templateSymbols: [NSImage.Name: String] = [
    NSImage.touchBarAddDetailTemplateName: "plus.circle",
    NSImage.touchBarAddTemplateName: "plus",
    NSImage.touchBarAlarmTemplateName: "alarm",
    NSImage.touchBarAudioInputMuteTemplateName: "mic.slash",
    NSImage.touchBarAudioInputTemplateName: "mic",
    NSImage.touchBarAudioOutputMuteTemplateName: "speaker.slash.fill",
    NSImage.touchBarAudioOutputVolumeHighTemplateName: "speaker.wave.3.fill",
    NSImage.touchBarAudioOutputVolumeLowTemplateName: "speaker.wave.1.fill",
    NSImage.touchBarAudioOutputVolumeMediumTemplateName: "speaker.wave.2.fill",
    NSImage.touchBarAudioOutputVolumeOffTemplateName: "speaker.fill",
    NSImage.touchBarBookmarksTemplateName: "book",
    NSImage.touchBarColorPickerFillName: "paintpalette",
    NSImage.touchBarComposeTemplateName: "square.and.pencil",
    NSImage.touchBarDeleteTemplateName: "trash",
    NSImage.touchBarDownloadTemplateName: "arrow.down.circle",
    NSImage.touchBarEnterFullScreenTemplateName: "arrow.up.left.and.arrow.down.right",
    NSImage.touchBarExitFullScreenTemplateName: "arrow.down.right.and.arrow.up.left",
    NSImage.touchBarFastForwardTemplateName: "forward.fill",
    NSImage.touchBarFolderTemplateName: "folder",
    NSImage.touchBarGetInfoTemplateName: "info.circle",
    NSImage.touchBarGoBackTemplateName: "chevron.left",
    NSImage.touchBarGoDownTemplateName: "chevron.down",
    NSImage.touchBarGoForwardTemplateName: "chevron.right",
    NSImage.touchBarGoUpTemplateName: "chevron.up",
    NSImage.touchBarHistoryTemplateName: "clock",
    NSImage.touchBarIconViewTemplateName: "square.grid.2x2",
    NSImage.touchBarListViewTemplateName: "list.bullet",
    NSImage.touchBarMailTemplateName: "envelope",
    NSImage.touchBarNewFolderTemplateName: "folder.badge.plus",
    NSImage.touchBarNewMessageTemplateName: "square.and.pencil",
    NSImage.touchBarOpenInBrowserTemplateName: "safari",
    NSImage.touchBarPauseTemplateName: "pause.fill",
    NSImage.touchBarPlayPauseTemplateName: "playpause.fill",
    NSImage.touchBarPlayTemplateName: "play.fill",
    NSImage.touchBarQuickLookTemplateName: "eye",
    NSImage.touchBarRecordStartTemplateName: "record.circle",
    NSImage.touchBarRecordStopTemplateName: "stop.fill",
    NSImage.touchBarRefreshTemplateName: "arrow.clockwise",
    NSImage.touchBarRewindTemplateName: "backward.fill",
    NSImage.touchBarRotateLeftTemplateName: "rotate.left",
    NSImage.touchBarRotateRightTemplateName: "rotate.right",
    NSImage.touchBarSearchTemplateName: "magnifyingglass",
    NSImage.touchBarShareTemplateName: "square.and.arrow.up",
    NSImage.touchBarSidebarTemplateName: "sidebar.left",
    NSImage.touchBarSkipAhead15SecondsTemplateName: "goforward.15",
    NSImage.touchBarSkipAhead30SecondsTemplateName: "goforward.30",
    NSImage.touchBarSkipAheadTemplateName: "goforward",
    NSImage.touchBarSkipBack15SecondsTemplateName: "gobackward.15",
    NSImage.touchBarSkipBack30SecondsTemplateName: "gobackward.30",
    NSImage.touchBarSkipBackTemplateName: "gobackward",
    NSImage.touchBarSkipToEndTemplateName: "forward.end.fill",
    NSImage.touchBarSkipToStartTemplateName: "backward.end.fill",
    NSImage.touchBarSlideshowTemplateName: "play.rectangle",
    NSImage.touchBarTagIconTemplateName: "tag",
    NSImage.touchBarTextBoldTemplateName: "bold",
    NSImage.touchBarTextBoxTemplateName: "character.textbox",
    NSImage.touchBarTextCenterAlignTemplateName: "text.aligncenter",
    NSImage.touchBarTextItalicTemplateName: "italic",
    NSImage.touchBarTextJustifiedAlignTemplateName: "text.justify",
    NSImage.touchBarTextLeftAlignTemplateName: "text.alignleft",
    NSImage.touchBarTextListTemplateName: "list.bullet",
    NSImage.touchBarTextRightAlignTemplateName: "text.alignright",
    NSImage.touchBarTextStrikethroughTemplateName: "strikethrough",
    NSImage.touchBarTextUnderlineTemplateName: "underline",
    NSImage.touchBarUserAddTemplateName: "person.badge.plus",
    NSImage.touchBarUserGroupTemplateName: "person.2",
    NSImage.touchBarUserTemplateName: "person",
    NSImage.touchBarVolumeDownTemplateName: "speaker.wave.1.fill",
    NSImage.touchBarVolumeUpTemplateName: "speaker.wave.3.fill",
  ]
}
