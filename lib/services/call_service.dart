import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import 'api_client.dart';
import 'keep_alive_service.dart';
import 'user_cache.dart';
import 'ws_service.dart';

/// 通话阶段
enum CallPhase { idle, outgoing, incoming, connected }

/// 通话信令动作（承载在 type=7 消息的 content JSON 里）
class CallAction {
  static const invite = 'invite';
  static const accept = 'accept';
  static const reject = 'reject';
  static const hangup = 'hangup';
  static const cancel = 'cancel'; // 主叫在对方接听前挂断
  // ---- 群通话 / WebRTC 扩展（服务端纯透传）----
  static const join = 'join'; // 接听方媒体就绪，广播入房（WebRTC 触发 offer）
  static const leave = 'leave'; // 群通话中某人退出（通话对其他人继续）
  static const sdp = 'sdp'; // WebRTC offer/answer（{to, kind, sdp}）
  static const ice = 'ice'; // WebRTC ICE 候选（{to, candidate}）
}

/// 群通话成员（宫格 UI 展示）
class CallParticipant {
  final String id;
  final String name;
  final String avatar;
  const CallParticipant({required this.id, this.name = '', this.avatar = ''});

  @override
  bool operator ==(Object other) => other is CallParticipant && other.id == id;
  @override
  int get hashCode => id.hashCode;
}

/// 通话引擎配置（/api/v1/trtc/config 归一化结果）
class CallConfig {
  final String engine; // trtc | webrtc | livekit
  final bool trtcEnabled; // engine=trtc 时是否已配置 appId
  final Map<String, dynamic> trtcSig; // /trtc/usersig 响应（appId/userId/userSig）
  final List<Map<String, dynamic>> iceServers; // WebRTC STUN/TURN
  final String livekitUrl; // LiveKit SFU 房间地址（engine=livekit 时有效）
  const CallConfig({
    required this.engine,
    required this.trtcEnabled,
    this.trtcSig = const {},
    this.iceServers = const [],
    this.livekitUrl = '',
  });

  bool get trtcUsable => engine == 'trtc' && trtcEnabled;
  bool get webrtcUsable => engine == 'webrtc' && iceServers.isNotEmpty;
  // LiveKit 走 SFU：无需 ICE 配置，有 url 即可用（token 由 /livekit/token 按通话签发）
  bool get livekitUsable => engine == 'livekit' && livekitUrl.isNotEmpty;
}

/// 全局通话状态（UI 通过 ValueNotifier 监听）
class CallState {
  final String convId;
  final String callType; // voice / video
  final String peerName;
  final String peerAvatar;
  final CallPhase phase;
  final bool isCaller;
  final bool isGroup; // 群组通话
  final String engine; // trtc | webrtc（invite 协商结果）
  final String callerName; // 群通话：发起人昵称（来电页副标题）

  /// 状态创建时间戳（毫秒）。用于识别「通话结束后残留的僵尸状态」：
  /// 通话页被异常关闭（返回键/切后台被回收）时 dispose 不会走正常挂断流程，
  /// state 会残留。下次来电 _onInvite 若仍按 `!= null` 判占线，就会误发 reject
  /// （主叫秒挂 + 显示「对方已拒绝」）。
  final int createdAtMs;

  final Object session;
  CallState({
    Object? session,
    required this.convId,
    required this.callType,
    required this.peerName,
    required this.peerAvatar,
    required this.phase,
    required this.isCaller,
    this.isGroup = false,
    this.engine = 'trtc',
    this.callerName = '',
    this.createdAtMs = 0,
  }) : session = session ?? Object();

  CallState copyWith({CallPhase? phase}) => CallState(
        convId: convId,
        callType: callType,
        peerName: peerName,
        peerAvatar: peerAvatar,
        session: session,
        phase: phase ?? this.phase,
        isCaller: isCaller,
        isGroup: isGroup,
        engine: engine,
        callerName: callerName,
        createdAtMs: createdAtMs,
      );
}

/// 一次性通话事件（供通话页弹提示 / 关闭页面）
class CallEvent {
  final String action; // accept / reject / hangup / cancel / timeout
  final String convId;
  final int duration;
  const CallEvent(this.action, this.convId, {this.duration = 0});
}

