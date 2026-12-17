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
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'webrtc_call_media.dart';

/// 语音通话页（单聊）：模糊背景 + 大头像 + 对方姓名 + 通话时长 + 底部按钮栏。
/// 媒体引擎按后台 call_engine 选择（TRTC / WebRTC），页面不感知差异。
class VoiceCallPage extends StatefulWidget {
  final String peerName;
  final String peerAvatar;
  final String? convId; // 会话 ID（房间号）
  final CallState call;
  const VoiceCallPage(
      {super.key,
      required this.call,
      required this.peerName,
      this.peerAvatar = '',
      this.convId});

  @override
  State<VoiceCallPage> createState() => _VoiceCallPageState();
}

class _VoiceCallPageState extends State<VoiceCallPage> {
  bool _ending = false;
  bool get _active =>
      mounted &&
      !_ending &&
      CallService.instance.isCurrent(widget.call.session);
  int _seconds = 0;
  bool _muted = false;
  bool _speaker = true;
  bool _cameraBusy = false;
  bool _sharing = false;
  String? _peerId;
  bool _connecting = true;
  String _status = '正在连接…';
  Timer? _timer;
  CallMedia? _media;
  StreamSubscription<CallEvent>? _sub;

  bool _enteredRoom = false;
  bool _engineReady = false;
  bool _prepared = false;
  bool _pendingAccept = false;
  bool _ringStarted = false; // 主叫回铃音是否已启动

