import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  private var windowChannel: FlutterMethodChannel?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.minSize = NSSize(width: 480, height: 320)
    self.setContentSize(NSSize(width: 1024, height: 720))
    self.center()
    self.delegate = self

    let channel = FlutterMethodChannel(
      name: "app.gsmlg.webterminal/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "activate":
        NSApp.activate(ignoringOtherApps: true)
        self?.deminiaturize(nil)
        self?.makeKeyAndOrderFront(nil)
        result(nil)
      case "setTitle":
        if let title = call.arguments as? String {
          self?.title = title
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.windowChannel = channel

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    DispatchQueue.main.async {
      NSApp.terminate(sender)
    }
    return false
  }
}