/// 通话信令服务（全局单例）
///
/// 职责：
/// 1. 主叫：发 invite → 等 accept（超时 45s 自动 cancel）
/// 2. 被叫：收 invite → 置 incoming（UI 弹来电页）→ accept/reject
/// 3. 任一方挂断：发 hangup（带时长），对端收到后关闭
/// 4. 群组通话：accept 后媒体就绪广播 join；退出发 leave（别人不挂）；参与人列表实时更新
/// 5. WebRTC 媒体信令（sdp/ice）：页面挂 [mediaSignalHandler] 后逐条转发
///
/// 信令全部走 type=7 消息，content 为 JSON：{action, callType, roomId, ...}
class CallService {
  CallService._();
  static final CallService instance = CallService._();

  final ValueNotifier<CallState?> state = ValueNotifier(null);

  /// 群通话参与人（含自己；UI 宫格监听）
  final ValueNotifier<List<CallParticipant>> participants =
      ValueNotifier(const []);

  /// 当前引擎配置（发起/接听时 ensureConfig 填充；通话页据此创建 CallMedia）
  CallConfig? config;

  /// 通话页挂载的媒体信令处理器（sdp/ice/join/leave 转发进媒体引擎）。
  ///
  /// handler 尚未挂载时到达的信令先入 _pendingMediaSigs 队列，挂载后重放。
  /// 2026-09-17 视频通话「只看到自己画面」根因：被叫 accept 后立即广播 join，
  /// 而主叫还在拉配置/getUserMedia（视频初始化比语音慢数秒），join 早到被
  /// 静默丢弃 → 主叫永远不发 offer → 双方都收不到对方媒体。
  void Function(Map<String, dynamic> sig)? _mediaSignalHandler;

  /// handler 未就绪期间缓存的媒体信令（join/sdp/ice/leave）
  final List<Map<String, dynamic>> _pendingMediaSigs = [];

  void Function(Map<String, dynamic> sig)? get mediaSignalHandler =>
      _mediaSignalHandler;

  set mediaSignalHandler(void Function(Map<String, dynamic> sig)? fn) {
    _mediaSignalHandler = fn;
    if (fn == null) {
      // 通话结束/通话页销毁：清空缓存，防止跨通话重放旧信令
      _pendingMediaSigs.clear();
      return;
    }
    if (_pendingMediaSigs.isEmpty) return;
    final pending = List<Map<String, dynamic>>.of(_pendingMediaSigs);
    _pendingMediaSigs.clear();
    for (final sig in pending) {
      fn(sig);
    }
  }

  /// 媒体信令统一出口：handler 未就绪先缓存（上限 80 条，防异常堆积）
  void _dispatchMediaSignal(Map<String, dynamic> sig) {
    final h = _mediaSignalHandler;
    if (h != null) {
      h(sig);
      return;
    }
    final from = sig['from']?.toString() ??
        sig['userId']?.toString() ??
        sig['to']?.toString() ??
        '';
    if (from.isEmpty) return;
    if (_pendingMediaSigs.length < 80) _pendingMediaSigs.add(sig);
  }

  final _events = StreamController<CallEvent>.broadcast();
  Stream<CallEvent> get events => _events.stream;

  VoidCallback? _wsCancel, _updateCancel, _reconnectCancel;
  final _recent = <String>{};
  final _early = <Map<String, dynamic>>[];
  final _earlyUpdates = <String, Map<String, dynamic>>{};
  int _generation = 0;
  bool isCurrent(Object session) => state.value?.session == session;

  void _remember(String id) {
    if (id.isEmpty) return;
    _recent.add(id);
    if (_recent.length > 128) _recent.remove(_recent.first);
  }

  String _myId = '';
  Timer? _ringTimer;
  DateTime? _connectedAt;
  int _joinTs = 0; // 自己的 join 时间戳（glare 仲裁参考）
  /// 当前通话对应的 invite 记录 msgId（一通电话一条记录模型）：
  /// 主叫取自 invite 发送响应；被叫取自收到的 invite 消息帧。
  /// 结束信令（hangup/cancel/reject）携带它，服务端据此把 invite 记录
  /// 原地改写为最终状态（done/rejected/missed），而不是新增第二条记录。
  String _inviteMsgId = '';

  static const int _ringTimeoutSec = 45;

  /// 群通话 Mesh 人数上限（WebRTC 每对成员一条直连，人数多上行扛不住）
  static const int groupMaxMembers = 4;

  /// 通话累计秒数（通话页每秒回写，挂断时用于上报通话时长）
  int _callSeconds = 0;

  int get callSeconds => _callSeconds;

  /// 通话页每秒回写一次自己的计时
  void syncCallSeconds(int s) {
    _callSeconds = s;
  }

  String get myId => _myId;

