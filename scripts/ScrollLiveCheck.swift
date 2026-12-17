import AppKit
import WebKit

@testable import EtchKit

// Private, offline HTML. A black-and-white code in the outer gutter identifies
// each document scanline. It skips the sampled x-coordinate and stays outside
// the dense registration area. The body contains deliberately similar cards.
let page = """
  <!DOCTYPE html><meta charset="utf-8">
  <style>
  *{box-sizing:border-box}
  body{margin:0;font:14px -apple-system;color:#223048;background:white}
  main{height:100vh;overflow:hidden;position:relative}
  section{height:76px;padding:12px 30px;border-bottom:1px solid #e0e5eb}
  b{display:block;font-size:18px;line-height:26px;color:#285188}
  header,footer{position:fixed;left:0;right:0;background:#142644;color:white;padding-left:30px;line-height:36px}
  header{top:0}footer{bottom:0;line-height:18px;font-size:11px}
  canvas{image-rendering:pixelated;position:absolute;top:0;left:0}
  aside{position:fixed;background:#f6f6fb;border-radius:8px;right:12px;top:93px;padding:8px;color:#157554}
  i{position:absolute;right:10px;width:84px;background:#4361ee;height:6px}
  </style>
  <main><canvas width=13 height=3900></canvas></main>
  <header>Etch · Local WebKit test</header><footer>Offline · page preview</footer>
  <script>
  const main=document.querySelector('main'), ctx=document.querySelector('canvas').getContext('2d');
  ctx.fillStyle='black';
  for(let y=0;y<3900;y++)for(let k=0;k<12;k++)if((y>>k)&1)ctx.fillRect(k<6?k:k+1,y,1,1);
  for(let i=0;i<51;i++){
   const n=(i*719+241)%8111;
   main.insertAdjacentHTML("beforeend",'<section><b>Project status · weekly update</b>Record '+n+' · Issue '+i+' — scheduled tasks &amp; engineering notes</section>');
  }
  function start(mode, positions, delay){
   if(mode.startsWith('dynamic')){
    document.body.insertAdjacentHTML('beforeend','<aside>● Live <span></span></aside><i></i>');
    let t=0;
    setInterval(()=>{
     document.querySelector('span').textContent=(++t*97)%1000;
     document.querySelector('i').style.top=(55+t*4%335)+'px';
     document.querySelector('header').textContent='Etch · Live dashboard / '+t;
     document.querySelector('footer').textContent='Updated '+t+' · '+main.scrollTop;
     document.querySelector('aside').style.transform='translateY('+Math.round(Math.sin(t/4)*18)+'px)';
    },48);
   }
   let i=0;
   const tick=()=>{
     main.scrollTo(0,positions[i++]);
     if(i<positions.length)setTimeout(tick,delay);
     else setTimeout(()=>window.webkit.messageHandlers.status.postMessage('end '+main.scrollTop),250);
   };
   setTimeout(tick,180);
  }
  </script>
  """

// Short selections reproduce a 120 pt wheel step with only 91 pt of overlap.
// Use exactly the same page and offsets in either direction.
func viewport(_ name: String) -> CGSize {
  name.hasPrefix("short") ? CGSize(width: 796, height: 211) : CGSize(width: 660, height: 440)
}

@MainActor final class Host: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
  private var window: NSWindow?
  let args = CommandLine.arguments
  func open() {
    guard args.count == 6, let index = Int(args[2]), NSScreen.screens.indices.contains(index) else {
      exit(2)
    }
    // A WebKit failure must close the child's pipes rather than leave
    // the parent blocked waiting for the end-of-scroll notification.
    DispatchQueue.global().asyncAfter(deadline: .now() + 30) { exit(3) }
    let screen = NSScreen.screens[index]
    let frame = screen.visibleFrame
    let size = viewport(args[3])
    let rect = CGRect(
      x: floor(frame.midX - size.width / 2), y: floor(frame.midY - size.height / 2),
      width: size.width, height: size.height)
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.userContentController.add(self, name: "status")
    let web = WKWebView(frame: CGRect(origin: .zero, size: rect.size), configuration: config)
    let window = NSWindow(
      contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
    self.window = window
    window.hasShadow = false
    window.isReleasedWhenClosed = false
    window.contentView = web
    window.ignoresMouseEvents = true
    window.orderBack(nil)
    web.navigationDelegate = self
    let start = args[3] == "middle" ? 1200 : (args[3].hasSuffix("Up") ? 2400 : 0)
    web.loadHTMLString(page + "<script>main.scrollTo(0, \(start))</script>", baseURL: nil)
  }
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard let window else { exit(2) }
    let frame = NativeImage.quartzRect(fromAppKit: window.frame)
    print(window.windowNumber, Int(frame.minX), Int(frame.minY), Int(window.backingScaleFactor))
    fflush(stdout)
    DispatchQueue.global().async {
      guard readLine() == "go" else { exit(0) }
      DispatchQueue.main.async { [self] in
        webView.callAsyncJavaScript(
          "start(mode,positions,delay)",
          arguments: [
            "mode": args[3], "positions": args[4].split(separator: ",").compactMap { Int($0) },
            "delay": Int(args[5]) ?? 80,
          ], in: nil, in: .page
        ) { result in
          if case .failure(let error) = result {
            print("JS error", error)
            fflush(stdout)
          }
        }
      }
      _ = readLine()
      exit(0)
    }
  }
  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    print(message.body)
    fflush(stdout)
  }
}

