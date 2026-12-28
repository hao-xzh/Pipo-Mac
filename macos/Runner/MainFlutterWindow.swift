import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var channels: PipoChannels?
  private var hdr: PipoHDR?
  private var shortcuts: FlutterMethodChannel?
  #if DEBUG || PIPO_LOCAL_PROFILE
  private var debugQQ: DebugQQAccount?
  #endif

  @IBAction func searchMusic(_ sender: Any?) {
    shortcuts?.invokeMethod("search", arguments: nil)
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    appearance = NSAppearance(named: .darkAqua)
    styleMask.insert(.fullSizeContentView)
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    titlebarSeparatorStyle = .none
    backgroundColor = NSColor(srgbRed: 18/255, green: 22/255, blue: 46/255, alpha: 1)

    RegisterGeneratedPlugins(registry: flutterViewController)
    #if DEBUG || PIPO_LOCAL_PROFILE
    debugQQ = DebugQQAccount(flutterViewController.engine.binaryMessenger)
    #endif
    shortcuts = FlutterMethodChannel(
      name: "app.pipo.mac/shortcuts", binaryMessenger: flutterViewController.engine.binaryMessenger)
    channels = PipoChannels(flutterViewController.engine.binaryMessenger)
    hdr = PipoHDR(flutterViewController.engine.binaryMessenger, view: flutterViewController.view)
    hdr?.textures = flutterViewController.engine
    PlayerBackdrop.prepare()
    minSize = NSSize(width: 540, height: 520)
    if let screen = screen?.visibleFrame, frame.width <= 800 {
      setContentSize(NSSize(width: min(1240, screen.width * 0.9), height: min(840, screen.height * 0.88)))
      center()
    }

    super.awakeFromNib()
  }
}
