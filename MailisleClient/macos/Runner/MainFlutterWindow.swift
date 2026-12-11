import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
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

    super.awakeFromNib()
  }
}