enum Failure: Error { case failed(String) }
@MainActor final class Check {
  var ready = false
  var output: Result<CaptureOutput, Error>?
  var notices = [String]()
  var accepted = 0
  var fallback = 0

  func pause(_ ms: Int) async throws { try await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }

  func run(_ index: Int, _ name: String) async throws {
    let fast = Array(stride(from: 120, through: 2400, by: 120))
    let trace: [Int]
    let delay: Int
    switch name {
    case "short", "shortUp":
      trace = name.hasSuffix("Up") ? fast.map { 2400 - $0 } : fast
      delay = 115
    case "fastUp", "dynamicUp":
      trace = fast.map { 2400 - $0 }
      delay = name == "fastUp" ? 44 : 85
    case "middle":
      trace = Array(stride(from: 1080, through: 0, by: -120)) + fast
      delay = 64
    case "rewindUp":
      trace = [2280, 2170, 2030, 2090, 2120, 2280, 2400, 2260] + fast.map { 2400 - $0 }
      delay = 68
    case "rush":
      trace = Array(stride(from: 80, through: 2400, by: 80))
      delay = 20
    case "rewind":
      trace =
        Array(fast.prefix(13)) + [1380, 1110, 850, 600, 350, 120, 0] + Array(fast.prefix(11)) + [
          1200, 930, 640, 390, 150, 0,
        ] + fast
      delay = 70
    case "dynamic":
      trace = [
        73, 126, 240, 360, 506, 628, 730, 820, 740, 590, 400, 280, 195, 350, 500, 660, 850, 920,
        1045, 1235, 1460, 1600, 1731, 1900, 2070, 2240, 2400,
      ]
      delay = 85
    case "return":
      trace = [120, 260, 1300, 1440, 1600, 1750, 1900, 1700, 1320, 1100, 840, 560, 260, 120] + fast
      delay = 85
    case "jump":
      trace = [120, 260, 1300, 1440, 1600, 1750, 1900, 2100, 2300, 2400]
      delay = 140
    default:
      trace = fast
      delay = 44
    }
    let p = Process()
    let input = Pipe()
    let outputPipe = Pipe()
    p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    p.arguments = [
      "--page", String(index), name, trace.map(String.init).joined(separator: ","), String(delay),
    ]
    p.standardInput = input
    p.standardOutput = outputPipe
    try p.run()
    defer { try? input.fileHandleForWriting.close() }
    let reply = { () async -> String in
      await Task.detached {
        String(decoding: outputPipe.fileHandleForReading.availableData, as: UTF8.self)
      }.value
    }
    let first = await reply()
    let info = first.split(whereSeparator: { $0.isWhitespace }).compactMap { Int($0) }
    guard info.count == 4 else { throw Failure.failed("No WebKit window: " + first) }
    guard let id = UInt32(exactly: info[0]), id > 0, (1...3).contains(info[3]) else {
      throw Failure.failed("Invalid window")
    }
    let scale = info[3]
    let size = viewport(name)
    let rect = CGRect(origin: CGPoint(x: info[1], y: info[2]), size: size)
    let expectedWidth = Int(size.width) * scale
    let initialHeight = Int(size.height) * scale
    print("start", index, name, "scale", scale, rect)
    fflush(stdout)
    try await pause(400)
    let image = try await Task.detached { try NativeImage.captureWindow(id, rect: rect) }.value
    guard image.width == expectedWidth && image.height == initialHeight else {
      throw Failure.failed("initial \(image.width)x\(image.height)")
    }
    let session = try ScrollCaptureSession(
      initial: image, globalRect: rect, previousPID: nil, targetWindowID: id,
      progress: {
        self.accepted = $0
        self.fallback = $1
      }, activity: {}, preview: { _, _ in }, autoScrollChanged: { _ in },
      notice: { text, _ in self.notices.append(text) }, ready: { self.ready = true },
      completion: { self.output = $0 })
    defer { session.cancel() }
    session.start()
    for _ in 0..<150 where !ready { try await pause(50) }
    guard ready else { throw Failure.failed("stream timeout") }
    try input.fileHandleForWriting.write(contentsOf: Data("go\n".utf8))
    let end = await reply()
    guard end.hasPrefix("end \(trace.last ?? -1)") else { throw Failure.failed("scroll failed: " + end) }
    try await pause(250)
    session.finishFromUser()
    for _ in 0..<240 where output == nil { try await pause(50) }
    guard let result = try output?.get() else { throw Failure.failed("finish timeout") }
    let img = result.image
    let width = Int(img.width)
    let height = Int(img.height)
    guard width == expectedWidth, height >= initialHeight, img.rgba.count == width * height * 4 else {
      throw Failure.failed("Bad RGBA layout")
    }
    var wrong = 0
    var breaks = [String]()
    img.rgba.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      var last = 0
      for y in (36 * scale)..<(height - 18 * scale) {
        var row = 0
        for k in 0..<12 {
          let x = (k < 6 ? k : k + 1) * scale
          if raw[(y * width + x) * 4] < 120 { row |= 1 << k }
        }
        let delta = row - y / scale
        if delta != 0 { wrong += 1 }
        if delta != last && breaks.count < 10 { breaks.append("\(y):\(delta)") }
        last = delta
      }
    }
    // A deliberate non-overlapping jump should stop at the last
    // trustworthy offset (260) and tell the user that content is missing.
    let expected = initialHeight + (name == "jump" ? 260 : 2400) * scale
    let correct = height == expected && width == expectedWidth && wrong == 0
    let warn = result.warning ?? ""
    print(
      "result", index, name, "height", height, "expected", expected, "bad", wrong, "seams", breaks,
      "matched", accepted, "fallback", fallback, "warning", warn, notices.suffix(2))
    fflush(stdout)
    let filename = "\(index)-\(name)"
    if let dir = ProcessInfo.processInfo.environment["ETCH_TEST_RESULTS"] {
      let root = URL(fileURLWithPath: dir)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try NativeImage.writePNG(img, to: root.appendingPathComponent(filename + ".png").path)
      let log = root.appendingPathComponent("scroll-diagnostic.txt")
      try? Data(contentsOf: log).write(to: root.appendingPathComponent(filename + ".txt"))
    }
    guard correct, name == "jump" ? warn.contains("缺失") : warn.isEmpty else {
      throw Failure.failed(filename)
    }
  }
}

