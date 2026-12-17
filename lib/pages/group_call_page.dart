import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../services/call_media.dart';
import '../services/livekit_call_media.dart';
import '../services/keep_alive_service.dart';
import '../services/call_service.dart';
import '../services/sound_service.dart';
import '../theme/app_theme.dart';
import '../utils/call_permissions.dart';
import '../widgets/app_avatar.dart';
import '../widgets/app_dialogs.dart';
import 'webrtc_call_media.dart';

/// 群组通话页（语音头像宫格 / 视频视频宫格）。
///
/// - 参与人来自 CallService.participants（join/leave/sdp 驱动实时增减）；
/// - 媒体引擎按后台 call_engine 选择（TRTC 房间原生多人 / WebRTC Mesh）；
/// - 入口：主叫 chat_page 发群邀请后进入；被叫 incoming_call_page
///   accept 后进入（此时已 connected，直接进房）。
class GroupCallPage extends StatefulWidget {
  final CallState call;
  const GroupCallPage({super.key, required this.call});

  @override
  State<GroupCallPage> createState() => _GroupCallPageState();
}

class _GroupCallPageState extends State<GroupCallPage> {
  bool _ending = false;
  bool get _active =>
      mounted &&
      !_ending &&
      CallService.instance.isCurrent(widget.call.session);
  int _seconds = 0;
  bool _muted = false;
  bool _cameraOff = false;
  bool _hasCamera = true; // 本端是否有可用摄像头（权限被拒 → 宫格头像占位降级）
  bool _flipCam = false;
  bool _connecting = true;
  String _status = '';
  Timer? _timer;
  CallMedia? _media;
  StreamSubscription<CallEvent>? _sub;

  bool _enteredRoom = false;
  bool _engineReady = false;
  bool _prepared = false;
  bool _ringStarted = false; // 主叫回铃音是否已启动

  String _t(String key, [Map<String, String>? params]) =>
      mounted ? AppLocalizations.of(context).t(key, params) : key;

  String get _myId => CallService.instance.myId;

  bool get _isVideo => widget.call.callType == 'video';

  String? get _roomTitle => widget.call.peerName;