  /// 登录后调用：登记自己的 ID + 挂上全局 WS 监听
  Future<void> attach() async {
    _updateCancel ??= GlobalWs.instance.onCallUpdate(_onUpdate);
    _reconnectCancel ??= GlobalWs.instance.onReconnected(refreshCurrent);
    _wsCancel ??= GlobalWs.instance.onMessage(_onWsMessage);
    GlobalWs.instance.ensureConnected();
    await _ensureMyId();
  }

  /// 自己的 ID（用于过滤自己信令的回显，避免把自己发的 invite 当成来电）
  Future<void> _ensureMyId() async {
    final generation = _generation;
    if (_myId.isNotEmpty) return;
    // 进程内缓存命中直接用（一次登录会话只拉一次 /user/profile）
    final cached = UserCache.myId;
    if (cached != null && cached.isNotEmpty) {
      _myId = cached;
      return;
    }
    try {
      final r = await ApiClient.instance.get('/api/v1/user/profile');
      final d = (r.data['data'] as Map<String, dynamic>?);
      if (generation != _generation) return;
      UserCache.setMyProfile(d ?? {});
      _myId = d?['id']?.toString() ?? '';
    } catch (_) {}
  }

  void detach() {
    _generation++;
    _wsCancel?.call();
    _updateCancel?.call();
    _reconnectCancel?.call();
    _wsCancel = _updateCancel = _reconnectCancel = null;
    final previous = state.value;
    _reset();
    if (previous != null) _emit(CallEvent(CallAction.hangup, previous.convId));
    _recent.clear();
  }

  Future<void> resetSession() async {
    detach();
    _myId = '';
    config = null;
  }

  Future<CallConfig> ensureConfig() async {
    final generation = _generation;
    final cached = config;
    if (cached != null) return cached;
    var engine = 'trtc';
    var trtcEnabled = false;
    var iceServers = const <Map<String, dynamic>>[];
    var trtcSig = const <String, dynamic>{};
    var livekitUrl = '';
    try {
      final r = await ApiClient.instance.get('/api/v1/trtc/config');
      final c = (r.data['data'] as Map<String, dynamic>?) ?? {};
      final rawEngine = (c['engine']?.toString() ?? 'trtc');
      engine = ['webrtc', 'livekit'].contains(rawEngine) ? rawEngine : 'trtc';
      if (engine == 'trtc') {
        trtcEnabled = c['enabled'] == true;
        if (trtcEnabled) {
          try {
            final sig = await ApiClient.instance
                .get('/api/v1/trtc/usersig', query: {'room': ''});
            final d = (sig.data['data'] as Map<String, dynamic>?) ?? {};
            if (d['userSig'] != null) trtcSig = d;
          } catch (_) {}
          if (trtcSig.isEmpty) trtcEnabled = false;
        }
      } else if (engine == 'webrtc') {
        final w = c['webrtc'] as Map<String, dynamic>?;
        final raw = (w?['iceServers'] as List<dynamic>? ?? [])
            .whereType<Map>()
            .map((e) => e.map((k, v) => MapEntry(k.toString(), v)))
            .toList();
        iceServers = raw;
      } else if (engine == 'livekit') {
        final lk = c['livekit'] as Map<String, dynamic>?;
        livekitUrl = lk?['url']?.toString() ?? '';
      }
    } catch (_) {}
    final result = CallConfig(
      engine: engine,
      trtcEnabled: trtcEnabled,
      trtcSig: trtcSig,
      iceServers: iceServers,
      livekitUrl: livekitUrl,
    );
    if (generation == _generation &&
        (result.livekitUsable || result.webrtcUsable || result.trtcUsable)) {
      config = result;
    }
    return result;
  }

  // ============================ 主叫 ============================

