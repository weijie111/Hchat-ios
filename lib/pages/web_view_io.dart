import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'package:image_picker/image_picker.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import '../l10n/app_locale.dart';
import '../services/api_client.dart';
import '../services/user_cache.dart';
import '../theme/app_theme.dart';

/// Native（Android/iOS）：内置 WebView 打开网页小程序
///
/// 发现页里后台配置的第三方网页五花八门（有 https 页面混 http 资源、有依赖
/// localStorage、有按 UA 判断移动端的模板）。本实现负责兼容适配，登录态
/// 持久化只走「Cookie 原生备份/恢复」这一条稳妥路径，不干预网页自身的
/// localStorage/sessionStorage，避免破坏网页正常登录/业务逻辑。
Widget buildNativeWebView(String url) => _AppWebView(url: url);

/// 标准 Chrome Mobile UA：让按 UA 判断端的网页把 WebView 识别为移动端。
const String _kMobileUserAgent =
    'Mozilla/5.0 (Linux; Android 13; Mobile) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';

class _AppWebView extends StatefulWidget {
  final String url;
  const _AppWebView({required this.url});

  @override
  State<_AppWebView> createState() => _AppWebViewState();
}

class _AppWebViewState extends State<_AppWebView> with WidgetsBindingObserver {
  static const _storageChannel = MethodChannel('im_app/webview_storage');

  late final WebViewController _controller;
  late final bool _isAndroid;
  bool _storageReady = false;
  String _cookieNamespace = 'default';
  final Set<String> _cookieUrls = <String>{};
  bool _loading = true;
  String _error = '';
  int _autoRetry = 0; // 首次加载失败自动重试次数（最多 1 次）
  bool _loadedOnce = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _isAndroid = WebViewPlatform.instance is AndroidWebViewPlatform;
    late final PlatformWebViewControllerCreationParams params;
    if (_isAndroid) {
      params = AndroidWebViewControllerCreationParams();
    } else {
      params = const PlatformWebViewControllerCreationParams();
    }