  /// 取本地化文案（未挂载时回退为 key，避免访问失效 context）
  String _t(String key, [Map<String, String>? params]) =>
      mounted ? AppLocalizations.of(context).t(key, params) : key;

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
        _pendingAccept = true;
        _maybeEnter();
        break;
      case CallAction.reject:
        _finish(_t('voiceCallPeerRejected'));
        break;
      case CallAction.hangup:
        _finish(_t('voiceCallEnded'));
        break;
      case CallAction.cancel:
        _finish(_t('voiceCallPeerCancelled'));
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
          engine.onRemoteJoined = (id) {
            if (_active) setState(() => _peerId = id);
          };
          engine.onRemoteLeft = (id) {
            if (_active && _peerId == id) setState(() => _peerId = null);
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
      _maybeEnter();
    } catch (e) {
      _prepared = true;
      if (_active) _fail('通话初始化失败');
    }
  }

  void _maybeEnter() {
    final phase = CallService.instance.state.value?.phase;
    if (phase == CallPhase.connected || _pendingAccept) {
      _enterRoom();
    } else {
      _setStatus(_t('voiceCallWaitingAnswer'));
      if (!_ringStarted) {
        _ringStarted = true;
        SoundService.instance.startRingback(); // 主叫回铃音（嘟嘟声）
      }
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
      await KeepAliveService.startCallCapture(perms.cam);
      if (!_active) return;
      final media = _media!;
      final err = await media.join(
        roomId: widget.call.convId,
        myId: CallService.instance.myId,
        isVideo: false,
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
      setState(() {
        _connecting = false;
        _status = _t('voiceCallInProgress');
      });
      if (media is! LiveKitCallMedia) SoundService.instance.playCallConnected();
      _startTimer();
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

  void _setStatus(String s) {
    if (_active) setState(() => _status = s);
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

  // 在同一 LiveKit 房间增减本端视频轨道。收到远端画面不会开启本端摄像头。
  Future<void> _toggleVideo() async {
    final media = _media;
    if (!_active || _connecting || _cameraBusy || media is! LiveKitCallMedia)
      return;
    setState(() => _cameraBusy = true);
    try {
      if (!_sharing) {
        final permission = await CallPermissions.ensureForVideoSplit();
        if (!_active) return;
        if (!mounted) return;
        if (!permission.cam || !permission.mic) {
          final go = await AppDialogs.confirm(context,
              title: _t('callPermCamTitle'),
              message: _t('callPermCamMsg'),
              confirmText: _t('scanCamOpenSettings'));
          if (go == true) await CallPermissions.openSettings();
          return;
        }
        await KeepAliveService.startCallCapture(true);
        if (!_active) return;
      }
      await media.setCameraOn(!_sharing);
      if (!_active) return;
      if (mounted && !_sharing && !media.cameraEnabled)
        AppDialogs.toast(context, _t('videoCallCamFallback'));
      _sharing = media.cameraEnabled;
      if (!_sharing) await KeepAliveService.startCallCapture(false);
    } finally {
      if (_active) setState(() => _cameraBusy = false);
    }
  }

  Widget _picture() {
    final media = _media;
    final id = _peerId;
    if (media is! LiveKitCallMedia || id == null) return _avatar();
    return Stack(alignment: Alignment.center, children: [
      ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: SizedBox(
              width: 220,
              height: 180,
              child: Center(child: media.remoteOrAvatar(id, _avatar())))),
      if (_sharing)
        Positioned(
            bottom: 0,
            right: 0,
            child: SizedBox(width: 64, height: 88, child: media.localVideo())),
    ]);
  }

  Future<void> _toggleSpeaker() async {
    if (!_active || _connecting) return;
    try {
      setState(() => _speaker = !_speaker);
      if (_media is LiveKitCallMedia) {
        await (_media as LiveKitCallMedia).setSpeaker(_speaker);
      } else if (_media is TrtcCallMedia) {
        await (_media as TrtcCallMedia).setSpeaker(_speaker);
      } else if (_media is WebRtcCallMedia) {
        // 原生端 flutter_webrtc 扬声器/听筒切换
        await Helper.setSpeakerphoneOn(_speaker);
      }
    } catch (_) {
      if (_active) setState(() => _speaker = !_speaker);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Container(
        width: double.infinity,
        height: double.infinity,
        color: Colors.black,
        child: SafeArea(
          child: Column(
            children: [
              const Spacer(flex: 2),
              _picture(),
              const SizedBox(height: 24),
              Text(widget.peerName,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 26,
                      fontWeight: FontWeight.w700)),
              const SizedBox(height: 10),
              Text(
                  _connecting ? _status : (_seconds == 0 ? _status : _timeText),
                  style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.65),
                      fontSize: 14)),
              const Spacer(flex: 3),
              if (!_connecting && _media is LiveKitCallMedia)
                TextButton.icon(
                  onPressed: _cameraBusy ? null : _toggleVideo,
                  icon: Icon(_sharing ? Icons.videocam_off : Icons.videocam),
                  label: Text(_sharing ? '关闭摄像头' : '开启摄像头'),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(40, 0, 40, 56),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _actionBtn(
                      icon: _muted ? Icons.mic_off : Icons.mic,
                      label: _muted
                          ? _t('voiceCallMuted')
                          : _t('voiceCallMicrophone'),
                      color: Colors.white.withValues(alpha: 0.2),
                      iconColor: Colors.white,
                      onTap: _toggleMute,
                    ),
                    _actionBtn(
                      icon: Icons.call_end,
                      label: _t('voiceCallHangUp'),
                      color: AppTheme.danger,
                      iconColor: Colors.white,
                      onTap: _hangup,
                    ),
                    _actionBtn(
                      icon: _speaker ? Icons.volume_up : Icons.hearing,
                      label: _speaker
                          ? _t('voiceCallSpeaker')
                          : _t('voiceCallEarpiece'),
                      color: Colors.white.withValues(alpha: 0.2),
                      iconColor: Colors.white,
                      onTap: _toggleSpeaker,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _avatar() {
    return Container(
      width: 128,
      height: 128,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: AppTheme.primary,
        boxShadow: [
          BoxShadow(
            color: AppTheme.primary.withValues(alpha: 0.45),
            blurRadius: 32,
            spreadRadius: 6,
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      alignment: Alignment.center,
      child: AppAvatar(
        url: widget.peerAvatar,
        name: widget.peerName,
        size: 128,
        background: AppTheme.primary,
      ),
    );
  }

  Widget _actionBtn({
    required IconData icon,
    required String label,
    required Color color,
    required Color iconColor,
    required VoidCallback onTap,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkResponse(
          onTap: onTap,
          radius: 44,
          child: Container(
            width: 68,
            height: 68,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            child: Icon(icon, color: iconColor, size: 30),
          ),
        ),
        const SizedBox(height: 10),
        Text(label,
            style: TextStyle(
                color: Colors.white.withValues(alpha: 0.85), fontSize: 13)),
      ],
    );
  }
}
