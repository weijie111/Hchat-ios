import 'dart:async';
import 'dart:convert';
import 'dart:io' show File;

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
/// 2026-12-07 Android 兼容/适配加固：
/// 发现页里后台配置的第三方网页五花八门（有 https 页面混 http 资源、有依赖
/// localStorage、有按 UA 判断移动端的模板）。Android WebView 默认配置较保守，
/// 会出现「样式错乱 / 图片视频加载不出 / 页面被识别成桌面版 / 字体过小」等问题。
///
/// 2026-12-08 二次加固（用户反馈 Android 发现页 3 个问题）：
///  - 网页里 <input type=file> 上传图片点不开、拿不到相册权限：
///    Android WebView 默认不处理文件选择，必须实现 onShowFileSelector 并在
///    选择前申请相册/相机运行时权限；网页 getUserMedia 需 onPermissionRequest 放行。
///  - 网页登录状态记不住：Android WebView 默认关闭第三方 Cookie，且会话 Cookie
///    不落盘。开启第三方 Cookie + 允许文件/内容访问，保证登录态跨域与持久化。
/// 这里全部只在 **仅 Android** 分支放开；iOS 走原有 WebKit 分支保持不变
/// （用户反馈 iOS 正常，WKWebView 默认就支持文件选择/权限/Cookie）。
Widget buildNativeWebView(String url) => _AppWebView(url: url);

