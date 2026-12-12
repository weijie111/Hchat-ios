import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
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
      let namespace = (args?["namespace"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let ns = (namespace?.isEmpty == false) ? namespace! : "default"

      switch call.method {
      // 页面开始/结束加载、切后台时调用：把 WKWebView/系统 Cookie 落盘到 App 私有存储。
      // 只备份 Cookie（网页登录态的标准载体），绝不干预网页自己的 localStorage/sessionStorage，
      // 避免破坏网页正常逻辑。
      case "persist":
        backupCookies(namespace: ns)
        result(true)

      // 首屏加载前调用：把上次备份的 Cookie 恢复到系统 CookieStore。
      // 对于会话 Cookie（无 Expires）补一个一年有效期，避免进程被回收后丢失。
      // 已存在同名 Cookie 不覆盖，避免冲掉服务端刚下发的新值。
      case "restore":
        restoreCookies(namespace: ns)
        result(true)

      case "backupStorage":
        // 保留旧通道兼容，但不再注入/覆盖网页存储，仅静默保存一份快照备查。
        guard let origin = args?["origin"] as? String,
              let data = args?["data"] as? String,
              !origin.isEmpty, !data.isEmpty else {
          result(FlutterError(code: "invalid_args", message: "origin/data required", details: nil))
          return
        }
        UserDefaults.standard.set(data, forKey: "storage_\(ns)_\(origin)")
        result(true)

      case "restoreStorage":
        // 不再向网页注入旧存储（这正是导致"登录后被登出/功能错乱"的原因）。
        // 返回 nil 让 Dart 端走"无需恢复"分支，网页用它自己的登录态。
        result(nil)

      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  // MARK: - Cookie 持久化（无副作用：只读写 CookieStore，不碰网页 JS 存储）

  private func cookieKey(_ ns: String) -> String {
    return "webview_cookie_backup_\(ns)"
  }

  private func backupCookies(namespace ns: String) {
    let storage = HTTPCookieStorage.shared
    guard let cookies = storage.cookies, !cookies.isEmpty else { return }
    // 只保留 name/value/domain/path，恢复时统一重新给有效期。
    var arr: [[String: String]] = []
    for c in cookies {
      let d = c.domain ?? ""
      let p = c.path ?? ""
      if d.isEmpty { continue }
      arr.append([
        "name": c.name,
        "value": c.value,
        "domain": d,
        "path": p,
      ])
    }
    guard !arr.isEmpty,
          let data = try? JSONSerialization.data(withJSONObject: arr, options: []) else {
      return
    }
    UserDefaults.standard.set(data, forKey: cookieKey(ns))
    UserDefaults.standard.synchronize()
  }

  private func restoreCookies(namespace ns: String) {
    guard let data = UserDefaults.standard.data(forKey: cookieKey(ns)),
          let arr = try? JSONSerialization.jsonObject(with: data, options: []) as? [[String: String]] else {
      return
    }
    let storage = HTTPCookieStorage.shared
    let expires = Date().addingTimeInterval(60 * 60 * 24 * 365)
    for item in arr {
      guard let name = item["name"], !name.isEmpty,
            let value = item["value"],
            let domain = item["domain"], !domain.isEmpty else { continue }
      let path = (item["path"]?.isEmpty == false) ? item["path"]! : "/"
      var props: [HTTPCookiePropertyKey: Any] = [
        .name: name,
        .value: value,
        .domain: domain,
        .path: path,
        .expires: expires,
      ]
      if domain.hasPrefix(".") || value.isEmpty {
        // 忽略异常项
      }
      if let cookie = HTTPCookie(properties: props) {
        // 仅当当前没有同名 Cookie 时才写入，避免覆盖服务端新下发的值。
        let exists = (storage.cookies ?? []).contains { $0.name == name && $0.domain == domain && $0.path == path }
        if !exists {
          storage.setCookie(cookie)
        }
      }
    }
  }
}
