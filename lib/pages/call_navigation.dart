import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../services/call_service.dart';
import '../utils/call_permissions.dart';
import '../widgets/app_dialogs.dart';
import 'group_call_page.dart';
import 'video_call_page.dart';
import 'voice_call_page.dart';

bool _dialing = false;

/// 所有拨号入口共用同一次前置授权。授权期间可能收到另一通来电。
Future<void> dialCall(BuildContext context,
    {required String convId,
    required String type,
    required String name,
    required String avatar,
    bool group = false}) async {
  final service = CallService.instance;
  final t = AppLocalizations.of(context).t;
  if (_dialing || service.state.value != null) {
    AppDialogs.toast(context, t('convSetCallBusy'));
    return;
  }
  _dialing = true;
  try {
    final video =
        type == 'video' ? await CallPermissions.ensureForVideoSplit() : null;
    final mic = video?.mic ?? await CallPermissions.ensureForVoice();
    if (!context.mounted || service.state.value != null) return;
    if (!mic || video?.camPermanent == true) {
      final go = await AppDialogs.confirm(context,
          title: t(mic ? 'callPermCamTitle' : 'callPermMicTitle'),
          message: t(mic ? 'callPermCamMsg' : 'callPermMicMsg'),
          confirmText: t('scanCamOpenSettings'));
      if (go == true) {
        await CallPermissions.openSettings();
        return;
      }
      if (!mic || !context.mounted || service.state.value != null) return;
    }
    if (video?.cam == false)
      AppDialogs.toast(context, t('videoCallCamFallback'));
    final nav = Navigator.of(context);
    final call = await service.startCall(
        convId: convId,
        callType: type,
        peerName: name,
        peerAvatar: avatar,
        isGroup: group);
    if (call == null) {
      if (context.mounted)
        AppDialogs.toast(
            context, t('videoCallStartFailed', {'error': '请检查网络或通话配置'}));
      return;
    }
    if (!context.mounted || !nav.mounted) {
      if (service.isCurrent(call.session)) await service.hangup();
      return;
    }
    showCall(nav, call);
  } finally {
    _dialing = false;
  }
}

void showCall(NavigatorState nav, CallState call) {
  if (!CallService.instance.isCurrent(call.session)) return;
  nav.push(MaterialPageRoute<void>(builder: (_) {
    if (call.isGroup) return GroupCallPage(call: call);
    return call.callType == 'video'
        ? VideoCallPage(
            call: call,
            peerName: call.peerName,
            peerAvatar: call.peerAvatar,
            convId: call.convId)
        : VoiceCallPage(
            call: call,
            peerName: call.peerName,
            peerAvatar: call.peerAvatar,
            convId: call.convId);
  }));
}
