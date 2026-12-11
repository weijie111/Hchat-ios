import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var webStorageChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    // 发现页网页登录态：WKWebView 默认 Cookie 会持久化，但 token 若放在
    // sessionStorage，页面销毁/进程被回收后仍会丢。这里按账号 + origin 独立备份。
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "AppDelegate") else {
      return
    }
    let channel = FlutterMethodChannel(
      name: "im_app/webview_storage",
      binaryMessenger: registrar.messenger()
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let args = call.arguments as? [String: Any],
            let namespace = args["namespace"] as? String,
            !namespace.isEmpty else {
        result(FlutterError(code: "invalid_args", message: "namespace required", details: nil))
        return
      }
      switch call.method {
      case "backupStorage":
        guard let origin = args["origin"] as? String,
              let data = args["data"] as? String,
              !origin.isEmpty, !data.isEmpty else {
          result(FlutterError(code: "invalid_args", message: "origin/data required", details: nil))
          return
        }
        UserDefaults.standard.set(data, forKey: "storage_\(namespace)_\(origin)")
        // 老版本 iOS 上强制同步，避免用户立即划掉 App 时异步写入丢失。
        UserDefaults.standard.synchronize()
        result(true)
      case "restoreStorage":
        guard let origin = args["origin"] as? String, !origin.isEmpty else {
          result(nil)
          return
        }
        result(UserDefaults.standard.string(forKey: "storage_\(namespace)_\(origin)"))
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    webStorageChannel = channel
  }
}