  @override
  void initState() {
    super.initState();
    _sub = CallService.instance.events.listen(_onCallEvent);
    if (_active) {
      _prepare();
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => _closeRoute());
    }
  }

  void _onCallEvent(CallEvent e) {
    if (_ending || e.convId != widget.call.convId) return;
    if (e.action == CallAction.accept && !_active) return;
    switch (e.action) {
      case CallAction.accept:
        // 群通话：首个成员接听即进房（自己接听时 accept 已在 accept() 处理）
        _enterRoom();
        break;
      case CallAction.hangup:
      case CallAction.cancel:
        _finish(_t('groupCallEnded'));
        break;
    }
  }

  Future<void> _prepare() async {
    try {
      final cfg = await CallService.instance.ensureConfig();
      if (!_active) return;
      if (cfg.trtcUsable || cfg.webrtcUsable || cfg.livekitUsable) {
        _engineReady = true;
        _media = createCallMedia(
          engine: cfg.engine,
          iceServers: cfg.iceServers,
        );
        final engine = _media;
        if (engine is LiveKitCallMedia) {
          engine.onPeers = (ids) {
            if (_active)
              CallService.instance.syncGroupPeers(widget.call.session, ids);
          };
          engine.onDisconnected = () {
            if (_active) _fail('通话连接已断开');
          };
          engine.onReconnecting = (retrying) {
            if (!_active) return;
            setState(() {
              _connecting = retrying;
              _status = retrying ? '正在重新连接…' : _t('videoCallInProgress');
            });
          };
        }
        _media!.onSignalOut = (sig) {
          if (_active) CallService.instance.sendMediaSignal(sig);
        };
        CallService.instance.mediaSignalHandler =
            (sig) => _media?.onSignalIn(sig);
      }
      _prepared = true;
      // 被叫：accept() 已把状态置 connected → 直接进房
      final phase = CallService.instance.state.value?.phase;
      if (phase == CallPhase.connected) {
        _enterRoom();
      } else if (mounted) {
        setState(() => _status = _t('groupCallWaiting'));
        if (!_ringStarted) {
          _ringStarted = true;
          SoundService.instance.startRingback(); // 主叫回铃音（嘟嘟声）
        }
      }
    } catch (e) {
      _prepared = true;
      if (_active) _fail('通话初始化失败');
    }
  }

  Future<void> _enterRoom() async {
    if (_enteredRoom || !_active || !_prepared) return;
    if (!_engineReady) {
      _fail('通话引擎不可用');
      return;
    }
    _enteredRoom = true;
    try {
      await SoundService.instance.stopRingback();
      if (!_active) return;
      final perms =
          await CallPermissions.checkMedia(widget.call.callType == 'video');
      if (!_active) return;
      if (!perms.mic) {
        _fail(_t('callPermMicTitle'));
        return;
      }
      _hasCamera = perms.cam;
      _cameraOff = !perms.cam;
      await KeepAliveService.startCallCapture(perms.cam);
      if (!_active) return;
      final media = _media!;
      if (media is WebRtcCallMedia)
        media.receiveVideo = widget.call.callType == 'video';
      final err = await media.join(
        roomId: widget.call.convId,
        myId: _myId,
        isVideo: _isVideo && perms.cam,
        trtcSig: CallService.instance.config?.trtcSig,
      );
      if (!_active) {
        await media.leave();
        return;
      }
      if (err != null) {
        _fail(err);
        return;
      }
      if (media is LiveKitCallMedia && media.localVideoTrack() == null) {
        _cameraOff = true;
      }
      if (widget.call.callType == 'video' && !widget.call.isCaller && _cameraOff) {
        AppDialogs.toast(context, _t('videoCallCamFallback'));
      }
      setState(() {
        _connecting = false;
        _status = _t('videoCallInProgress');
      });
      if (media is! LiveKitCallMedia) SoundService.instance.playCallConnected();
      _startTimer();
      // 媒体就绪 → 广播 join（房内已有成员向自己 offer）
      await CallService.instance.notifyMediaJoined();
    } catch (_) {
      if (_active) _fail('无法加入通话');
    }
  }

  void _startTimer() {
    _timer?.cancel();
    if (!mounted) return;
    setState(() => _connecting = false);
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _seconds++);
      CallService.instance.syncCallSeconds(_seconds);
    });
  }

  void _fail(String message) {
    if (!_active) return;
    unawaited(CallService.instance.hangup());
    _finish(message);
  }

  void _closeRoute() {
    if (!mounted) return;
    final route = ModalRoute.of(context);
    if (route != null && route.isActive)
      Navigator.of(context).removeRoute(route);
  }

  void _finish(String msg) {
    if (!mounted || _ending) return;
    _ending = true;
    _timer?.cancel();
    SoundService.instance.stopRingback();
    _media?.leave();
    _media = null;
    setState(() {
      _status = msg;
      _connecting = true;
    });
    Future.delayed(const Duration(milliseconds: 1200), _closeRoute);
  }

  @override
  void dispose() {
    _sub?.cancel();
    _timer?.cancel();
    if (_active) {
      SoundService.instance.stopRingback();
      unawaited(CallService.instance.hangup());
    }
    _ending = true;
    _media?.leave();
    super.dispose();
  }

  String get _timeText {
    final m = (_seconds ~/ 60).toString().padLeft(2, '0');
    final s = (_seconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Future<void> _hangup() async {
    if (!_active) return;
    _ending = true;
    _timer?.cancel();
    SoundService.instance.stopRingback();
    unawaited(CallService.instance.hangup());
    _closeRoute();
  }

  Future<void> _toggleMute() async {
    if (!_active || _connecting) return;
    setState(() => _muted = !_muted);
    final media = _media;
    await media?.setMuted(_muted);
    if (_active && media is LiveKitCallMedia) {
      setState(() => _muted = !media.microphoneEnabled);
    }
  }

  Future<void> _toggleCamera() async {
    if (!_active || _connecting) return;
    setState(() => _cameraOff = !_cameraOff);
    final media = _media;
    await media?.setCameraOn(!_cameraOff);
    if (_active && media is LiveKitCallMedia) {
      setState(() => _cameraOff = !media.cameraEnabled);
    }
  }

  Future<void> _switchCamera() async {
    if (!_active || _connecting || _cameraOff) return;
    setState(() => _flipCam = !_flipCam);
    await _media?.switchCamera();
  }

  @override
  Widget build(BuildContext context) {
    final isVideo = _isVideo;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Column(
        children: [
          // 顶部：群名 + 通话状态/时长
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Column(
                children: [
                  Text(_roomTitle ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  Text(
                      _connecting
                          ? _status
                          : (_seconds == 0 ? _status : _timeText),
                      style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.7),
                          fontSize: 13)),
                ],
              ),
            ),
          ),
          // 参与人宫格
          Expanded(
            child: ValueListenableBuilder<List<CallParticipant>>(
              valueListenable: CallService.instance.participants,
              builder: (context, members, _) {
                if (members.isEmpty) {
                  return _statusPlaceholder(_status);
                }
                final cross =
                    members.length <= 1 ? 1 : (members.length <= 4 ? 2 : 3);
                return Padding(
                  padding: const EdgeInsets.all(8),
                  child: GridView.count(
                    crossAxisCount: cross,
                    mainAxisSpacing: 8,
                    crossAxisSpacing: 8,
                    childAspectRatio: isVideo ? 0.78 : 1.0,
                    children: [
                      for (final p in members)
                        isVideo
                            ? _videoCell(p)
                            : _voiceCell(p, count: members.length),
                    ],
                  ),
                );
              },
            ),
          ),
          // 底部按钮栏
          SafeArea(
            top: false,
            child: Container(
              padding: const EdgeInsets.fromLTRB(0, 12, 0, 20),
              child: _bottomBar(isVideo),
            ),
          ),
        ],
      ),
    );
  }

  // ============================ 宫格单元 ============================

  /// 视频单元：自己=本地预览，其他成员=远端画面（未出画面时占位）
  Widget _videoCell(CallParticipant p) {
    final isMe = p.id == _myId;
    Widget content;
    if (isMe && (_cameraOff || !_hasCamera)) {
      content = _cellAvatar(p, size: 56);
    } else if (!_enteredRoom || !_engineReady || _media == null) {
      content = _cellAvatar(p, size: 56);
    } else if (isMe) {
      content = _media!.localVideo();
    } else {
      final engine = _media!;
      content = engine is LiveKitCallMedia
          ? engine.remoteOrAvatar(p.id, _cellAvatar(p, size: 56))
          : engine.remoteVideo(p.id);
    }
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF1F1F1F),
        borderRadius: BorderRadius.circular(12),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          content,
          Positioned(
            left: 8,
            bottom: 8,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.black45,
                borderRadius: BorderRadius.circular(20),
              ),
              constraints: const BoxConstraints(maxWidth: 140),
              child: Text(
                isMe ? _t('groupCallMe') : (p.name.isEmpty ? p.id : p.name),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 语音单元：大头像圆 + 昵称
  Widget _voiceCell(CallParticipant p, {required int count}) {
    final isMe = p.id == _myId;
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF1F1F1F),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          _cellAvatar(p, size: count <= 2 ? 88 : 64),
          const SizedBox(height: 10),
          Text(
            isMe ? _t('groupCallMe') : (p.name.isEmpty ? p.id : p.name),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
        ],
      ),
    );
  }

  /// 成员头像（无图回退首字母圆）
  Widget _cellAvatar(CallParticipant p, {double size = 56}) {
    final name = p.name.isEmpty ? p.id : p.name;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: AppTheme.primary,
        shape: BoxShape.circle,
      ),
      clipBehavior: Clip.antiAlias,
      alignment: Alignment.center,
      child: AppAvatar(
        url: p.avatar,
        name: name,
        size: size,
        background: AppTheme.primary,
      ),
    );
  }

  Widget _statusPlaceholder(String text) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(_isVideo ? Icons.videocam : Icons.call,
              color: Colors.white24, size: 56),
          const SizedBox(height: 12),
          Text(text,
              style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.5), fontSize: 14)),
        ],
      ),
    );
  }

  // ============================ 底部按钮 ============================

  Widget _bottomBar(bool isVideo) {
    final children = <Widget>[
      _ctrlBtn(
          _muted ? Icons.mic_off : Icons.mic,
          _muted ? _t('videoCallMuted') : _t('videoCallMicrophone'),
          _toggleMute,
          active: _muted),
      _ctrlBtn(Icons.call_end, _t('videoCallHangUp'), _hangup, danger: true),
    ];
    // 无摄像头（权限被拒）时不显示摄像头开关与翻转——点了也没用
    if (isVideo && _hasCamera) {
      children.addAll([
        _ctrlBtn(
            _cameraOff ? Icons.videocam_off : Icons.videocam,
            _cameraOff ? _t('videoCallCameraClosed') : _t('videoCallCamera'),
            _toggleCamera,
            active: _cameraOff),
        _ctrlBtn(Icons.cameraswitch, _t('videoCallFlip'), _switchCamera,
            active: _flipCam),
      ]);
    }
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: children,
    );
  }

  Widget _ctrlBtn(IconData icon, String label, VoidCallback onTap,
      {bool active = false, bool danger = false}) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkResponse(
          onTap: onTap,
          radius: 36,
          child: Container(
            width: 60,
            height: 60,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: danger
                  ? AppTheme.danger
                  : (active
                      ? Colors.white
                      : Colors.white.withValues(alpha: 0.2)),
            ),
            child: Icon(icon,
                color: active && !danger ? Colors.black : Colors.white,
                size: 28),
          ),
        ),
        const SizedBox(height: 8),
        Text(label,
            style: TextStyle(
                color: Colors.white.withValues(alpha: 0.85), fontSize: 12)),
      ],
    );
  }
}
