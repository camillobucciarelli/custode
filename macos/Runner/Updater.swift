import Cocoa
import Sparkle

/// Updates of the Mac app downloaded from the site, with Sparkle. Feed, public
/// key and sandbox installer are in Info.plist. The Mac App Store updates the
/// Store target, which has neither this file nor Sparkle.
enum Updater {
  /// Held for the whole run. Sparkle asks before it starts automatic checks.
  private static let controller = SPUStandardUpdaterController(
    startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

  /// Starts Sparkle and adds "Check for Updates…" to the app menu, after "About".
  static func install(in mainMenu: NSMenu?) {
    // A Debug build would offer every release in place of itself.
    #if !DEBUG
      if XCTestHost.isActive { return }
      guard let appMenu = mainMenu?.items.first?.submenu else { return }
      let italian = Locale.preferredLanguages.first?.hasPrefix("it") ?? false
      let item = NSMenuItem(
        title: italian ? "Cerca aggiornamenti…" : "Check for Updates…",
        action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
        keyEquivalent: "")
      item.target = controller
      appMenu.insertItem(item, at: min(1, appMenu.items.count))
    #endif
  }
}
