import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()

    if let visible = (screen ?? NSScreen.main)?.visibleFrame {
      var frame = self.frame
      frame.origin.y = visible.minY
      frame.size.height = visible.height
      setFrame(frame, display: true)
    }
  }
}
