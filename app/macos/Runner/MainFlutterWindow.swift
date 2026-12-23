import AVFoundation
import CFNetwork
import Cocoa
import CryptoKit
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private let speech = MacSpeech()

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    let registrar = flutterViewController.registrar(forPlugin: "NgslSpeech")
    FlutterMethodChannel(
      name: "com.jonlimx.ngsl_go/network",
      binaryMessenger: registrar.messenger
    ).setMethodCallHandler { call, result in
      guard call.method == "proxyForUrl" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let args = call.arguments as? [String: Any],
            let text = args["url"] as? String,
            let url = URL(string: text),
            ["http", "https"].contains(url.scheme ?? "") else {
        result(FlutterError(code: "proxy", message: "无效的网络地址。", details: nil))
        return
      }
      guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() else {
        result(FlutterError(code: "proxy", message: "无法读取 Mac 系统代理设置。", details: nil))
        return
      }
      let proxies = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as NSArray
      guard let proxy = proxies.firstObject as? [String: Any],
            let type = proxy[kCFProxyTypeKey as String] as? String else {
        result(FlutterError(code: "proxy", message: "无法解析 Mac 系统代理设置。", details: nil))
        return
      }
      if type == kCFProxyTypeNone as String {
        result("DIRECT")
      } else if type == kCFProxyTypeHTTP as String || type == kCFProxyTypeHTTPS as String,
                let host = proxy[kCFProxyHostNameKey as String] as? String,
                let port = proxy[kCFProxyPortNumberKey as String] as? NSNumber {
        let address = host.contains(":") ? "[\(host)]" : host
        result("PROXY \(address):\(port.intValue)")
      } else {
        result(FlutterError(
          code: "proxy",
          message: "请在代理软件中开启系统 HTTP/HTTPS 代理；当前代理类型暂不支持。",
          details: nil
        ))
      }
    }
    FlutterMethodChannel(
      name: "com.jonlimx.ngsl_go/speech",
      binaryMessenger: registrar.messenger
    ).setMethodCallHandler { [speech] call, result in
      speech.handle(call, result: result)
    }

    super.awakeFromNib()

    if let visible = (screen ?? NSScreen.main)?.visibleFrame {
      var frame = self.frame
      frame.origin.y = visible.minY
      frame.size.height = visible.height
      setFrame(frame, display: true)
    }
  }
}

private final class MacSpeech {
  private var player: AVAudioPlayer?
  private let fallbackSpeech = AVSpeechSynthesizer()
  private var generation = 0
  private let work = DispatchQueue(label: "com.jonlimx.ngsl_go.speech.assets")

  private struct Pack: Decodable {
    struct Entry: Decodable {
      let path: String
      let bytes: Int
      let sha256: String
    }
    let version: String
    let totalBytes: Int
    let files: [Entry]
  }

