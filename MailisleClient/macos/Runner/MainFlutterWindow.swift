import Cocoa
import FlutterMacOS
import UserNotifications

class MainFlutterWindow: NSWindow {
  private var fileDropChannel: FlutterMethodChannel?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.contentMinSize = NSSize(width: 640, height: 520)
    if !self.setFrameUsingName("MailIsleMainWindow") {
      self.setContentSize(NSSize(width: 1152, height: 760))
      self.center()
    }
    self.setFrameAutosaveName("MailIsleMainWindow")

    RegisterGeneratedPlugins(registry: flutterViewController)
    registerDesktopNotificationChannel(flutterViewController)
    fileDropChannel = FlutterMethodChannel(
      name: "ac.answer.mailisle/file_drop",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    self.registerForDraggedTypes([.fileURL])
    DispatchQueue.main.async {
      (NSApp.delegate as? AppDelegate)?.ensureStatusItem()
    }

    super.awakeFromNib()
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    let hasFiles = sender.draggingPasteboard.canReadObject(
      forClasses: [NSURL.self],
      options: [.urlReadingFileURLsOnly: true]
    )
    if hasFiles {
      fileDropChannel?.invokeMethod("dragState", arguments: true)
      return .copy
    }
    return []
  }

  override func draggingExited(_ sender: NSDraggingInfo?) {
    fileDropChannel?.invokeMethod("dragState", arguments: false)
  }

  override func draggingEnded(_ sender: NSDraggingInfo) {
    fileDropChannel?.invokeMethod("dragState", arguments: false)
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    fileDropChannel?.invokeMethod("dragState", arguments: false)
    guard let urls = sender.draggingPasteboard.readObjects(
      forClasses: [NSURL.self],
      options: [.urlReadingFileURLsOnly: true]
    ) as? [URL] else {
      return false
    }
    let paths = urls.filter { $0.isFileURL }.map { $0.path }
    guard !paths.isEmpty else { return false }
    fileDropChannel?.invokeMethod("filesDropped", arguments: paths)
    return true
  }

  private func registerDesktopNotificationChannel(_ controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: "ac.answer.mailisle/desktop_notifications",
      binaryMessenger: controller.engine.binaryMessenger
    )
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "requestPermission":
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
          DispatchQueue.main.async {
            if let error = error {
              result(FlutterError(code: "UNAVAILABLE", message: error.localizedDescription, details: nil))
            } else {
              result(granted)
            }
          }
        }
      case "show":
        guard let args = call.arguments as? [String: Any],
              let title = args["title"] as? String,
              let body = args["body"] as? String else {
          result(FlutterError(code: "INVALID_ARGS", message: "Missing title or body", details: nil))
          return
        }
        let identifier = (args["id"] as? String)?.isEmpty == false
          ? (args["id"] as! String)
          : UUID().uuidString
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
          DispatchQueue.main.async {
            if let error = error {
              result(FlutterError(code: "NOTIFY_FAILED", message: error.localizedDescription, details: nil))
            } else {
              result(true)
            }
          }
        }
      case "setBadge":
        let count = (call.arguments as? [String: Any])?["count"] as? Int ?? 0
        DispatchQueue.main.async {
          if let delegate = NSApp.delegate as? AppDelegate {
            delegate.updateUnreadBadge(count)
          } else {
            NSApp.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
          }
          result(true)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
