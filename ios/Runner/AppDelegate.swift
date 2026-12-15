import Flutter
import UIKit
import AVFAudio

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // 音视频通话音频会话预配置（2026-12-15 iOS 通话「一接就断」根因兜底）：
    // 本 App 的语音消息（flutter_sound）与提示铃声（audioplayers）会各自把
    // AVAudioSession 切成 playback/soloAmbient；LiveKit 通话需要 playAndRecord。
    // 启动时预设通信类别（playAndRecord + 蓝牙/AirPlay + 扬声器），
    // 让 LiveKit 接管后能稳定采集麦克风，避免残留 playback 会话导致麦克风
    // 开启失败（native 报 -4100）而一接就断。
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(
        .playAndRecord,
        mode: .videoChat,
        options: [.allowBluetooth, .allowAirPlay, .defaultToSpeaker]
      )
      try session.setActive(false, options: [])
    } catch {
      // 预配置失败不阻断启动，LiveKit 自动模式仍会在通话时自行配置
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "AppDelegate") else {
      return
    }
    let channel = FlutterMethodChannel(
      name: "im_app/webview_storage",
      binaryMessenger: registrar.messenger()
    )
    channel.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any]
      let rawNamespace = (args?["namespace"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let ns: String = (rawNamespace?.isEmpty == false) ? rawNamespace! : "default"

      switch call.method {
      case "persist":
        AppDelegate.backupCookies(namespace: ns)
        result(true)

      case "restore":
        AppDelegate.restoreCookies(namespace: ns)
        result(true)

      case "backupStorage":
        // 兼容旧通道：仅保存快照，不注入网页存储。
        if let origin = args?["origin"] as? String,
           let data = args?["data"] as? String,
           !origin.isEmpty, !data.isEmpty {
          UserDefaults.standard.set(data, forKey: "storage_\(ns)_\(origin)")
          result(true)
        } else {
          result(FlutterError(code: "invalid_args", message: "origin/data required", details: nil))
        }

      case "restoreStorage":
        // 不再向网页注入旧存储，返回 nil 让前端走“无需恢复”分支。
        result(nil)

      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  // MARK: - Cookie 持久化（只读写 CookieStore，不碰网页 JS 存储）

  private static func cookieKey(_ ns: String) -> String {
    return "webview_cookie_backup_\(ns)"
  }

  private static func backupCookies(namespace ns: String) {
    let storage = HTTPCookieStorage.shared
    guard let cookies = storage.cookies, !cookies.isEmpty else { return }
    var arr: [[String: String]] = []
    for c in cookies {
      let d = c.domain
      if d.isEmpty { continue }
      var item: [String: String] = [:]
      item["name"] = c.name
      item["value"] = c.value
      item["domain"] = d
      item["path"] = c.path.isEmpty ? "/" : c.path
      arr.append(item)
    }
    guard !arr.isEmpty else { return }
    if let data = try? JSONSerialization.data(withJSONObject: arr, options: []) {
      UserDefaults.standard.set(data, forKey: cookieKey(ns))
      UserDefaults.standard.synchronize()
    }
  }

  private static func restoreCookies(namespace ns: String) {
    guard let data = UserDefaults.standard.data(forKey: cookieKey(ns)),
          let arr = try? JSONSerialization.jsonObject(with: data, options: []) as? [[String: String]] else {
      return
    }
    let storage = HTTPCookieStorage.shared
    let expires = Date().addingTimeInterval(60 * 60 * 24 * 365)
    let existing = storage.cookies ?? []
    for item in arr {
      guard let name = item["name"], !name.isEmpty,
            let value = item["value"],
            let domain = item["domain"], !domain.isEmpty else { continue }
      let path = item["path"] ?? "/"
      // 已存在同名同域同路径 Cookie 则跳过，避免覆盖服务端新下发的值。
      let already = existing.contains { $0.name == name && $0.domain == domain && $0.path == path }
      if already { continue }
      let props: [HTTPCookiePropertyKey: Any] = [
        HTTPCookiePropertyKey.name: name,
        HTTPCookiePropertyKey.value: value,
        HTTPCookiePropertyKey.domain: domain,
        HTTPCookiePropertyKey.path: path,
        HTTPCookiePropertyKey.expires: expires,
      ]
      if let cookie = HTTPCookie(properties: props) {
        storage.setCookie(cookie)
      }
    }
  }
}