@main struct Runner {
  @MainActor static func main() {
    let args = CommandLine.arguments
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let host = Host()
    if args.dropFirst().first == "--page" {
      host.open()
    } else {
      Task { @MainActor in
        guard NativeImage.preflightPermission() else {
          print("Screen recording permission is required for the live test.")
          exit(2)
        }
        var failures = 0
        let available = NSScreen.screens.indices
        let screens: [Int]
        if let filter = ProcessInfo.processInfo.environment["ETCH_LIVE_DISPLAY"] {
          guard let index = Int(filter), available.contains(index) else {
            print("No display at index", filter)
            exit(2)
          }
          screens = [index]
        } else {
          screens = Array(available)
        }
        guard !screens.isEmpty else { exit(2) }
        let cases = ["short", "shortUp", "fastUp", "rewindUp", "middle", "dynamicUp", "fast", "rush", "rewind", "dynamic", "return", "jump"]
        let selected = Set(args.dropFirst())
        guard selected.isSubset(of: Set(cases)) else {
          print("Unknown test case", selected.subtracting(cases))
          exit(2)
        }
        for index in screens {
          for name in cases where selected.isEmpty || selected.contains(name) {
            do { try await Check().run(index, name) } catch {
              print("FAILED", error)
              failures += 1
            }
          }
        }
        exit(failures == 0 ? 0 : 1)
      }
    }
    app.run()
  }
}