    _controller = WebViewController.fromPlatformCreationParams(params)
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFFFFFFFF));

    _controller.setNavigationDelegate(NavigationDelegate(
      onPageStarted: (url) {
        _trackCookieUrl(url);
        // 页面开始加载时也刷一次 Cookie，避免登录 Cookie 尚未落盘就被回收。
        unawaited(_persistCookies());
      },
      onPageFinished: (url) {
        _trackCookieUrl(url);
        // 登录常由 XHR 在页面完成后才写入 Cookie，延迟再刷一次覆盖异步写入。
        unawaited(_persistCookies());
        Future<void>.delayed(const Duration(milliseconds: 1200), () {
          if (mounted) unawaited(_persistCookies());
        });
        if (mounted) {
          _loadedOnce = true;
          setState(() => _loading = false);
        }
      },
      onWebResourceError: (e) {
        // -1/-3 = ERR_ABORTED 等正常中断，忽略
        if (!mounted ||
            _error.isNotEmpty ||
            e.errorCode == -3 ||
            e.errorCode == -1) {
          return;
        }
        // 只把主文档错误当作整页失败；第三方统计/广告/图片失败不影响页面。
        if (e.isForMainFrame == false) return;
        if (!_loadedOnce && _autoRetry < 1) {
          _autoRetry++;
          Future.delayed(const Duration(milliseconds: 500), () {
            if (mounted) _controller.loadRequest(Uri.parse(widget.url));
          });
          return;
        }
        setState(() {
          _error = e.description.isEmpty
              ? AppLocalizations.of(context)
                  .t('webViewLoadFailedWithCode', {'code': '${e.errorCode}'})
              : e.description;
        });
      },
    ));

    // Android 必须先 await 完 Cookie/存储配置，再加载第一个网页（消除竞态）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_initializeAndLoad());
    });
  }

  Future<void> _initializeAndLoad() async {
    _trackCookieUrl(widget.url);
    try {
      _cookieNamespace = await _resolveCookieNamespace();
      // 首屏加载前恢复上次备份的 Cookie（两端原生各自实现）。
      await _restoreCookies();
      if (_isAndroid && _controller.platform is AndroidWebViewController) {
        await _configureAndroid(
            _controller.platform as AndroidWebViewController);
      }
    } catch (_) {
      // 配置失败仍继续加载，不能因为某个 ROM 的兼容接口异常而白屏。
    } finally {
      _storageReady = true;
    }
    if (!mounted) return;
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) _controller.loadRequest(Uri.parse(widget.url));
  }

  /// 按当前登录账号隔离 Cookie 备份，避免 A 账号登录后 B 账号看到 A 的网页登录态。
  Future<String> _resolveCookieNamespace() async {
    final cachedId = UserCache.myId;
    if (cachedId != null && cachedId.isNotEmpty) return 'u_$cachedId';
    try {
      final raw = await ApiClient.instance.readPref('profile');
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final id = decoded['id']?.toString() ?? '';
          if (id.isNotEmpty) return 'u_$id';
        }
      }
    } catch (_) {}
    return 'default';
  }

  /// Android 专属兼容配置。所有异步存储设置都在首屏加载前完成。
  Future<void> _configureAndroid(AndroidWebViewController android) async {
    await android.setUserAgent(_kMobileUserAgent);
    await android.setUseWideViewPort(true);
    await android.enableZoom(true);
    await android.setMixedContentMode(MixedContentMode.compatibilityMode);
    await android.setMediaPlaybackRequiresUserGesture(false);
    await android.setAllowFileAccess(true);
    await android.setAllowContentAccess(true);

    // 第三方 Cookie 必须 await，确保 SSO/iframe/跨域登录请求从第一刻就能写 Cookie。
    final cookieManager = WebViewCookieManager();
    if (cookieManager.platform is AndroidWebViewCookieManager) {
      await (cookieManager.platform as AndroidWebViewCookieManager)
          .setAcceptThirdPartyCookies(android, true);
    }
    await _persistCookies();

    android.setOnShowFileSelector(_onShowFileSelector);
    android.setOnPlatformPermissionRequest(_onPlatformPermissionRequest);
  }

  /// 记录本页面访问过的 origin。登录 Cookie 可能下发在跳转域名/SSO 回调域名上，
  /// 只备份最初的 URL 会漏掉真正承载登录态的 Cookie。
  void _trackCookieUrl(String raw) {
    try {
      final uri = Uri.parse(raw);
      if (uri.scheme != 'http' && uri.scheme != 'https') return;
      if (uri.host.isEmpty) return;
      _cookieUrls.add('${uri.scheme}://${uri.host}/');
    } catch (_) {}
  }

  /// 原生 CookieManager.flush()/CookieStore 落盘 + App 私有备份。
  /// 只操作 Cookie，不触碰网页 localStorage/sessionStorage，无副作用。
  Future<void> _persistCookies() async {
    if (kIsWeb || !_storageReady) return;
    try {
      await _storageChannel.invokeMethod<bool>('persist', <String, dynamic>{
        'namespace': _cookieNamespace,
        'urls': _cookieUrls.toList(growable: false),
      });
    } catch (_) {}
  }

  Future<void> _restoreCookies() async {
    try {
      await _storageChannel.invokeMethod<bool>('restore', <String, dynamic>{
        'namespace': _cookieNamespace,
        'urls': _cookieUrls.toList(growable: false),
      });
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      unawaited(_persistCookies());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_storageReady) unawaited(_persistCookies());
    super.dispose();
  }

  /// 处理网页 <input type=file> / 拍照上传。
  /// 返回选中的本地文件 URI 列表；用户取消返回空列表。
  Future<List<String>> _onShowFileSelector(FileSelectorParams params) async {
    try {
      final types = params.acceptTypes
          .map((e) => e.trim().toLowerCase())
          .where((e) => e.isNotEmpty)
          .toList();
      final wantsImage = types.isEmpty ||
          types.any((t) =>
              t.startsWith('image/') ||
              t == '.jpg' ||
              t == '.jpeg' ||
              t == '.png' ||
              t == '.gif' ||
              t == '.webp' ||
              t == '.heic');
      final wantsVideo = types.any((t) => t.startsWith('video/'));

      if (params.isCaptureEnabled && wantsImage && !wantsVideo) {
        final camOk = await _ensurePermission(Permission.camera);
        if (!camOk) return <String>[];
        final x = await ImagePicker()
            .pickImage(source: ImageSource.camera, imageQuality: 85);
        if (x == null) return <String>[];
        return <String>[Uri.file(x.path).toString()];
      }

      if (wantsImage && !wantsVideo) {
        await _ensurePermission(Permission.photos);
        if (params.mode == FileSelectorMode.openMultiple) {
          final picked = await ImagePicker().pickMultiImage(imageQuality: 85);
          return picked
              .map((x) => Uri.file(x.path).toString())
              .toList(growable: false);
        }
        final x = await ImagePicker()
            .pickImage(source: ImageSource.gallery, imageQuality: 85);
        if (x == null) return <String>[];
        return <String>[Uri.file(x.path).toString()];
      }

      FileType fileType = FileType.any;
      if (wantsVideo && !wantsImage) {
        fileType = FileType.video;
      } else if (wantsImage && wantsVideo) {
        fileType = FileType.media;
      } else if (wantsImage) {
        fileType = FileType.image;
      }
      final picked = await FilePicker.pickFiles(
        type: fileType,
        allowMultiple: params.mode == FileSelectorMode.openMultiple,
        withData: false,
      );
      final files = picked?.files ?? <PlatformFile>[];
      final result = <String>[];
      for (final f in files) {
        if (f.path == null || f.path!.isEmpty) continue;
        result.add(Uri.file(f.path!).toString());
      }
      return result;
    } catch (_) {
      return <String>[];
    }
  }

  Future<bool> _ensurePermission(Permission permission) async {
    if (kIsWeb) return true;
    try {
      final st = await permission.status;
      if (st.isGranted || st.isLimited) return true;
      final r = await permission.request();
      return r.isGranted || r.isLimited;
    } catch (_) {
      return false;
    }
  }

  /// 网页 getUserMedia（摄像头/麦克风）权限请求：先申请系统运行时权限，授予后再放行。
  Future<void> _onPlatformPermissionRequest(
      PlatformWebViewPermissionRequest request) async {
    try {
      final typeNames = request.types.map((t) => t.name).toSet();
      bool needCamera = false;
      bool needMic = false;
      for (final n in typeNames) {
        final lower = n.toLowerCase();
        if (lower.contains('camera')) needCamera = true;
        if (lower.contains('microphone') || lower.contains('audio')) {
          needMic = true;
        }
      }
      bool allGranted = true;
      if (needCamera) {
        final ok = await _ensurePermission(Permission.camera);
        if (!ok) allGranted = false;
      }
      if (needMic) {
        final ok = await _ensurePermission(Permission.microphone);
        if (!ok) allGranted = false;
      }
      if (allGranted) {
        await request.grant();
      } else {
        await request.deny();
      }
    } catch (_) {
      try {
        await request.deny();
      } catch (_) {}
    }
  }

  /// ORB（ERR_BLOCKED_BY_ORB）：Chrome 90+ 的安全嗅探拦截，
  /// 常见于服务器返回的 Content-Type 不是 text/html。
  String get _hint {
    final t = AppLocalizations.of(context).t;
    if (_error.contains('ERR_BLOCKED_BY_ORB') ||
        _error.contains('BLOCKED_BY_ORB')) {
      return t('webViewHintOrb');
    }
    if (_error.contains('ERR_CLEARTEXT_NOT_PERMITTED')) {
      return t('webViewHintCleartext');
    }
    if (_error.contains('ERR_NAME_NOT_RESOLVED') ||
        _error.contains('ERR_HOST_NOT_FOUND') ||
        _error.contains('hostLookup')) {
      return t('webViewHintDns');
    }
    return t('webViewHintDefault');
  }

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context).t;
    if (_error.isNotEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.error_outline,
                  size: 48, color: Color(0xFF9AA3AE)),
              const SizedBox(height: 12),
              Text(t('webViewLoadFailed'),
                  style:
                      const TextStyle(fontSize: 15, color: Color(0xFF6B7480))),
              const SizedBox(height: 6),
              Text(_error,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style:
                      const TextStyle(fontSize: 12, color: Color(0xFF9AA3AE))),
              const SizedBox(height: 10),
              Text(_hint,
                  textAlign: TextAlign.center,
                  style:
                      const TextStyle(fontSize: 12, color: Color(0xFF9AA3AE))),
              const SizedBox(height: 18),
              FilledButton.icon(
                onPressed: () {
                  setState(() {
                    _error = '';
                    _loading = true;
                    _controller.loadRequest(Uri.parse(widget.url));
                  });
                },
                icon: const Icon(Icons.refresh, size: 18),
                label: Text(t('webViewRetry')),
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.primary,
                  foregroundColor: Colors.white,
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Stack(
      children: [
        WebViewWidget(controller: _controller),
        if (_loading)
          const Align(
            alignment: Alignment.topCenter,
            child: LinearProgressIndicator(minHeight: 2),
          ),
      ],
    );
  }
}
