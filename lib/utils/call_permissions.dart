import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';

import 'web_media_permissions.dart';

/// 音视频通话的运行时权限申请。
///
/// 背景：腾讯云 TRTC Flutter 插件**不会**自动申请麦克风/摄像头权限
/// （插件 android 目录下既没有 AndroidManifest，也没有任何 requestPermissions 代码）。
/// 而 im-app 的 android/app/src/main/AndroidManifest.xml 原本一条权限声明都没有，
/// 导致安卓端进房后设备打不开、双方都听不到声音，界面却显示「通话中」。
///
/// 使用：在真实进房（TRTC 已启用）前调用，未授权时提前给出提示。
///
/// 关于「永久拒绝」：OPPO/vivo（ColorOS/OriginOS）等 ROM 上，用户拒绝一次
/// 或系统「隐私权限管控」自动拒绝后，权限会被标记为 permanentlyDenied；
/// 此时再调 request() 系统**不会弹窗、静默返回 denied**，永远拿不到权限，
/// 唯一出路是引导用户去系统设置页手动开启。所以本类会显式识别该状态并
/// 通过返回字段暴露给调用方，由调用方弹出「去设置开启」的引导。
class CallPermissions {
  const CallPermissions._();

  /// 语音通话：麦克风。
  /// H5（2026-09-21 用户明确）：点击拨打时用 getUserMedia 先请求浏览器
  /// 授权，成功才继续；原生走系统权限弹窗。
  static Future<bool> ensureForVoice() async {
    if (kIsWeb) return WebMediaPermissions.mic();
    final r = await _requestOne(Permission.microphone);
    return r.granted;
  }

  /// 视频通话：麦克风 + 摄像头（全部授予才返回 true）
  static Future<bool> ensureForVideo() async {
    if (kIsWeb) return true;
    final r = await _request([Permission.microphone, Permission.camera]);
    return r;
  }

  /// 视频通话拆分申请：麦克风是通话底线（拒绝=无法通话），摄像头尽力而为
  /// （被拒/无设备时降级为「纯语音 + 仅接收对方画面 + 头像占位」，不再挂死通话）。
  ///
  /// 返回：
  /// - [mic]/[cam]：是否已授予（含 iOS 的「受限制授权」）
  /// - [micPermanent]/[camPermanent]：是否为「永久拒绝」状态（需引导去系统设置）
  static Future<CallPermResult> ensureForVideoSplit() async {
    if (kIsWeb) {
      final w = await WebMediaPermissions.micCam();
      return CallPermResult(
          mic: w.mic, cam: w.cam, micPermanent: false, camPermanent: false);
    }
    final mic = await _requestOne(Permission.microphone);
    final cam = await _requestOne(Permission.camera);
    return CallPermResult(
      mic: mic.granted,
      cam: cam.granted,
      micPermanent: mic.permanent,
      camPermanent: cam.permanent,
    );
  }

  static bool _ok(PermissionStatus s) => s.isGranted || s.isLimited;

  /// 单权限申请结果。
  static Future<_One> _requestOne(Permission p) async {
    try {
      final before = await p.status;
      if (_ok(before)) return _One(granted: true, permanent: false);
      // 永久拒绝（或受限）时，request() 在多数 ROM 上不会弹窗、静默失败，
      // 直接标记为永久拒绝，交给调用方引导去设置，避免「每次点都失败」的死循环。
      if (before.isPermanentlyDenied || before.isRestricted) {
        return _One(granted: false, permanent: true);
      }
      final after = await p.request();
      if (_ok(after)) return _One(granted: true, permanent: false);
      if (after.isPermanentlyDenied) {
        return _One(granted: false, permanent: true);
      }
      return _One(granted: false, permanent: false);
    } catch (_) {
      // 插件异常时降级放行，由 TRTC/WebRTC 引擎自己报错
      return _One(granted: true, permanent: false);
    }
  }

  /// 申请权限，全部授予才返回 true（仅原生路径；H5 见 WebMediaPermissions）。
  static Future<bool> _request(List<Permission> perms) async {
    if (kIsWeb) return true;
    try {
      for (final p in perms) {
        final one = await _requestOne(p);
        if (!one.granted) return false;
      }
      return true;
    } catch (_) {
      // 插件在未支持的平台上会抛异常，降级放行由 TRTC 自己报错
      return true;
    }
  }

  /// 麦克风是否处于「永久拒绝」状态（需引导去设置）。
  static Future<bool> micPermanentlyDenied() async {
    if (kIsWeb) return false;
    try {
      final s = await Permission.microphone.status;
      return s.isPermanentlyDenied || s.isRestricted;
    } catch (_) {
      return false;
    }
  }

  /// 摄像头是否处于「永久拒绝」状态（需引导去设置）。
  static Future<bool> camPermanentlyDenied() async {
    if (kIsWeb) return false;
    try {
      final s = await Permission.camera.status;
      return s.isPermanentlyDenied || s.isRestricted;
    } catch (_) {
      return false;
    }
  }

  /// 权限被永久拒绝时引导用户去系统设置页开启
  static Future<void> openSettings() async {
    if (kIsWeb) return;
    try {
      await openAppSettings();
    } catch (_) {}
  }
}

/// 视频通话权限申请结果。
class CallPermResult {
  final bool mic;
  final bool cam;
  final bool micPermanent;
  final bool camPermanent;
  const CallPermResult({
    required this.mic,
    required this.cam,
    required this.micPermanent,
    required this.camPermanent,
  });
}

class _One {
  final bool granted;
  final bool permanent;
  const _One({required this.granted, required this.permanent});
}
