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

  private func buildMenuBarLogoImage() -> NSImage? {
    let targetSize = NSSize(width: 18, height: 18)
    guard let source = NSImage(named: NSImage.applicationIconName) ?? NSApp.applicationIconImage else {
      return nil
    }
    let rendered = NSImage(size: targetSize, flipped: false) { rect in
      NSGraphicsContext.current?.imageInterpolation = .high
      let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
      path.addClip()
      source.draw(
        in: rect,
        from: NSRect(origin: .zero, size: source.size),
        operation: .sourceOver,
        fraction: 1.0
      )
      return true
    }
    rendered.isTemplate = false
    return rendered
  }

  private func refreshStatusItemAppearance() {
    guard let button = statusItem?.button else { return }
    if let logo = buildMenuBarLogoImage() {
      button.image = logo
    } else if #available(macOS 11.0, *) {
      let symbolName = unreadCount > 0 ? "envelope.badge.fill" : "envelope.fill"
      let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
      let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "MailIsle")?
        .withSymbolConfiguration(config)
      image?.isTemplate = true
      button.image = image
    }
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
