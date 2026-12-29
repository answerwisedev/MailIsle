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
    // Minimal bold monochrome template silhouette: solid envelope with V-flap cutout + single wave.
    let size = NSSize(width: 18, height: 18)
    let image = NSImage(size: size, flipped: true) { _ in
      NSColor.black.setFill()
      NSColor.black.setStroke()

      // 1. Solid rounded envelope (y: 2.5 .. 12.2, x: 1.5 .. 16.5)
      let envRect = NSRect(x: 1.5, y: 2.5, width: 15.0, height: 9.7)
      NSBezierPath(roundedRect: envRect, xRadius: 2.2, yRadius: 2.2).fill()

      // Crisp V-flap cutout using destinationOut
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current?.compositingOperation = .destinationOut
      let flap = NSBezierPath()
      flap.lineWidth = 1.8
      flap.lineCapStyle = .round
      flap.lineJoinStyle = .round
      flap.move(to: NSPoint(x: 2.6, y: 3.9))
      flap.line(to: NSPoint(x: 9.0, y: 8.6))
      flap.line(to: NSPoint(x: 15.4, y: 3.9))
      flap.stroke()
      NSGraphicsContext.restoreGraphicsState()

      // 2. Single clean wave underneath
      let wave = NSBezierPath()
      wave.lineWidth = 1.9
      wave.lineCapStyle = .round
      wave.move(to: NSPoint(x: 2.2, y: 15.4))
      wave.curve(
        to: NSPoint(x: 15.8, y: 15.4),
        controlPoint1: NSPoint(x: 6.2, y: 13.4),
        controlPoint2: NSPoint(x: 11.8, y: 17.4)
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
