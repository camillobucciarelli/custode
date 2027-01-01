import Cocoa
import FlutterMacOS
import OSLog

private let autofillLog = Logger(
  subsystem: "dev.camillobucciarelli.kdbxKeyVault",
  category: "autofill-host"
)

/// True only when this process is the host of an XCTest bundle. RunnerTests is
/// hosted by the real app (TEST_HOST); letting Flutter start there runs Dart
/// startup, which calls native `clearCredentials` and can wipe the real
/// App Group autofill cache and keychain key. Requires the XCTest class AND an
/// XCTest-set environment variable, so neither alone (a stray env var in a
/// normal launch, or a linked XCTest) can blank the app. No user-settable flag.
enum XCTestHost {
  static let isActive: Bool = {
    guard NSClassFromString("XCTestCase") != nil else { return false }
    let env = ProcessInfo.processInfo.environment
    return env["XCTestConfigurationFilePath"] != nil
      || env["XCTestBundlePath"] != nil
      || env["XCTestSessionIdentifier"] != nil
  }()
}

final class OtpAuthDeepLinkForwarder {
  static let shared = OtpAuthDeepLinkForwarder()

  private let channelName = "dev.camillobucciarelli.kdbxKeyVault/otpauth_deep_link"
  private var channel: FlutterMethodChannel?
  private var pendingUrls: [String] = []

  func configure(binaryMessenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "takePendingUrls" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result(self?.drainPendingUrls() ?? [])
    }
    self.channel = channel
  }

  func receive(_ url: URL) {
    guard url.scheme?.lowercased() == "otpauth" else { return }
    pendingUrls.append(url.absoluteString)
    // No URL in the call: Dart takes the queue, so it sees each link once.
    channel?.invokeMethod("receiveOtpAuthUrl", arguments: nil)
  }

  private func drainPendingUrls() -> [String] {
    let urls = pendingUrls
    pendingUrls.removeAll()
    return urls
  }
}

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  private var windowChannel: FlutterMethodChannel?

  // Close hides the window; the status item or Dock icon brings it back and
  // the Flutter engine (and unlocked state) survives. Cmd+Q still terminates.
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    orderOut(nil)
    return false
  }

  override func awakeFromNib() {
    if XCTestHost.isActive {
      autofillLog.info("XCTest host: Flutter not started")
      super.awakeFromNib()
      return
    }
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.minSize = NSSize(width: 420, height: 640)
    self.delegate = self

    RegisterGeneratedPlugins(registry: flutterViewController)
    OtpAuthDeepLinkForwarder.shared.configure(
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    AppleAutofillV2Channel.shared.configure(
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    // See lib/core/utils/desktop_window.dart.
    let windowChannel = FlutterMethodChannel(
      name: "dev.camillobucciarelli.custode/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    windowChannel.setMethodCallHandler { call, result in
      guard call.method == "bringToFront" else {
        result(FlutterMethodNotImplemented)
        return
      }
      (NSApp.delegate as? AppDelegate)?.showMainWindow()
      result(nil)
    }
    self.windowChannel = windowChannel
    wipeLegacyAutofillPlaintextArtifacts(reason: "app launch")

    super.awakeFromNib()
  }

  private func wipeLegacyAutofillPlaintextArtifacts(reason: String) {
    let appGroupId = "group.dev.camillobucciarelli.kdbxKeyVault"
    let legacyFileNames = [
      "autofill_entries.json",
      "pending_autofill_saves.json",
    ]
    let legacyDefaultsKeys = [
      "autofill_entries_json",
      "autofill_last_sync_epoch_ms",
      "pending_autofill_saves",
    ]

    guard let containerURL = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: appGroupId
    ) else {
      autofillLog.error("legacy autofill cleanup skipped: app group unavailable reason=\(reason, privacy: .public)")
      return
    }

    for fileName in legacyFileNames {
      let url = containerURL.appendingPathComponent(fileName)
      guard FileManager.default.fileExists(atPath: url.path) else { continue }
      do {
        try FileManager.default.removeItem(at: url)
        autofillLog.info("legacy autofill plaintext file removed name=\(fileName, privacy: .public) reason=\(reason, privacy: .public)")
      } catch {
        autofillLog.error("legacy autofill plaintext removal failed name=\(fileName, privacy: .public) error=\(String(describing: type(of: error)), privacy: .public)")
      }
    }

    if let defaults = UserDefaults(suiteName: appGroupId) {
      for key in legacyDefaultsKeys {
        defaults.removeObject(forKey: key)
      }
    }
  }
}