  private func asset(_ name: String) -> URL {
    Bundle.main.bundleURL.appendingPathComponent(
      "Contents/Frameworks/App.framework/Resources/flutter_assets/\(name)"
    )
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "stop", "beginSpeech":
      stop()
      result(call.method == "beginSpeech" ? generation : nil)
    case "play", "playFile":
      let url: URL
      if call.method == "play" {
        guard let name = args["asset"] as? String,
              name.range(of: #"^assets/audio/[A-Za-z0-9_.-]+\.mp3$"#, options: .regularExpression) != nil else {
          result(FlutterError(code: "audio", message: "找不到单词音频。", details: nil))
          return
        }
        stop()
        url = asset(name)
      } else {
        guard args["token"] as? Int == generation,
              let path = args["path"] as? String else {
          result(nil)
          return
        }
        url = URL(fileURLWithPath: path)
      }
      do {
        let audio = try AVAudioPlayer(contentsOf: url)
        audio.enableRate = true
        audio.rate = Float(args["speed"] as? Double ?? 1)
        guard audio.play() else { throw CocoaError(.fileReadUnknown) }
        player = audio
        result(nil)
      } catch {
        result(FlutterError(code: "audio", message: "无法播放语音。", details: nil))
      }
    case "speakOfflineFallback":
      guard args["token"] as? Int == generation,
            let text = args["text"] as? String, !text.isEmpty else {
        result(nil)
        return
      }
      if let error = args["kokoroError"] as? String {
        NSLog("NGSL Go Kokoro playback failed: %@", error)
      }
      let language = args["accent"] as? String == "us" ? "en-US" : "en-GB"
      let voices = AVSpeechSynthesisVoice.speechVoices()
      guard let voice = voices.first(where: { $0.language == language })
        ?? voices.first(where: { $0.language.hasPrefix("en-") }) else {
        result(FlutterError(code: "offlineSpeech", message: "Kokoro 暂不可用，Mac 也未安装英语语音。", details: nil))
        return
      }
      let utterance = AVSpeechUtterance(string: text)
      utterance.voice = voice
      let speed = Float(args["speed"] as? Double ?? 1)
      utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate,
                           max(AVSpeechUtteranceMinimumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * speed))
      fallbackSpeech.speak(utterance)
      result(nil)
    case "voiceStatus", "prepareKokoro":
      let prepare = call.method == "prepareKokoro"
      work.async {
        do {
          let value = try self.modelStatus(prepare: prepare)
          DispatchQueue.main.async { result(value) }
        } catch {
          DispatchQueue.main.async {
            result(FlutterError(code: "kokoro", message: "无法准备 Kokoro 离线语音。", details: error.localizedDescription))
          }
        }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func stop() {
    generation += 1
    player?.stop()
    player = nil
    fallbackSpeech.stopSpeaking(at: .immediate)
  }

  private func modelStatus(prepare: Bool) throws -> [String: Any] {
    let fm = FileManager.default
    let manifest = try Data(contentsOf: asset("assets/tts/kokoro_manifest.json"))
    let pack = try JSONDecoder().decode(Pack.self, from: manifest)
    let archive = asset("assets/tts/kokoro.zip")
    let bundled = fm.fileExists(atPath: archive.path)
    let cache = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent("com.jonlimx.ngslGo", isDirectory: true)
    let stamp = SHA256.hash(data: manifest).map { String(format: "%02x", $0) }.joined()
    let model = cache.appendingPathComponent("kokoro-\(stamp)", isDirectory: true)
    let audio = cache.appendingPathComponent("kokoro-audio", isDirectory: true)
    let ready = pack.files.allSatisfy {
      let size = try? model.appendingPathComponent($0.path).resourceValues(forKeys: [.fileSizeKey]).fileSize
      return size == $0.bytes
    }
    guard prepare else {
      return ["bundled": bundled, "ready": ready, "version": pack.version, "bytes": pack.totalBytes]
    }
    guard bundled else { throw CocoaError(.fileNoSuchFile) }
    try fm.createDirectory(at: audio, withIntermediateDirectories: true)
    if !ready {
      let staging = cache.appendingPathComponent(UUID().uuidString, isDirectory: true)
      defer { try? fm.removeItem(at: staging) }
      let unpack = Process()
      unpack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
      unpack.arguments = ["-x", "-k", archive.path, staging.path]
      try unpack.run()
      unpack.waitUntilExit()
      guard unpack.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
      for entry in pack.files {
        let file = staging.appendingPathComponent(entry.path)
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard data.count == entry.bytes, hash == entry.sha256 else {
          throw CocoaError(.fileReadCorruptFile)
        }
      }
      if fm.fileExists(atPath: model.path) {
        _ = try fm.replaceItemAt(model, withItemAt: staging)
      } else {
        try fm.moveItem(at: staging, to: model)
      }
    }
    return ["model": model.path, "audio": audio.path, "version": pack.version,
            "library": Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/libsherpa-onnx-c-api.dylib").path]
  }
}
