import 'package:flutter/material.dart';

import '../app_navigator.dart';
import '../utils/call_permissions.dart';
import '../l10n/app_locale.dart';
import '../services/call_service.dart';
import '../services/sound_service.dart';
import '../theme/app_theme.dart';
import '../widgets/app_avatar.dart';
import 'call_navigation.dart';

/// 全局来电覆盖层：挂在 MaterialApp.builder 上，
/// 收到 invite 信令时在任意页面之上弹出全屏来电界面。
///
/// 通话最小化后**不再**显示应用内浮条：系统级悬浮小窗已经在屏幕上，
/// 再叠一个应用内浮条只会重复（B-14）。小窗的计时与时长推送已下沉到
/// CallService，移除这里不影响小窗跑秒。
class CallOverlay extends StatelessWidget {
  final Widget? child;
  const CallOverlay({super.key, this.child});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<CallState?>(
      valueListenable: CallService.instance.state,
      builder: (context, s, _) {
        final showIncoming = s != null && s.phase == CallPhase.incoming;
        return Stack(
          children: [
            if (child != null) child!,
            if (showIncoming)
              IncomingCallPage(
                key: ObjectKey(s.session),
                state: s,
              ),
          ],
        );
      },
    );
  }
}

/// 来电界面：大头像 + 对方昵称 + 通话类型 + 拒绝/接听
class IncomingCallPage extends StatefulWidget {
  final CallState state;
  const IncomingCallPage({super.key, required this.state});

  @override
  State<IncomingCallPage> createState() => _IncomingCallPageState();
}

class _IncomingCallPageState extends State<IncomingCallPage>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;
  bool _handling = false;
  bool _needMic = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat(reverse: true);
    // 需求：来电播放铃声（循环，直到接听/拒绝）
    SoundService.instance.startRing(video: widget.state.callType == 'video');
  }

  @override
  void dispose() {
    _pulse.dispose();
    final next = CallService.instance.state.value;
    if (next == null ||
        next.phase != CallPhase.incoming ||
        next.session == widget.state.session) {
      SoundService.instance.stopRing();
    }
    super.dispose();
  }

  Future<void> _accept() async {
    if (_handling) return;
    final call = widget.state;
    final service = CallService.instance;
    setState(() => _handling = true);
    try {
      await SoundService.instance.stopRing();
      if (!mounted || service.state.value != call) return;
      final mic = call.callType == 'video'
          ? (await CallPermissions.ensureForVideoSplit()).mic
          : await CallPermissions.ensureForVoice();
      if (!mounted || service.state.value != call) return;
      _needMic = !mic;
      if (!mic) return;
      final cfg = await service.ensureConfig();
      if (!mounted || service.state.value != call) return;
      final nav = appNavigatorKey.currentState;
      if (nav == null ||
          !(cfg.livekitUsable || cfg.webrtcUsable || cfg.trtcUsable) ||
          !await service.accept(call)) {
        _failed = true;
        return;
      }
      if (!service.isCurrent(call.session)) return;
      if (!nav.mounted) {
        await service.hangup();
        return;
      }
      showCall(nav, call);
    } finally {
      if (mounted && service.state.value == call) {
        setState(() => _handling = false);
        SoundService.instance.startRing(video: call.callType == 'video');
      }
    }
  }

  Future<void> _reject() async {
    if (_handling) return;
    setState(() => _handling = true);
    final call = widget.state;
    await SoundService.instance.stopRing();
    await CallService.instance.reject(call);
  }

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context).t;
    final s = widget.state;
    final isVideo = s.callType == 'video';
    final name = s.peerName.isEmpty ? t('incomingCallUnknown') : s.peerName;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Container(
        width: double.infinity,
        height: double.infinity,
        color: Colors.black,
        child: SafeArea(
          child: Column(
            children: [
              const SizedBox(height: 72),
              Text(isVideo ? t('incomingCallVideo') : t('incomingCallVoice'),
                  style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.7),
                      fontSize: 15)),
              const SizedBox(height: 40),
              ScaleTransition(
                scale: Tween<double>(begin: 1.0, end: 1.06).animate(
                  CurvedAnimation(parent: _pulse, curve: Curves.easeInOut),
                ),
                child: _avatar(name, s.peerAvatar),
              ),
              const SizedBox(height: 28),
              Text(name,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 26,
                      fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              Text(
                  s.isGroup
                      ? t('incomingCallGroupInvite', {
                          'name': s.callerName.isEmpty
                              ? t('incomingCallUnknown')
                              : s.callerName
                        })
                      : (isVideo
                          ? t('incomingCallInviteVideo')
                          : t('incomingCallInviteVoice')),
                  style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.65),
                      fontSize: 14)),
              if (_needMic)
                TextButton(
                    onPressed: CallPermissions.openSettings,
                    child: Text(
                        "${t('callPermMicTitle')} · ${t('scanCamOpenSettings')}")),
              if (_failed && !_needMic)
                const Text('连接失败，请重试', style: TextStyle(color: Colors.white)),
              const Spacer(),
              Padding(
                padding: const EdgeInsets.fromLTRB(40, 0, 40, 56),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _actionBtn(
                      icon: Icons.call_end,
                      label: t('incomingCallReject'),
                      color: AppTheme.danger,
                      onTap: _reject,
                    ),
                    _actionBtn(
                      icon: isVideo ? Icons.videocam : Icons.call,
                      label: t('incomingCallAccept'),
                      color: AppTheme.success,
                      onTap: _accept,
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

  Widget _avatar(String name, String url) {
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
        url: url,
        name: name,
        size: 128,
        background: AppTheme.primary,
      ),
    );
  }

  Widget _actionBtn({
    required IconData icon,
    required String label,
    required Color color,
    required VoidCallback onTap,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkResponse(
          onTap: onTap,
          radius: 44,
          child: Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            child: Icon(icon, color: Colors.white, size: 32),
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