/// 标准 Chrome Mobile UA：让按 UA 判断端的网页把 Android WebView 识别为移动端，
/// 而不是「未知/桌面」导致排版错乱或显示 default 兜底内容。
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

  // 导出网页自己的登录存储：Cookie 由原生管理，这里补 localStorage/sessionStorage/window.name。
  // 很多 H5 把 token 放 sessionStorage，WebView 页面一销毁就会丢，仅备份 Cookie 不够。
  static const String _exportStorageJs = r'''(function(){
    try {
      var out = {local: {}, session: {}, name: window.name || ''};
      try {
        for (var i = 0; i < localStorage.length; i++) {
          var k = localStorage.key(i);
          out.local[k] = localStorage.getItem(k);
        }
      } catch (e) {}
      try {
        for (var j = 0; j < sessionStorage.length; j++) {
          var s = sessionStorage.key(j);
          out.session[s] = sessionStorage.getItem(s);
        }
      } catch (e) {}
      return JSON.stringify(out);
    } catch (e) { return '{}'; }
  })()''';

  late final WebViewController _controller;
  late final bool _isAndroid;
  bool _storageReady = false;
  String _cookieNamespace = 'default';
  final Set<String> _cookieUrls = <String>{};
  String? _currentStorageOrigin;
  final Set<String> _restoredStorageOrigins = <String>{};
  bool _pageFinishBusy = false;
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
        _currentStorageOrigin = _originOf(url);
        // 新页面开始前先确保已有 Cookie 已落盘，避免旧登录态尚未写入磁盘。
        if (_isAndroid) {
          _trackCookieUrl(url);
          unawaited(_persistAndroidWebStorage());
        }
      },
      onPageFinished: (url) {
        _currentStorageOrigin = _originOf(url) ?? _currentStorageOrigin;
        if (_isAndroid) {
          _trackCookieUrl(url);
          unawaited(_persistAndroidWebStorage());
        }
        unawaited(_handlePageFinished(url));
        // 登录常由 XHR 在页面完成后才完成，额外延迟备份，覆盖异步写入 token。
        Future<void>.delayed(const Duration(milliseconds: 800), () {
          if (mounted) unawaited(_backupCurrentWebStorage());
        });
        Future<void>.delayed(const Duration(milliseconds: 2500), () {
          if (mounted) unawaited(_backupCurrentWebStorage());
        });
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

    // 关键：Android 必须先 await 完 Cookie/存储配置，再加载第一个网页。
    // 旧实现 fire-and-forget，存在“页面已请求、第三方 Cookie 才开启”的竞态。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_initializeAndLoad());
    });
  }

  Future<void> _initializeAndLoad() async {
    _trackCookieUrl(widget.url);
    try {
      _cookieNamespace = await _resolveCookieNamespace();
      if (_isAndroid) await _restoreAndroidCookies();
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
    // 再等一帧，确保 PlatformView 已挂载，降低部分 ROM 首次加载失败率。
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

    // DOM Storage 已由插件默认开启（localStorage/sessionStorage 可用）。
    // 第三方 Cookie 必须 await，确保 SSO/iframe/跨域登录请求从第一刻就能写 Cookie。
    final cookieManager = WebViewCookieManager();
    if (cookieManager.platform is AndroidWebViewCookieManager) {
      await (cookieManager.platform as AndroidWebViewCookieManager)
          .setAcceptThirdPartyCookies(android, true);
    }
    await _persistAndroidWebStorage();

    android.setOnShowFileSelector(_onShowFileSelector);
    android.setOnPlatformPermissionRequest(_onPlatformPermissionRequest);
  }

  /// 记录本页面访问过的 origin。登录 Cookie 可能下发在跳转域名/SSO 回调域名上，
  /// 只备份最初的 URL 会漏掉真正承载登录态的 Cookie。
  void _trackCookieUrl(String raw) {
    if (!_isAndroid) return;
    try {
      final uri = Uri.parse(raw);
      if (uri.scheme != 'http' && uri.scheme != 'https') return;
      if (uri.host.isEmpty) return;
      _cookieUrls.add('${uri.scheme}://${uri.host}/');
    } catch (_) {}
  }

  /// 原生 CookieManager.flush() + App 私有存储备份。
  ///
  /// vivo 老机型上 WebView 进程被回收时经常不把内存 Cookie 写入自身数据库，
  /// 仅调用 flush() 仍会丢登录态。这里把 Cookie 再单独备份到 SharedPreferences
  /// （commit 同步落盘），下次打开网页前由原生层恢复，彻底绕开 ROM 的差异。
  Future<void> _persistAndroidWebStorage() async {
    if (!_isAndroid || kIsWeb) return;
    try {
      await _storageChannel.invokeMethod<bool>('persist', <String, dynamic>{
        'namespace': _cookieNamespace,
        'urls': _cookieUrls.toList(growable: false),
      });
    } catch (_) {}
  }

  Future<void> _restoreAndroidCookies() async {
    try {
      await _storageChannel.invokeMethod<bool>('restore', <String, dynamic>{
        'namespace': _cookieNamespace,
        'urls': _cookieUrls.toList(growable: false),
      });
    } catch (_) {}
  }

  String? _originOf(String raw) {
    try {
      final uri = Uri.parse(raw);
      if ((uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty) {
        return null;
      }
      return '${uri.scheme}://${uri.host}';
    } catch (_) {
      return null;
    }
  }

  /// 首次页面加载完成后先恢复上次登录存储，再 reload 一次。
  /// 这样网页自己的 JS 在 reload 时就能读到 token，避免先渲染登录页再跳转的闪烁/误判。
  Future<void> _handlePageFinished(String url) async {
    if (_pageFinishBusy || !mounted) return;
    _pageFinishBusy = true;
    try {
      final origin = _originOf(url) ?? _currentStorageOrigin;
      if (origin != null && !_restoredStorageOrigins.contains(origin)) {
        final restored = await _restoreWebStorage(origin);
        if (!mounted) return;
        if (restored) return; // 已 reload，等待下一次 onPageFinished
      }
      await _backupCurrentWebStorage();
      if (mounted) {
        _loadedOnce = true;
        setState(() => _loading = false);
      }
    } finally {
      _pageFinishBusy = false;
    }
  }

  Future<bool> _restoreWebStorage(String origin) async {
    try {
      final saved =
          await _storageChannel.invokeMethod<String>('restoreStorage', {
        'namespace': _cookieNamespace,
        'origin': origin,
      });
      if (saved == null || saved.isEmpty) return false;
      final decoded = jsonDecode(saved);
      if (decoded is! Map) return false;
      final local = decoded['local'];
      final session = decoded['session'];
      final hasData = (local is Map && local.isNotEmpty) ||
          (session is Map && session.isNotEmpty) ||
          (decoded['name']?.toString().isNotEmpty ?? false);
      if (!hasData) return false;

      // saved 已是 JSON 文本，直接作为 JS 对象字面量使用；jsonEncode 防止引号/换行注入。
      final script = '(function(){try{var d=$saved;'
          'localStorage.clear();sessionStorage.clear();'
          'Object.keys(d.local||{}).forEach(function(k){localStorage.setItem(k,d.local[k]);});'
          'Object.keys(d.session||{}).forEach(function(k){sessionStorage.setItem(k,d.session[k]);});'
          'window.name=d.name||"";return true;}catch(e){return false;}})()';
      await _controller.runJavaScript(script);
      _restoredStorageOrigins.add(origin);
      if (mounted) setState(() => _loading = true);
      await _controller.reload();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _backupCurrentWebStorage() async {
    if (!_storageReady || kIsWeb) return;
    final origin = _currentStorageOrigin ?? _originOf(widget.url);
    if (origin == null) return;
    try {
      final raw =
          await _controller.runJavaScriptReturningResult(_exportStorageJs);
      String text = raw is String ? raw : jsonEncode(raw);
      // 不同 WebView 版本可能多包一层 JSON 字符串。
      if (text.startsWith('"')) text = jsonDecode(text);
      final decoded = jsonDecode(text);
      if (decoded is! Map) return;
      await _storageChannel.invokeMethod<bool>('backupStorage', {
        'namespace': _cookieNamespace,
        'origin': origin,
        'data': jsonEncode(decoded),
      });
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      unawaited(_backupCurrentWebStorage());
      if (_isAndroid) unawaited(_persistAndroidWebStorage());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_storageReady) {
      unawaited(_backupCurrentWebStorage());
      if (_isAndroid) unawaited(_persistAndroidWebStorage());
    }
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

      // capture 场景（<input capture> 或带相机意图）：直接拍照/录像，
      // 与微信里网页「拍照上传」行为一致。
      if (params.isCaptureEnabled && wantsImage && !wantsVideo) {
        final camOk = await _ensurePermission(Permission.camera);
        if (!camOk) return <String>[];
        final x = await ImagePicker()
            .pickImage(source: ImageSource.camera, imageQuality: 85);
        if (x == null) return <String>[];
        return <String>[Uri.file(x.path).toString()];
      }

      // 选图：优先用系统相册（image_picker 自己处理 Android 13+ 细分媒体权限，
      // 拿到的路径在 App 私有缓存目录，WebView 有权限读）。多选只在网页允许多选时开。
      if (wantsImage && !wantsVideo) {
        // 相册权限：Android 13+ 是 READ_MEDIA_IMAGES；image_picker 走系统 Photo
        // Picker 时不一定需要，但为兼容老 ROM 显式申请，失败也不阻断（返回 false
        // 时仍尝试选择，由系统 picker 决定）。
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

      // 其它文件 / 视频 / 混合类型：用 file_picker。
      // 按网页 accept 映射文件类型，尽量让选择器只显示可接受的类型。
      FileType fileType = FileType.any;
      if (wantsVideo && !wantsImage) {
        fileType = FileType.video;
      } else if (wantsImage && wantsVideo) {
        fileType = FileType.media;
      } else if (wantsImage) {
        fileType = FileType.image;
      }
      // 申请相册/存储读权限（Android 13+ READ_MEDIA_IMAGES/VIDEO，
      // 老版本 READ_EXTERNAL_STORAGE；Manifest 已声明，这里申请运行时授权）。
      await _ensureMediaReadPermission();

      final result = await FilePicker.pickFiles(
        type: fileType,
        allowMultiple: params.mode == FileSelectorMode.openMultiple,
        withData: false, // 原生只要路径，避免整文件进内存
      );
      final files = result?.files ?? <PlatformFile>[];
      final uris = <String>[];
      for (final f in files) {
        final p = f.path;
        if (p == null || p.isEmpty) continue;
        if (!File(p).existsSync()) continue;
        uris.add(Uri.file(p).toString());
      }
      return uris;
    } catch (_) {
      return <String>[];
    }
  }

  /// 网页里的权限请求（getUserMedia 摄像头/麦克风）。
  /// 先申请 Android 系统运行时权限，全部授予才 grant，否则 deny。
  Future<void> _onPlatformPermissionRequest(
      PlatformWebViewPermissionRequest request) async {
    try {
      // 用 name 匹配而非对象引用（WebViewPermissionResourceType 未重写 ==，
      // 不同版本/路径可能构造出不同实例，name 更稳）。
      final typeNames = request.types.map((t) => t.name).toSet();
      final perms = <Permission>[];
      if (typeNames.contains('camera') ||
          typeNames.contains(WebViewPermissionResourceType.camera.name)) {
        perms.add(Permission.camera);
      }
      if (typeNames.contains('microphone') ||
          typeNames.contains(WebViewPermissionResourceType.microphone.name)) {
        perms.add(Permission.microphone);
      }
      bool allGranted = true;
      if (perms.isNotEmpty) {
        final status = await perms.request();
        allGranted = perms.every((p) =>
            status[p]?.isGranted == true || status[p]?.isLimited == true);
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

  /// 媒体读权限：Android 13+ 用细分权限，老版本用 storage。
  Future<void> _ensureMediaReadPermission() async {
    if (kIsWeb) return;
    try {
      // Permission.photos 在 permission_handler 内部已按 SDK 版本映射到
      // READ_MEDIA_IMAGES / READ_EXTERNAL_STORAGE，无需自己判断版本号。
      final st = await Permission.photos.status;
      if (!st.isGranted && !st.isLimited) {
        await Permission.photos.request();
      }
    } catch (_) {}
  }

  /// ORB（ERR_BLOCKED_BY_ORB）：Chrome 90+ 的安全嗅探拦截，
  /// 常见于服务器返回的 Content-Type 不是 text/html（如 octet-stream / text/plain）。
  String get _hint {
    final t = AppLocalizations.of(context).t;
    if (_error.contains('ERR_BLOCKED_BY_ORB') ||
        _error.contains('BLOCKED_BY_ORB')) {
      return t('webViewHintOrb');
    }
    if (_error.contains('ERR_CLEARTEXT_NOT_PERMITTED')) {
      return t('webViewHintCleartext');
    }
    // DNS 解析失败：失效域名在浏览器里同样打不开，给出更准确的提示。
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
                  // 重新加载（不跳外部浏览器，必须在内置 WebView 内解决）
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
