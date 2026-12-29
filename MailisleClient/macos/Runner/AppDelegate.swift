import Cocoa
import FlutterMacOS
import UserNotifications

@main
class AppDelegate: FlutterAppDelegate, UNUserNotificationCenterDelegate {
  private var statusItem: NSStatusItem?
  private var statusMenu: NSMenu?
  private var unreadCount: Int = 0

  override func applicationDidFinishLaunching(_ notification: Notification) {
    super.applicationDidFinishLaunching(notification)
    UNUserNotificationCenter.current().delegate = self
    ensureStatusItem()
  }

  private func isChineseLocale() -> Bool {
    return Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
  }

  func ensureStatusItem() {
    if statusItem != nil { return }
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    item.autosaveName = "MailIsleStatusItem"
    item.isVisible = true
    statusItem = item

    let menu = NSMenu()
    let zh = isChineseLocale()
    let openItem = NSMenuItem(
      title: zh ? "打开信屿 MailIsle" : "Open MailIsle",
      action: #selector(showMainWindow),
      keyEquivalent: ""
    )
    openItem.target = self
    menu.addItem(openItem)
    menu.addItem(NSMenuItem.separator())
    let quitItem = NSMenuItem(
      title: zh ? "退出信屿" : "Quit MailIsle",
      action: #selector(quitApp),
      keyEquivalent: "q"
    )
    quitItem.target = self
    menu.addItem(quitItem)
    statusMenu = menu

    if let button = item.button {
      button.target = self
      button.action = #selector(handleStatusItemClick(_:))
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
      button.imagePosition = .imageLeading
    }
    refreshStatusItemAppearance()
  }

  func updateUnreadBadge(_ count: Int) {
    unreadCount = max(0, count)
    NSApp.dockTile.badgeLabel = unreadCount > 0 ? "\(unreadCount)" : nil
    refreshStatusItemAppearance()
  }

  private func buildMenuBarLogoImage() -> NSImage {
    // Draw MailIsle's signature envelope + wave + sun-dot silhouette as a native macOS template icon
    // (automatically renders crisp white on dark menu bars and black on light menu bars).
    let size = NSSize(width: 18, height: 18)
    let image = NSImage(size: size, flipped: true) { _ in
      NSColor.black.setFill()
      NSColor.black.setStroke()

      // 1. Small sun / notification dot at top-right (matches mark.png)
      let dotRect = NSRect(x: 13.0, y: 1.5, width: 3.0, height: 3.0)
      NSBezierPath(ovalIn: dotRect).fill()

      // 2. Envelope body with V-flap cutout (y: 5.0 .. 12.6, x: 1.5 .. 16.5)
      let envRect = NSRect(x: 1.5, y: 5.2, width: 15.0, height: 7.4)
      let envPath = NSBezierPath(roundedRect: envRect, xRadius: 1.6, yRadius: 1.6)
      envPath.lineWidth = 1.55
      envPath.stroke()

      let flap = NSBezierPath()
      flap.lineWidth = 1.55
      flap.lineCapStyle = .round
      flap.lineJoinStyle = .round
      flap.move(to: NSPoint(x: 2.4, y: 6.1))
      flap.line(to: NSPoint(x: 9.0, y: 10.1))
      flap.line(to: NSPoint(x: 15.6, y: 6.1))
      flap.stroke()

      // 3. Signature island wave underneath (y: ~15.2)
      let wave = NSBezierPath()
      wave.lineWidth = 1.75
      wave.lineCapStyle = .round
      wave.move(to: NSPoint(x: 1.8, y: 15.6))
      wave.curve(
        to: NSPoint(x: 9.0, y: 15.4),
        controlPoint1: NSPoint(x: 4.2, y: 13.8),
        controlPoint2: NSPoint(x: 6.6, y: 13.8)
      )
      wave.curve(
        to: NSPoint(x: 16.2, y: 15.2),
        controlPoint1: NSPoint(x: 11.4, y: 17.0),
        controlPoint2: NSPoint(x: 13.8, y: 17.0)
      )
      wave.stroke()
      return true
    }
    image.isTemplate = true
    return image
  }

  private func refreshStatusItemAppearance() {
    guard let button = statusItem?.button else { return }
    button.image = buildMenuBarLogoImage()
    if unreadCount > 0 {
      let label = unreadCount > 99 ? "99+" : "\(unreadCount)"
      button.title = " \(label)"
      button.toolTip = isChineseLocale()
        ? "信屿 MailIsle（\(unreadCount) 封未读）"
        : "MailIsle (\(unreadCount) unread)"
    } else {
      button.title = ""
      button.toolTip = isChineseLocale() ? "信屿 MailIsle" : "MailIsle"
    }
  }

  @objc private func handleStatusItemClick(_ sender: Any?) {
    guard let event = NSApp.currentEvent else {
      showMainWindow()
      return
    }
    if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
      if let item = statusItem, let menu = statusMenu {
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
      }
    } else {
      showMainWindow()
    }
  }

  @objc func showMainWindow() {
    for window in NSApp.windows {
      if window.canBecomeMain {
        if window.isMiniaturized {
          window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
      }
    }
    NSApp.activate(ignoringOtherApps: true)
  }

  @objc private func quitApp() {
    NSApp.terminate(nil)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag {
      showMainWindow()
    }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    if #available(macOS 11.0, *) {
      completionHandler([.banner, .list, .sound, .badge])
    } else {
      completionHandler([.alert, .sound, .badge])
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    DispatchQueue.main.async {
      self.showMainWindow()
    }
    completionHandler()
  }
}
