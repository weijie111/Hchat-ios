import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import 'web_media_permissions.dart';

/// 拨号、接听时逐项申请，媒体启动前只复核，避免重复弹窗。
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
    if (kIsWeb) {
      final r = await WebMediaPermissions.micCam();
      return r.mic && r.cam;
    }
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
    final cam = mic.granted
        ? await _requestOne(Permission.camera)
        : const _One(granted: false, permanent: false);
    return CallPermResult(
      mic: mic.granted,
      cam: cam.granted,
      micPermanent: mic.permanent,
      camPermanent: cam.permanent,
    );
  }

  static bool _ok(PermissionStatus s) => s.isGranted || s.isLimited;

  static const _rom = MethodChannel('im_app/rom');
  static Future<_One> _requestOne(Permission p, {bool request = true}) async {
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        try {
          final result = await _rom.invokeMethod<String>(
              request ? 'requestCallPermission' : 'checkCallPermission',
              p == Permission.microphone ? 'mic' : 'cam');
          return _One(
              granted: result == 'granted', permanent: result == 'blocked');
        } on MissingPluginException {
          // 兼容旧原生壳。
        }
      }
      var status = await p.status;
      if (request &&
          !_ok(status) &&
          !status.isRestricted &&
          !status.isPermanentlyDenied) {
        status = await p.request();
      }
      return _One(
          granted: _ok(status),
          permanent: status.isPermanentlyDenied || status.isRestricted);
    } catch (_) {
      return const _One(granted: false, permanent: false);
    }
  }

  static Future<CallPermResult> checkMedia(bool video) async {
    if (kIsWeb)
      return CallPermResult(
          mic: true, cam: video, micPermanent: false, camPermanent: false);
    final mic = await _requestOne(Permission.microphone, request: false);
    final cam =
        video && (await _requestOne(Permission.camera, request: false)).granted;
    return CallPermResult(
        mic: mic.granted,
        cam: cam,
        micPermanent: mic.permanent,
        camPermanent: false);
  }

  static Future<bool> _request(List<Permission> perms) async {
    for (final p in perms) {
      if (!(await _requestOne(p)).granted) return false;
    }
    return true;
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
      if (await openAppSettings()) return;
    } catch (_) {}
    if (defaultTargetPlatform == TargetPlatform.android) {
      try {
        await _rom.invokeMethod('openAppDetails');
      } catch (_) {}
    }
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
