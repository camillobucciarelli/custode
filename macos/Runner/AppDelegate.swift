import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  override func applicationDidFinishLaunching(_ notification: Notification) {
    excludeManagedStorageFromBackup()
    installStatusItem()
    super.applicationDidFinishLaunching(notification)
    #if !APP_STORE
      Updater.install(in: NSApp.mainMenu)
    #endif
  }

  /// spec 014 FR-7 (T013): the managed root (Application Support) is marked
  /// do-not-back-up so Time Machine and iCloud never carry the vaults, key
  /// files or their encrypted metadata.
  private func excludeManagedStorageFromBackup() {
    guard let support = FileManager.default.urls(
      for: .applicationSupportDirectory, in: .userDomainMask
    ).first else { return }
    // path_provider appends the bundle id only outside the sandbox (inside a
    // container the path is already app-scoped). Mark whichever shape this
    // process resolves to.
    let sandboxed = support.path.contains("/Containers/")
    var url = support
    if !sandboxed, let bundleId = Bundle.main.bundleIdentifier {
      url = support.appendingPathComponent(bundleId, isDirectory: true)
    }
    try? FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: true
    )
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? url.setResourceValues(values)
  }

  override func application(_ application: NSApplication, open urls: [URL]) {
    let otpAuthUrls = urls.filter { $0.scheme?.lowercased() == "otpauth" }
    let otherUrls = urls.filter { $0.scheme?.lowercased() != "otpauth" }
    otpAuthUrls.forEach { OtpAuthDeepLinkForwarder.shared.receive($0) }
    // The window may be hidden: show it so the user sees the import.
    if !otpAuthUrls.isEmpty { showMainWindow() }
    if !otherUrls.isEmpty {
      super.application(application, open: otherUrls)
    }
  }

  // The status item keeps the app alive after the window is closed.
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationShouldHandleReopen(
    _ sender: NSApplication, hasVisibleWindows flag: Bool
  ) -> Bool {
    if !flag { showMainWindow() }
    return true
  }

  private var statusItem: NSStatusItem?

  private func installStatusItem() {
    if XCTestHost.isActive { return }
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let name = "Custode"
    if let button = item.button {
      let image = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: name)
      image?.isTemplate = true
      button.image = image
      button.setAccessibilityLabel(name)
    }
    // ponytail: two languages picked from the system preference; move to
    // Localizable.strings if a third language or more strings appear.
    let italian = Locale.preferredLanguages.first?.hasPrefix("it") ?? false
    let menu = NSMenu()
    let open = NSMenuItem(
      title: italian ? "Apri Custode" : "Open Custode",
      action: #selector(openFromMenuBar), keyEquivalent: "")
    let lock = NSMenuItem(
      title: italian ? "Blocca vault" : "Lock vault",
      action: #selector(lockFromMenuBar), keyEquivalent: "")
    let quit = NSMenuItem(
      title: italian ? "Esci" : "Quit Custode",
      action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    open.target = self
    lock.target = self
    quit.target = NSApp
    [open, lock, NSMenuItem.separator(), quit].forEach { menu.addItem($0) }
    item.menu = menu
    statusItem = item
  }

  private func showMainWindow() {
    NSApp.activate(ignoringOtherApps: true)
    mainFlutterWindow?.makeKeyAndOrderFront(nil)
  }

  @objc private func openFromMenuBar() { showMainWindow() }

  @objc private func lockFromMenuBar() {
    // Dart ignores the call when no vault shell is mounted.
    guard let controller = mainFlutterWindow?.contentViewController as? FlutterViewController
    else { return }
    FlutterMethodChannel(
      name: "dev.camillobucciarelli.custode/menu_bar",
      binaryMessenger: controller.engine.binaryMessenger
    ).invokeMethod("lockVault", arguments: nil)
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