  Future<bool> _signalingReady() async {
    final ws = GlobalWs.instance;
    if (ws.isAlive) return true;
    ws.reconnectIfNeeded();
    for (var i = 0; i < 40 && !ws.isAlive; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return ws.isAlive;
  }

  /// 发起单聊或群通话，收到发送确认后打开通话页。
  Future<CallState?> startCall({
    required String convId,
    required String callType,
    required String peerName,
    String peerAvatar = '',
    bool isGroup = false,
  }) async {
    final generation = _generation;
    if (state.value != null || convId.isEmpty) return null;
    await attach();
    if (!await _signalingReady()) return null;
    final cfg = await ensureConfig();
    if (generation != _generation ||
        state.value != null ||
        _myId.isEmpty ||
        !(cfg.livekitUsable || cfg.webrtcUsable || cfg.trtcUsable)) return null;
    final me = UserCache.myProfileData;
    final name = me?['nickname']?.toString() ?? '';
    final avatar = me?['avatar']?.toString() ?? '';
    final call = CallState(
        convId: convId,
        callType: callType,
        peerName: peerName,
        peerAvatar: peerAvatar,
        phase: CallPhase.outgoing,
        isCaller: true,
        isGroup: isGroup,
        engine: cfg.engine,
        callerName: name,
        createdAtMs: DateTime.now().millisecondsSinceEpoch);
    state.value = call;
    if (isGroup)
      _setParticipants(
          [CallParticipant(id: _myId, name: name, avatar: avatar)]);
    await KeepAliveService.pauseSilentAudio();
    if (!isCurrent(call.session)) return null;
    final mid = await _sendSignal(
        convId: convId,
        action: CallAction.invite,
        callType: callType,
        callerName: name,
        callerAvatar: avatar,
        extras: {
          'engine': cfg.engine,
          if (isGroup) ...{
            'group': true,
            'groupName': peerName,
            'groupAvatar': peerAvatar
          }
        });
    if (!isCurrent(call.session)) return null;
    if (mid == null) {
      _reset();
      return null;
    }
    _inviteMsgId = mid;
    _remember(mid);
    final update = _earlyUpdates[mid];
    _earlyUpdates.clear();
    if (update != null) _onUpdate(update);
    if (!isCurrent(call.session)) return null;
    _startRingTimeout(convId);
    // 对方的即时应答可能比发送接口的 HTTP 响应更早到达。
    final pending = _early.toList();
    _early.clear();
    for (final frame in pending) {
      if (!isCurrent(call.session)) return null;
      await _onWsMessage(frame);
    }
    return isCurrent(call.session) ? state.value : null;
  }

  void _startRingTimeout(String convId, [int seconds = _ringTimeoutSec]) {
    _ringTimer?.cancel();
    _ringTimer = Timer(Duration(seconds: seconds), () {
      final s = state.value;
      if (s != null && s.convId == convId && s.phase == CallPhase.incoming) {
        // accept 有独立超时，回包后再决定是否清理这次来电。
        if (!_accepting) _reset();
        return;
      }
      if (s != null && s.convId == convId && s.phase == CallPhase.outgoing) {
        _sendSignal(
            convId: convId,
            action: CallAction.cancel,
            callType: s.callType,
            extras: s.isGroup ? {'group': true} : null,
            // 单聊振铃超时 → cancel 需要服务端把 invite 记录改写为「通话未接通」；
            // 群通话 cancel 仍是纯信令。
            silent: s.isGroup);
        _reset();
        _emit(CallEvent(CallAction.cancel, convId));
      }
    });
  }

  // ============================ 被叫 ============================

  CancelToken? _acceptRequest;
  bool get _accepting => _acceptRequest != null;

  /// 接听确认期间若取消或切换账号，旧响应不得恢复状态。
  Future<bool> accept(CallState s) async {
    if (state.value != s || s.phase != CallPhase.incoming) return false;
    if (!await _signalingReady() || state.value != s || _accepting)
      return false;
    if (DateTime.now().millisecondsSinceEpoch - s.createdAtMs >=
        _ringTimeoutSec * 1000) {
      _reset();
      return false;
    }
    final inviteId = _inviteMsgId;
    final request = CancelToken();
    _acceptRequest = request;
    final mid = await _sendSignal(
      convId: s.convId,
      action: CallAction.accept,
      callType: s.callType,
      silent: true,
      cancelToken: request,
    ).timeout(const Duration(seconds: 15), onTimeout: () {
      request.cancel();
      return null;
    });
    if (_acceptRequest != request) return false;
    _acceptRequest = null;
    if (state.value != s || _inviteMsgId != inviteId) return false;
    if (mid == null) {
      // 振铃期内仍可重试，已跳过一次性计时器的清理则在这里补上。
      if (_ringTimer?.isActive != true) _reset();
      return false;
    }
    _ringTimer?.cancel();
    _connectedAt = DateTime.now();
    _callSeconds = 0;
    state.value = s.copyWith(phase: CallPhase.connected);
    if (s.isGroup) {
      _addParticipant(CallParticipant(
        id: _myId,
        name: UserCache.myProfileData?['nickname']?.toString() ?? '',
        avatar: UserCache.myProfileData?['avatar']?.toString() ?? '',
      ));
    }
    _emit(CallEvent(CallAction.accept, s.convId));
    return true;
  }

  /// 拒接：发 reject，回到 idle。
  /// 单聊 reject 非 silent：服务端把 invite 记录改写为「对方拒绝接听」。
  Future<void> reject(CallState s) async {
    if (state.value != s || s.phase != CallPhase.incoming) return;
    _ringTimer?.cancel();
    final sent = _sendSignal(
      convId: s.convId,
      action: CallAction.reject,
      callType: s.callType,
      silent: s.isGroup,
    );
    _reset();
    await sent;
  }

  // ============================ 通用 ============================

  /// 挂断：发 hangup（带通话时长），回到 idle
  /// 群通话：发 leave（带时长，可留通话记录），通话对其他成员继续
  Future<void> hangup() async {
    final s = state.value;
    if (s == null) return;
    _ringTimer?.cancel();
    // 先取时长再清 _connectedAt：_elapsedSec() 依赖它，先置 null 会恒得 00:00
    final dur = _elapsedSec();
    _connectedAt = null;
    final action = s.isGroup && s.phase == CallPhase.connected
        ? CallAction.leave
        : (s.phase == CallPhase.connected
            ? CallAction.hangup
            : CallAction.cancel);
    // 单聊 hangup/cancel **不 silent**：服务端把 invite 记录原地改写为最终态
    // （接通挂断 = 带时长的「语音通话 00:05」；未接取消 = 「通话未接通」），
    // 不再新增第二条通话记录。群 leave 是纯信令，只转发不落库。
    final sent = _sendSignal(
      convId: s.convId,
      action: action,
      callType: s.callType,
      duration: dur,
      extras: s.isGroup ? {'group': true, 'userId': _myId} : null,
      silent: s.isGroup,
    );
    _reset();
    await sent;
  }

  int _elapsedSec() {
    final t = _connectedAt;
    if (t == null) return 0;
    return DateTime.now().difference(t).inSeconds;
  }

  void _reset() {
    _acceptRequest?.cancel();
    _acceptRequest = null;
    _ringTimer?.cancel();
    _ringTimer = null;
    _connectedAt = null;
    state.value = null;
    participants.value = const [];
    mediaSignalHandler = null;
    _joinTs = 0;
    _callSeconds = 0;
    _early.clear();
    _earlyUpdates.clear();
    _inviteMsgId = '';
    // 通话结束 → 恢复静音保活音频（若前台服务仍在运行）
    KeepAliveService.resumeSilentAudio();
  }

  void _emit(CallEvent e) {
    if (!_events.isClosed) _events.add(e);
  }

  // ============================ 媒体就绪 ============================

  /// 通话页媒体引擎 join 成功后调用：
  /// - 被叫/群成员广播 join（房间内已有成员向其发 WebRTC offer；TRTC 用于成员列表）
  /// - 单聊主叫不需要广播（主叫收到被叫 join 后主动 offer）
  Future<void> notifyMediaJoined() async {
    final s = state.value;
    if (s == null) return;
    _joinTs = DateTime.now().millisecondsSinceEpoch;
    if (s.isCaller && !s.isGroup) return;
    final me = UserCache.myProfileData;
    await _sendSignal(
      convId: s.convId,
      action: CallAction.join,
      callType: s.callType,
      silent: true,
      extras: {
        'group': true,
        'userId': _myId,
        'name': me?['nickname']?.toString() ?? '',
        'avatar': me?['avatar']?.toString() ?? '',
        'ts': _joinTs,
      },
    );
  }

  /// 转发 WebRTC 媒体信令（sdp/ice）到对端（type=7 透传，服务端零逻辑）
  Future<void> sendMediaSignal(Map<String, dynamic> sig) async {
    final s = state.value;
    if (s == null) return;
    await _sendSignal(
      convId: s.convId,
      action: sig['action']?.toString() ?? '',
      callType: s.callType,
      silent: true,
      extras: {...sig, 'group': true},
    );
  }

  // ============================ 参与人 ============================

  void syncGroupPeers(Object session, Set<String> ids) {
    if (!isCurrent(session) || !state.value!.isGroup) return;
    final known = {for (final p in participants.value) p.id: p};
    _setParticipants([
      for (final id in {_myId, ...ids}) known[id] ?? CallParticipant(id: id)
    ]);
  }

  void _setParticipants(List<CallParticipant> list) {
    participants.value = List.unmodifiable(list);
  }

  void _addParticipant(CallParticipant p) {
    final list = [...participants.value];
    final index = list.indexWhere((e) => e.id == p.id);
    if (index < 0) {
      list.add(p);
    } else if (p.name.isNotEmpty || p.avatar.isNotEmpty) {
      list[index] = p;
    } else {
      return;
    }
    _setParticipants(list);
  }

  void _removeParticipant(String id) {
    _setParticipants(participants.value.where((e) => e.id != id).toList());
  }

  // ============================ 收信令 ============================

  void _onUpdate(Map<String, dynamic> m) {
    final id = m['msgId']?.toString() ?? '';
    if (id.isEmpty) return;
    _remember(id);
    final s = state.value;
    if (s != null &&
        s.isCaller &&
        _inviteMsgId.isEmpty &&
        s.convId == m['conversationId']?.toString() &&
        _earlyUpdates.length < 16) {
      _earlyUpdates[id] = m;
      return;
    }
    if (id != _inviteMsgId ||
        s == null ||
        s.isGroup ||
        s.convId != m['conversationId']?.toString()) return;
    try {
      final raw = m['content'];
      final status = (raw is String ? jsonDecode(raw) : raw)['status'];
      if (status == 'rejected' && s.phase == CallPhase.connected) return;
      if (!['rejected', 'missed', 'done'].contains(status)) return;
      _reset();
      _emit(CallEvent(
          status == 'rejected'
              ? CallAction.reject
              : status == 'missed'
                  ? CallAction.cancel
                  : CallAction.hangup,
          s.convId));
    } catch (_) {}
  }

  void refreshCurrent() {
    final s = state.value;
    if (s != null && !s.isGroup && _inviteMsgId.isNotEmpty) {
      unawaited(recoverInvite(s.convId, _inviteMsgId, refreshOnly: true));
    }
  }

  // 推送只是线索，必须用当前账号可见的服务器记录核对邀请和结束状态。
  Future<bool> recoverInvite(String convId, String id,
      {bool refreshOnly = false}) async {
    if (id.isEmpty || convId.isEmpty) return false;
    if (!refreshOnly && _recent.contains(id)) return id == _inviteMsgId;
    final generation = _generation;
    try {
      final r = await ApiClient.instance.get('/api/v1/message/history',
          query: {'convId': convId, 'limit': 80});
      if (generation != _generation) return false;
      for (final m
          in (r.data['data'] as List).whereType<Map<String, dynamic>>()) {
        if (m['msgId']?.toString() != id ||
            m['conversationId']?.toString() != convId ||
            m['type'] != 7) continue;
        final raw = m['content'];
        final sig = raw is String ? jsonDecode(raw) : raw;
        if (sig['status'] != null) {
          _onUpdate(m);
        } else if (!refreshOnly &&
            sig['action'] == CallAction.invite &&
            DateTime.tryParse(m['createdAt']?.toString() ?? '') != null) {
          await _onWsMessage(m);
        }
        break;
      }
    } catch (_) {}
    return _inviteMsgId == id;
  }

  Future<void> _onWsMessage(Map<String, dynamic> m) async {
    // 只处理通话信令 type=7
    final type = int.tryParse(m['type'].toString());
    if (type != 7) return;

    // 自己 ID 未知时补拉一次，否则会把自己的信令回显当成对方来电
    final generation = _generation;
    if (_myId.isEmpty) await _ensureMyId();
    if (_myId.isEmpty || generation != _generation) return;
    final senderId = m['senderId']?.toString() ?? '';
    // 自己的回显忽略
    if (senderId.isEmpty) return;

    final convId = m['conversationId']?.toString() ?? '';
    if (convId.isEmpty) return;

    Map<String, dynamic> sig = {};
    try {
      final raw = m['content'];
      sig = raw is String
          ? (jsonDecode(raw) as Map<String, dynamic>)
          : (raw as Map<String, dynamic>);
    } catch (_) {
      return;
    }
    sig = {...sig, 'from': senderId};
    final action = sig['action']?.toString() ?? CallAction.invite;
    if (action == CallAction.invite &&
        !['voice', 'video'].contains(sig['callType'])) return;
    final mid = m['msgId']?.toString() ?? '';
    final ref = sig['inviteMsgId']?.toString() ?? '';
    final current = state.value;
    if (senderId == _myId) {
      // 同账号另一设备已经应答。
      if (current?.phase == CallPhase.incoming &&
          current?.convId == convId &&
          ref.isNotEmpty &&
          ref == _inviteMsgId &&
          (action == CallAction.accept || action == CallAction.reject) &&
          !_accepting) _reset();
      return;
    }
    if (action == CallAction.invite) {
      if (sig['status'] != null || _recent.contains(mid)) return;
      final created = DateTime.tryParse(m['createdAt']?.toString() ?? '');
      final ts =
          created?.millisecondsSinceEpoch ?? int.tryParse('${sig['ts']}') ?? 0;
      int ageSeconds() =>
          ts > 0 ? (DateTime.now().millisecondsSinceEpoch - ts) ~/ 1000 : 0;
      var age = ageSeconds();
      if (age >= _ringTimeoutSec) return;
      // 同一会话重拨时若漏收了上次 cancel，先核实旧记录，不能凭新帧打断正在接听的电话。
      if (current != null &&
          current.convId == convId &&
          !current.isGroup &&
          current.phase == CallPhase.incoming &&
          _inviteMsgId.isNotEmpty &&
          mid.isNotEmpty &&
          mid != _inviteMsgId &&
          !_accepting) {
        await recoverInvite(convId, _inviteMsgId, refreshOnly: true);
        age = ageSeconds();
        if (age >= _ringTimeoutSec ||
            generation != _generation ||
            _recent.contains(mid)) return;
      }
      _remember(mid);
      _onInvite(convId, sig, sig['callType']?.toString() ?? 'voice',
          sig['group'] == true, mid, _ringTimeoutSec - (age > 0 ? age : 0));
      return;
    }
    if (current == null || current.convId != convId) return;
    // 会话广播的定向信令须在早期缓存、补成员和媒体分发之前过滤。
    if (action == CallAction.sdp || action == CallAction.ice) {
      final to = sig['to']?.toString() ?? '';
      if (to.isNotEmpty && to != _myId) return;
    }
    if (current.isCaller && _inviteMsgId.isEmpty) {
      if (_early.length < 80) _early.add(m);
      return;
    }
    if (ref.isNotEmpty && ref != _inviteMsgId) return;
    if (ref.isEmpty && _inviteMsgId.isNotEmpty) {
      // 兼容不带引用的旧端，用服务器时间过滤明显早于本次拨号的延迟帧。
      final created = DateTime.tryParse(m['createdAt']?.toString() ?? '');
      if (created != null &&
          created.millisecondsSinceEpoch + 3000 < current.createdAtMs) return;
    }
    switch (action) {
      case CallAction.accept:
        final s = current;
        if (!s.isCaller || s.phase != CallPhase.outgoing) return;
        _ringTimer?.cancel();
        _connectedAt = DateTime.now();
        _callSeconds = 0;
        state.value = s.copyWith(phase: CallPhase.connected);
        _emit(CallEvent(CallAction.accept, convId));
        break;

      case CallAction.reject:
        final s = state.value;
        if (s == null || s.convId != convId) return;
        if (s.isGroup || !s.isCaller || s.phase != CallPhase.outgoing) return;
        _reset();
        _emit(CallEvent(action, convId));
        break;

      case CallAction.hangup:
      case CallAction.cancel:
        final s = state.value;
        if (s == null || s.convId != convId) return;
        _reset();
        _emit(CallEvent(action, convId,
            duration: (sig['duration'] as num?)?.toInt() ?? 0));
        break;

      case CallAction.leave:
      // 群通话成员退出（单聊不会出现）
      case 'join':
        _onMemberSignal(convId, sig, action);
        break;

      case 'sdp':
      case 'ice':
        final s = state.value;
        if (s == null || s.convId != convId) return;
        // 群通话：先于我们入房的成员不会广播 join 给我们，只会直接发来 offer ——
        // 收到陌生来源的 sdp/ice 时补一个占位成员，宫格才能显示其画面
        if (s.isGroup) {
          final from = sig['from']?.toString() ?? '';
          if (from.isNotEmpty &&
              from != _myId &&
              !participants.value.any((e) => e.id == from)) {
            _addParticipant(CallParticipant(id: from));
          }
        }
        _dispatchMediaSignal(sig);
        break;
    }
  }

  void _onInvite(String convId, Map<String, dynamic> sig, String callType,
      bool isGroupSig, String mid, int seconds) {
    final cur = state.value;
    if (cur != null) {
      final age = DateTime.now().millisecondsSinceEpoch - cur.createdAtMs;
      // 忙线与重复投递都不能代表用户拒接，尤其同账号还有其他设备在响铃。
      if (_accepting ||
          cur.phase == CallPhase.connected ||
          age < _ringTimeoutSec * 1000)
        return;
      _reset();
      _emit(CallEvent(CallAction.cancel, cur.convId));
    }
    _inviteMsgId = mid;
    _startRingTimeout(convId, seconds);
    KeepAliveService.pauseSilentAudio();
    state.value = CallState(
      convId: convId,
      callType: callType,
      peerName: isGroupSig
          ? (sig['groupName']?.toString() ??
              sig['callerName']?.toString() ??
              '')
          : (sig['callerName']?.toString() ?? ''),
      peerAvatar: isGroupSig
          ? (sig['groupAvatar']?.toString() ?? '')
          : (sig['callerAvatar']?.toString() ?? ''),
      phase: CallPhase.incoming,
      isCaller: false,
      isGroup: isGroupSig,
      engine: sig['engine']?.toString() ?? 'trtc',
      callerName: sig['callerName']?.toString() ?? '',
      createdAtMs: DateTime.now().millisecondsSinceEpoch -
          (_ringTimeoutSec - seconds) * 1000,
    );
    if (isGroupSig) {
      _setParticipants([
        CallParticipant(
          id: sig['from']?.toString() ?? '',
          name: sig['callerName']?.toString() ?? '',
          avatar: sig['callerAvatar']?.toString() ?? '',
        )
      ]);
    }
  }

  /// 群通话的 join / leave：更新参与人 + 转发媒体引擎（WebRTC mesh 建连/拆除）
  /// 单聊也转发 join：主叫收到被叫 join 后才向其发 offer（TRTC 收到无影响）
  void _onMemberSignal(String convId, Map<String, dynamic> sig, String action) {
    final s = state.value;
    if (s == null || s.convId != convId) return;
    if (action == 'join') {
      final uid = sig['userId']?.toString() ?? sig['from']?.toString() ?? '';
      if (uid.isEmpty || uid == _myId) return;
      if (s.isGroup) {
        _addParticipant(CallParticipant(
          id: uid,
          name: sig['name']?.toString() ?? '',
          avatar: sig['avatar']?.toString() ?? '',
        ));
      }
      _dispatchMediaSignal(sig);
    } else {
      if (!s.isGroup) return; // leave 只在群通话出现
      final uid = sig['userId']?.toString() ?? sig['from']?.toString() ?? '';
      if (uid.isEmpty) return;
      _removeParticipant(uid);
      _dispatchMediaSignal({'action': 'leave', 'userId': uid, 'from': uid});
      // 只剩自己（或没人）→ 通话结束
      final others = participants.value.where((e) => e.id != _myId).length;
      if (others == 0) {
        _reset();
        _emit(CallEvent(CallAction.hangup, convId));
      }
    }
  }

  // ============================ 发送信令 ============================

  /// 发送信令。服务端成功时返回消息 ID（纯信令也分配 ID），
  /// 主叫用它记住 invite 记录 ID，供结束信令回指。
  Future<String?> _sendSignal({
    required String convId,
    required String action,
    required String callType,
    int duration = 0,
    CancelToken? cancelToken,
    bool silent = false,
    String? callerName, // invite 信令主叫昵称覆盖（startCall 时 state 还没值）
    String? callerAvatar, // invite 信令主叫头像覆盖
    Map<String, dynamic>? extras, // 群通话/WebRTC 扩展字段
  }) async {
    final generation = _generation;
    final inviteId = _inviteMsgId;
    final call = state.value;
    try {
      final token = await ApiClient.instance.readToken();
      if (generation != _generation) return null;
      final r = await ApiClient.instance.dio.post(
        '/api/v1/message/send',
        cancelToken: cancelToken,
        data: {
          'conversationId': convId,
          'type': 7,
          'content': jsonEncode({
            'action': action,
            'callType': callType,
            'roomId': convId,
            'duration': duration,
            'callerName': callerName ?? call?.peerName ?? '',
            'callerAvatar': callerAvatar ?? call?.peerAvatar ?? '',
            'ts': DateTime.now().millisecondsSinceEpoch,
            // 结束信令回指 invite 记录（服务端据此原地改写，不新增第二条记录）
            if (inviteId.isNotEmpty) 'inviteMsgId': inviteId,
            if (extras != null) ...extras,
          }),
          // silent=true 的纯信令（accept/join/sdp/ice/群信令）：
          // 服务端只实时转发，不落库不写未读 —— 否则一次通话会把每条信令
          // 都存成「通话记录」气泡（线上实测：接通一次出现 5 条记录）。
          'silent': silent,
          'clientMsgId':
              'call-$action-${DateTime.now().millisecondsSinceEpoch}',
        },
        options: Options(headers: {'Authorization': 'Bearer $token'}),
      );
      final d = r.data;
      if (d is Map && d['code'] == 0) {
        final data = d['data'];
        if (data is Map) {
          final mid = data['msgId']?.toString() ?? '';
          return mid.isEmpty ? null : mid;
        }
      }
    } catch (_) {
      // 信令发送失败不阻断 UI
    }
    return null;
  }
}
