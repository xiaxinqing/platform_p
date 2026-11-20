import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'pjsip_native_bridge.dart';

class PjsipCallPanel extends StatefulWidget {
  const PjsipCallPanel({super.key, required this.bridge});

  final PjsipNativeBridge bridge;

  @override
  State<PjsipCallPanel> createState() => _PjsipCallPanelState();
}

class _PjsipCallPanelState extends State<PjsipCallPanel> {
  final destinationController = TextEditingController();
  StreamSubscription<PjsipCallEvent>? callSubscription;
  StreamSubscription<PjsipRegistrationEvent>? registrationSubscription;
  Timer? durationTimer;
  Timer? audioLevelTimer;
  final Map<int, List<Timer>> securityRefreshTimers = <int, List<Timer>>{};
  final Set<int> busyCallIds = <int>{};
  final Map<int, DateTime> connectedAt = <int, DateTime>{};
  String operationMessage = '注册账号后可拨打号码';
  bool dialing = false;
  bool audioControlBusy = false;
  bool audioLevelRequestInFlight = false;
  bool microphoneMuted = false;
  bool speakerMuted = false;
  int? audioLevelCallId;
  double microphoneLevel = 0;
  double remoteLevel = 0;
  int? selectedAccountId;

  @override
  void initState() {
    super.initState();
    final onlineAccounts = widget.bridge.currentRegistrations.values
        .where((account) => account.registered)
        .toList();
    selectedAccountId =
        onlineAccounts.isEmpty ? null : onlineAccounts.first.accountId;
    for (final call in widget.bridge.currentCalls.values) {
      if (call.isConnected) connectedAt[call.callId] = DateTime.now();
      _updateSecurityRefresh(call);
    }
    durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && connectedAt.isNotEmpty) setState(() {});
    });
    audioLevelTimer = Timer.periodic(
      const Duration(milliseconds: 100),
      (_) => unawaited(_pollAudioLevels()),
    );
    callSubscription = widget.bridge.callStream.listen((event) {
      if (!mounted) return;
      _updateSecurityRefresh(event);
      setState(() {
        if (event.isConnected) {
          connectedAt.putIfAbsent(event.callId, DateTime.now);
        }
        if (event.state == PjsipCallState.disconnected ||
            event.state == PjsipCallState.idle) {
          connectedAt.remove(event.callId);
        }
        operationMessage =
            event.message.isEmpty ? _stateLabel(event.state) : event.message;
      });
    });
    registrationSubscription = widget.bridge.registrationStream.listen((_) {
      if (!mounted) return;
      final ids = widget.bridge.currentRegistrations.values
          .where((account) => account.registered)
          .map((account) => account.accountId)
          .toList();
      setState(() {
        if (!ids.contains(selectedAccountId)) {
          selectedAccountId = ids.isEmpty ? null : ids.first;
        }
      });
    });
  }

  void _updateSecurityRefresh(PjsipCallEvent call) {
    if (call.state == PjsipCallState.disconnected ||
        call.state == PjsipCallState.idle ||
        call.securityState == PjsipMediaSecurityState.secure ||
        call.securityState == PjsipMediaSecurityState.insecure) {
      _cancelSecurityRefresh(call.callId);
      return;
    }
    final expectsEncryption = call.mediaSecurity == 'dtls' ||
        call.mediaSecurity == 'sdes' ||
        call.mediaSecurity == 'srtp';
    if (call.isConnected &&
        expectsEncryption &&
        (call.securityState == PjsipMediaSecurityState.negotiating ||
            call.securityState == PjsipMediaSecurityState.failed)) {
      _scheduleSecurityRefresh(call.callId);
    }
  }

  void _scheduleSecurityRefresh(int callId) {
    if (securityRefreshTimers.containsKey(callId)) return;
    const delays = <Duration>[
      Duration(seconds: 1),
      Duration(seconds: 3),
      Duration(seconds: 8),
    ];
    securityRefreshTimers[callId] = delays
        .map(
          (delay) => Timer(delay, () async {
            try {
              await widget.bridge.refreshCallSecurity(callId);
            } on PjsipBridgeException {
              return;
            }
          }),
        )
        .toList();
  }

  void _cancelSecurityRefresh(int callId) {
    final timers = securityRefreshTimers.remove(callId);
    if (timers == null) return;
    for (final timer in timers) {
      timer.cancel();
    }
  }

  Future<void> _dial() async {
    final destination = destinationController.text.trim();
    final accountId = selectedAccountId;
    if (destination.isEmpty) {
      setState(() => operationMessage = '请输入号码或 SIP URI');
      return;
    }
    if (accountId == null) {
      setState(() => operationMessage = '请先注册并选择一个外呼账号');
      return;
    }
    setState(() {
      dialing = true;
      operationMessage = '正在发起呼叫';
    });
    try {
      final result = await widget.bridge.makeCall(destination, accountId);
      if (!mounted) return;
      setState(() => operationMessage = result.message);
    } on PjsipBridgeException catch (error) {
      if (!mounted) return;
      setState(() => operationMessage = error.message);
    } finally {
      if (mounted) setState(() => dialing = false);
    }
  }

  Future<void> _control(
    int callId,
    Future<PjsipOperationResult> Function() action,
  ) async {
    setState(() => busyCallIds.add(callId));
    try {
      final result = await action();
      if (!mounted) return;
      setState(() => operationMessage = result.message);
    } on PjsipBridgeException catch (error) {
      if (!mounted) return;
      setState(() => operationMessage = error.message);
    } finally {
      if (mounted) setState(() => busyCallIds.remove(callId));
    }
  }

  Future<void> _setMicrophoneMuted(bool muted) async {
    setState(() => audioControlBusy = true);
    try {
      final result = await widget.bridge.setMicrophoneMuted(muted);
      if (!mounted) return;
      setState(() {
        microphoneMuted = muted;
        if (muted) microphoneLevel = 0;
        operationMessage = result.message;
      });
    } on PjsipBridgeException catch (error) {
      if (mounted) setState(() => operationMessage = error.message);
    } finally {
      if (mounted) setState(() => audioControlBusy = false);
    }
  }

  Future<void> _setSpeakerMuted(bool muted) async {
    setState(() => audioControlBusy = true);
    try {
      final result = await widget.bridge.setSpeakerMuted(muted);
      if (!mounted) return;
      setState(() {
        speakerMuted = muted;
        if (muted) remoteLevel = 0;
        operationMessage = result.message;
      });
    } on PjsipBridgeException catch (error) {
      if (mounted) setState(() => operationMessage = error.message);
    } finally {
      if (mounted) setState(() => audioControlBusy = false);
    }
  }

  Future<void> _sendDtmf(int callId, String digit) async {
    try {
      final result = await widget.bridge.sendDtmf(callId, digit);
      if (mounted) setState(() => operationMessage = result.message);
    } on PjsipBridgeException catch (error) {
      if (mounted) setState(() => operationMessage = error.message);
    }
  }

  Future<void> _pollAudioLevels() async {
    if (!mounted || audioLevelRequestInFlight) return;
    final activeCalls = widget.bridge.currentCalls.values
        .where((call) => call.isConnected && !call.isOnHold)
        .toList()
      ..sort((a, b) => a.callId.compareTo(b.callId));
    if (activeCalls.isEmpty) {
      if (audioLevelCallId != null ||
          microphoneLevel != 0 ||
          remoteLevel != 0) {
        setState(() {
          audioLevelCallId = null;
          microphoneLevel = 0;
          remoteLevel = 0;
        });
      }
      return;
    }

    final call = activeCalls.first;
    audioLevelRequestInFlight = true;
    try {
      final levels = await widget.bridge.getAudioLevels(call.callId);
      if (!mounted) return;
      final microphoneTarget = levels.success && !microphoneMuted
          ? levels.microphoneLevel / 255.0
          : 0.0;
      final remoteTarget = levels.success && !speakerMuted
          ? levels.remoteLevel / 255.0
          : 0.0;
      setState(() {
        if (audioLevelCallId != call.callId) {
          microphoneLevel = 0;
          remoteLevel = 0;
        }
        audioLevelCallId = call.callId;
        microphoneLevel = _smoothLevel(microphoneLevel, microphoneTarget);
        remoteLevel = _smoothLevel(remoteLevel, remoteTarget);
      });
    } on PjsipBridgeException {
      if (mounted && audioLevelCallId == call.callId) {
        setState(() {
          microphoneLevel = _smoothLevel(microphoneLevel, 0);
          remoteLevel = _smoothLevel(remoteLevel, 0);
        });
      }
    } finally {
      audioLevelRequestInFlight = false;
    }
  }

  double _smoothLevel(double current, double target) {
    final factor = target > current ? 0.55 : 0.25;
    return current + (target - current) * factor;
  }

  void _showDtmfPad(PjsipCallEvent call) {
    showDialog<void>(
      context: context,
      builder: (context) => _DtmfPad(
        remoteUri: call.remoteUri,
        onDigit: (digit) => _sendDtmf(call.callId, digit),
      ),
    );
  }

  Future<void> _showBlindTransfer(PjsipCallEvent call) async {
    final destination = await showDialog<String>(
      context: context,
      builder: (context) => _BlindTransferDialog(remoteUri: call.remoteUri),
    );
    if (!mounted || destination == null) return;
    await _control(
      call.callId,
      () => widget.bridge.transferCall(call.callId, destination),
    );
  }

  void _showCallSettings() {
    showDialog<void>(
      context: context,
      builder: (context) => _CallSettingsDialog(bridge: widget.bridge),
    );
  }

  @override
  void dispose() {
    durationTimer?.cancel();
    audioLevelTimer?.cancel();
    for (final timers in securityRefreshTimers.values) {
      for (final timer in timers) {
        timer.cancel();
      }
    }
    securityRefreshTimers.clear();
    callSubscription?.cancel();
    registrationSubscription?.cancel();
    destinationController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final onlineAccounts = widget.bridge.currentRegistrations.values
        .where((account) => account.registered)
        .toList()
      ..sort((a, b) => a.accountId.compareTo(b.accountId));
    final calls = widget.bridge.currentCalls.values.toList()
      ..sort((a, b) => a.callId.compareTo(b.callId));
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(Icons.call, size: 18, color: Color(0xff006d5b)),
                const SizedBox(width: 8),
                const Text(
                  '语音通话',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    operationMessage,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Text('${calls.length} / 4 路'),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: '通话设定',
                  onPressed: _showCallSettings,
                  icon: const Icon(Icons.tune, size: 19),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                SizedBox(
                  width: 220,
                  child: DropdownButtonFormField<int>(
                    key: ValueKey<int?>(selectedAccountId),
                    isExpanded: true,
                    initialValue: onlineAccounts.any(
                            (item) => item.accountId == selectedAccountId)
                        ? selectedAccountId
                        : null,
                    decoration: const InputDecoration(
                      labelText: '外呼账号',
                      border: OutlineInputBorder(),
                    ),
                    items: onlineAccounts
                        .map(
                          (account) => DropdownMenuItem<int>(
                            value: account.accountId,
                            child: Text(
                              account.accountUri.isEmpty
                                  ? 'Account ${account.accountId}'
                                  : account.accountUri,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: dialing
                        ? null
                        : (value) => setState(() => selectedAccountId = value),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: destinationController,
                    enabled: !dialing && calls.length < 4,
                    onSubmitted: (_) => unawaited(_dial()),
                    decoration: const InputDecoration(
                      labelText: '号码或 SIP URI',
                      hintText: '例如 1001',
                      border: OutlineInputBorder(),
                      prefixIcon: Icon(Icons.dialpad),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton.icon(
                  onPressed: dialing || calls.length >= 4 ? null : _dial,
                  icon: const Icon(Icons.call),
                  label: const Text('呼叫'),
                ),
                if (dialing) ...[
                  const SizedBox(width: 12),
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ],
              ],
            ),
            if (calls.isEmpty) ...[
              const SizedBox(height: 12),
              const Text(
                '当前没有通话。新来电和外呼会显示为独立卡片。',
                style: TextStyle(color: Color(0xff52635f)),
              ),
            ] else ...[
              const Divider(height: 24),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: calls.map(_buildCallCard).toList(),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildCallCard(PjsipCallEvent call) {
    final incoming = call.canAnswer;
    final busy = busyCallIds.contains(call.callId);
    final color = call.isConnected
        ? call.isOnHold
            ? const Color(0xff9a6700)
            : const Color(0xff007a5e)
        : incoming
            ? const Color(0xffb54708)
            : const Color(0xff315c70);
    return Container(
      width: 365,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.07),
        border: Border.all(color: color.withValues(alpha: 0.35)),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                call.incoming ? Icons.call_received : Icons.call_made,
                size: 18,
                color: color,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  call.remoteUri,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              Text('#${call.callId}'),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  '${_stateLabel(call.state)} · 账号 ${call.accountId}'
                  '${call.isOnHold ? ' · 保持中' : ''}'
                  '${call.isConnected ? ' · ${_duration(call.callId)}' : ''}',
                  style: TextStyle(color: color),
                ),
              ),
              const SizedBox(width: 8),
              _CallSecurityBadge(call: call),
            ],
          ),
          if (call.isConnected && !call.isOnHold) ...[
            const SizedBox(height: 10),
            _AudioLevelBar(
              label: '麦克风',
              icon: microphoneMuted ? Icons.mic_off : Icons.mic,
              level: audioLevelCallId == call.callId ? microphoneLevel : 0,
              muted: microphoneMuted,
              color: const Color(0xff00856a),
            ),
            const SizedBox(height: 7),
            _AudioLevelBar(
              label: '远端声音',
              icon: speakerMuted ? Icons.volume_off : Icons.graphic_eq,
              level: audioLevelCallId == call.callId ? remoteLevel : 0,
              muted: speakerMuted,
              color: const Color(0xff315c70),
            ),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (incoming)
                FilledButton.icon(
                  onPressed: busy
                      ? null
                      : () => unawaited(
                            _control(
                              call.callId,
                              () => widget.bridge.answerCall(call.callId),
                            ),
                          ),
                  icon: const Icon(Icons.call),
                  label: const Text('接听'),
                ),
              if (incoming)
                OutlinedButton(
                  onPressed: busy
                      ? null
                      : () => unawaited(
                            _control(
                              call.callId,
                              () => widget.bridge.rejectCall(call.callId),
                            ),
                          ),
                  child: const Text('拒接'),
                ),
              if (call.isConnected && !call.isOnHold)
                OutlinedButton.icon(
                  onPressed: busy
                      ? null
                      : () => unawaited(
                            _control(
                              call.callId,
                              () => widget.bridge.holdCall(call.callId),
                            ),
                          ),
                  icon: const Icon(Icons.pause),
                  label: const Text('保持'),
                ),
              if (call.isConnected && !call.isOnHold)
                OutlinedButton.icon(
                  onPressed: audioControlBusy
                      ? null
                      : () => unawaited(
                            _setMicrophoneMuted(!microphoneMuted),
                          ),
                  icon: Icon(microphoneMuted ? Icons.mic_off : Icons.mic),
                  label: Text(microphoneMuted ? '取消静音' : '麦克风静音'),
                ),
              if (call.isConnected && !call.isOnHold)
                OutlinedButton.icon(
                  onPressed: audioControlBusy
                      ? null
                      : () => unawaited(_setSpeakerMuted(!speakerMuted)),
                  icon: Icon(
                    speakerMuted ? Icons.volume_off : Icons.volume_up,
                  ),
                  label: Text(speakerMuted ? '恢复声音' : '不听对方'),
                ),
              if (call.isConnected && !call.isOnHold)
                OutlinedButton.icon(
                  onPressed: busy ? null : () => _showDtmfPad(call),
                  icon: const Icon(Icons.dialpad),
                  label: const Text('拨号键盘'),
                ),
              if (call.isConnected)
                OutlinedButton.icon(
                  onPressed: busy
                      ? null
                      : () => unawaited(_showBlindTransfer(call)),
                  icon: const Icon(Icons.phone_forwarded),
                  label: const Text('转接'),
                ),
              if (call.isConnected && call.isOnHold)
                FilledButton.tonalIcon(
                  onPressed: busy
                      ? null
                      : () => unawaited(
                            _control(
                              call.callId,
                              () => widget.bridge.resumeCall(call.callId),
                            ),
                          ),
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('恢复'),
                ),
              if (!incoming)
                FilledButton.tonalIcon(
                  onPressed: busy
                      ? null
                      : () => unawaited(
                            _control(
                              call.callId,
                              () => widget.bridge.hangupCall(call.callId),
                            ),
                          ),
                  icon: const Icon(Icons.call_end),
                  label: const Text('挂断'),
                ),
              if (busy)
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
            ],
          ),
        ],
      ),
    );
  }

  String _stateLabel(PjsipCallState state) {
    switch (state) {
      case PjsipCallState.calling:
        return '正在呼叫';
      case PjsipCallState.incoming:
        return '收到来电';
      case PjsipCallState.early:
        return '振铃中';
      case PjsipCallState.connecting:
        return '正在连接';
      case PjsipCallState.confirmed:
        return '通话中';
      case PjsipCallState.disconnected:
        return '通话已结束';
      case PjsipCallState.idle:
        return '空闲';
      case PjsipCallState.unknown:
        return '未知状态';
    }
  }

  String _duration(int callId) {
    final startedAt = connectedAt[callId];
    if (startedAt == null) return '00:00';
    final elapsed = DateTime.now().difference(startedAt);
    final hours = elapsed.inHours;
    final minutes = elapsed.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = elapsed.inSeconds.remainder(60).toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
  }
}

class _CallSecurityBadge extends StatelessWidget {
  const _CallSecurityBadge({required this.call});

  final PjsipCallEvent call;

  @override
  Widget build(BuildContext context) {
    late final IconData icon;
    late final Color color;
    late final String label;
    switch (call.securityState) {
      case PjsipMediaSecurityState.secure:
        icon = Icons.lock;
        color = const Color(0xff007a5e);
        label = switch (call.mediaSecurity) {
          'dtls' => 'DTLS-SRTP',
          'sdes' => 'SDES-SRTP',
          _ => 'SRTP',
        };
      case PjsipMediaSecurityState.negotiating:
        icon = Icons.lock_outline;
        color = const Color(0xff9a6700);
        label = '加密协商中';
      case PjsipMediaSecurityState.failed:
        icon = Icons.lock_open;
        color = const Color(0xffb42318);
        label = '加密失败';
      case PjsipMediaSecurityState.insecure:
        icon = Icons.lock_open;
        color = const Color(0xff52635f);
        label = '普通 RTP';
      case PjsipMediaSecurityState.unknown:
        icon = Icons.lock_outline;
        color = const Color(0xff52635f);
        label = '检测中';
    }
    final signaling = call.signalingTransport.isEmpty
        ? '未知'
        : call.signalingTransport.toUpperCase();
    final suite = call.cryptoSuite.isEmpty
        ? ''
        : '\n加密套件：${call.cryptoSuite}';
    return Tooltip(
      message: '信令：$signaling\n媒体：$label$suite',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.09),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color.withValues(alpha: 0.32)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: color),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                color: color,
                fontSize: 11,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AudioLevelBar extends StatefulWidget {
  const _AudioLevelBar({
    required this.label,
    required this.icon,
    required this.level,
    required this.muted,
    required this.color,
  });

  final String label;
  final IconData icon;
  final double level;
  final bool muted;
  final Color color;

  @override
  State<_AudioLevelBar> createState() => _AudioLevelBarState();
}

class _AudioLevelBarState extends State<_AudioLevelBar> {
  static const noiseFloor = 0.075;
  static const visualPower = 0.72;
  static const visibleFloor = 0.08;
  static const riseDuration = Duration(milliseconds: 70);
  static const fallDuration = Duration(milliseconds: 320);

  double previousTarget = 0;
  double peakTarget = 0;
  Duration animationDuration = riseDuration;

  double _displayValue() {
    if (widget.muted) return 0;
    final raw = widget.level.clamp(0.0, 1.0).toDouble();
    if (raw <= noiseFloor) return 0;
    final gated = ((raw - noiseFloor) / (1 - noiseFloor))
        .clamp(0.0, 1.0)
        .toDouble();
    final value = math
        .pow(gated, visualPower)
        .toDouble()
        .clamp(0.0, 1.0)
        .toDouble();
    return value < visibleFloor ? 0 : value;
  }

  @override
  void didUpdateWidget(_AudioLevelBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final target = _displayValue();
    animationDuration =
        target >= previousTarget ? riseDuration : fallDuration;
    peakTarget = target >= peakTarget
        ? target
        : math.max(target, peakTarget - 0.045);
    previousTarget = target;
  }

  @override
  Widget build(BuildContext context) {
    final target = _displayValue();
    final effectiveColor =
        widget.muted ? const Color(0xff87938f) : widget.color;
    return Row(
      children: [
        Icon(widget.icon, size: 17, color: effectiveColor),
        const SizedBox(width: 8),
        SizedBox(
          width: 70,
          child: Text(
            widget.label,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
          ),
        ),
        Expanded(
          child: TweenAnimationBuilder<double>(
            tween: Tween<double>(begin: 0, end: target),
            duration: animationDuration,
            curve: Curves.easeOutCubic,
            builder: (context, animatedValue, _) => _SegmentedLevelMeter(
              value: animatedValue,
              peakValue: peakTarget,
              color: effectiveColor,
              muted: widget.muted,
              label: widget.label,
            ),
          ),
        ),
      ],
    );
  }
}

class _SegmentedLevelMeter extends StatelessWidget {
  const _SegmentedLevelMeter({
    required this.value,
    required this.peakValue,
    required this.color,
    required this.muted,
    required this.label,
  });

  final double value;
  final double peakValue;
  final Color color;
  final bool muted;
  final String label;

  @override
  Widget build(BuildContext context) {
    const segmentCount = 26;
    const gap = 2.5;
    final activeValue = muted ? 0.0 : value.clamp(0.0, 1.0).toDouble();
    final activePeak = muted ? 0.0 : peakValue.clamp(0.0, 1.0).toDouble();
    final litSegments = activeValue <= 0
        ? 0
        : (activeValue * segmentCount).floor().clamp(1, segmentCount).toInt();
    final peakSegment = activePeak <= 0
        ? -1
        : ((activePeak * segmentCount).ceil() - 1)
            .clamp(0, segmentCount - 1)
            .toInt();
    final trackColor = Color.lerp(
      Theme.of(context).colorScheme.surface,
      const Color(0xff6f7d79),
      0.24,
    )!;

    return Tooltip(
      message: muted
          ? '$label：已静音'
          : '$label：当前 ${(activeValue * 100).round()}%，峰值 ${(activePeak * 100).round()}%',
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = math
              .max(
                3.0,
                (constraints.maxWidth - gap * (segmentCount - 1)) /
                    segmentCount,
              )
              .clamp(3.0, 9.0)
              .toDouble();
          return Align(
            alignment: Alignment.centerLeft,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var index = 0; index < segmentCount; index++) ...[
                  _LevelSegment(
                    active: index < litSegments,
                    peak: index == peakSegment && activePeak > 0.12,
                    color: color,
                    trackColor: trackColor,
                    width: width,
                  ),
                  if (index != segmentCount - 1)
                    const SizedBox(width: gap),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}

class _LevelSegment extends StatelessWidget {
  const _LevelSegment({
    required this.active,
    required this.peak,
    required this.color,
    required this.trackColor,
    required this.width,
  });

  final bool active;
  final bool peak;
  final Color color;
  final Color trackColor;
  final double width;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: active
          ? const Duration(milliseconds: 70)
          : const Duration(milliseconds: 190),
      curve: Curves.easeOutCubic,
      width: width,
      height: 9,
      decoration: BoxDecoration(
        color: active
            ? color.withValues(alpha: peak ? 1 : 0.82)
            : trackColor,
        borderRadius: BorderRadius.circular(2),
        boxShadow: peak
            ? [
                BoxShadow(
                  color: color.withValues(alpha: 0.16),
                  blurRadius: 5,
                  spreadRadius: 0.5,
                ),
              ]
            : null,
      ),
    );
  }
}

class _LocalRecordingFile {
  const _LocalRecordingFile({
    required this.file,
    required this.modified,
    required this.size,
    required this.duration,
  });

  final File file;
  final DateTime modified;
  final int size;
  final Duration duration;

  String get name => file.path.split(Platform.pathSeparator).last;
}

class _LocalRecordingsDialog extends StatefulWidget {
  const _LocalRecordingsDialog({required this.bridge});

  final PjsipNativeBridge bridge;

  @override
  State<_LocalRecordingsDialog> createState() =>
      _LocalRecordingsDialogState();
}

class _LocalRecordingsDialogState extends State<_LocalRecordingsDialog> {
  final List<_LocalRecordingFile> recordings = <_LocalRecordingFile>[];
  StreamSubscription<PjsipCallEvent>? callSubscription;
  Timer? playbackTimer;
  String directory = '';
  String? playingPath;
  String? message;
  bool loading = true;

  bool get hasActiveCall =>
      widget.bridge.currentCalls.values.any((call) => call.isActive);

  @override
  void initState() {
    super.initState();
    callSubscription = widget.bridge.callStream.listen((_) {
      if (!mounted) return;
      if (hasActiveCall && playingPath != null) {
        unawaited(_stopPlayback());
      } else {
        setState(() {});
      }
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    playbackTimer?.cancel();
    callSubscription?.cancel();
    if (playingPath != null) {
      unawaited(widget.bridge.stopRecordingPlayback());
    }
    super.dispose();
  }

  Future<void> _load() async {
    if (mounted) setState(() => loading = true);
    try {
      directory = await widget.bridge.ensureRecordingDirectory();
      final found = <_LocalRecordingFile>[];
      await for (final entity in Directory(directory).list()) {
        if (entity is! File || !entity.path.toLowerCase().endsWith('.wav')) {
          continue;
        }
        try {
          final stat = await entity.stat();
          found.add(
            _LocalRecordingFile(
              file: entity,
              modified: stat.modified,
              size: stat.size,
              duration: await _readWavDuration(entity),
            ),
          );
        } on FileSystemException {
          continue;
        }
      }
      found.sort((a, b) => b.modified.compareTo(a.modified));
      if (!mounted) return;
      setState(() {
        recordings
          ..clear()
          ..addAll(found);
        loading = false;
        message = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        loading = false;
        message = '读取录音目录失败: $error';
      });
    }
  }

  Future<Duration> _readWavDuration(File file) async {
    final handle = await file.open();
    try {
      final bytes = await handle.read(44);
      if (bytes.length < 44) return Duration.zero;
      final data = ByteData.sublistView(Uint8List.fromList(bytes));
      final byteRate = data.getUint32(28, Endian.little);
      final dataSize = data.getUint32(40, Endian.little);
      if (byteRate == 0) return Duration.zero;
      return Duration(milliseconds: (dataSize * 1000 / byteRate).round());
    } finally {
      await handle.close();
    }
  }

  Future<void> _togglePlayback(_LocalRecordingFile recording) async {
    if (playingPath == recording.file.path) {
      await _stopPlayback();
      return;
    }
    if (hasActiveCall) {
      setState(() => message = '通话期间不能播放本地录音');
      return;
    }
    await _stopPlayback();
    try {
      final result = await widget.bridge.playRecording(recording.file.path);
      if (!mounted) return;
      setState(() {
        playingPath = result.success ? recording.file.path : null;
        message = result.message;
      });
      if (result.success && recording.duration > Duration.zero) {
        playbackTimer = Timer(
          recording.duration + const Duration(milliseconds: 300),
          () => unawaited(_stopPlayback()),
        );
      }
    } on PjsipBridgeException catch (error) {
      if (mounted) setState(() => message = error.message);
    }
  }

  Future<void> _stopPlayback() async {
    playbackTimer?.cancel();
    playbackTimer = null;
    if (playingPath == null) return;
    try {
      await widget.bridge.stopRecordingPlayback();
    } on PjsipBridgeException {
      // The native player may already have stopped for a new call.
    }
    if (mounted) setState(() => playingPath = null);
  }

  Future<void> _delete(_LocalRecordingFile recording) async {
    if (hasActiveCall) {
      setState(() => message = '通话期间不能删除录音文件');
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除录音'),
        content: Text('确定删除 ${recording.name}？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    if (playingPath == recording.file.path) await _stopPlayback();
    try {
      await recording.file.delete();
      await _load();
    } on FileSystemException catch (error) {
      if (mounted) setState(() => message = '删除失败: $error');
    }
  }

  Future<void> _openDirectory() async {
    try {
      if (Platform.isMacOS) {
        await Process.start('open', <String>[directory],
            mode: ProcessStartMode.detached);
      } else if (Platform.isWindows) {
        await Process.start('explorer.exe', <String>[directory],
            mode: ProcessStartMode.detached);
      } else {
        await Process.start('xdg-open', <String>[directory],
            mode: ProcessStartMode.detached);
      }
    } catch (error) {
      if (mounted) setState(() => message = '打开文件夹失败: $error');
    }
  }

  String _date(DateTime value) =>
      '${value.year}-${value.month.toString().padLeft(2, '0')}-'
      '${value.day.toString().padLeft(2, '0')} '
      '${value.hour.toString().padLeft(2, '0')}:'
      '${value.minute.toString().padLeft(2, '0')}';

  String _duration(Duration value) {
    final minutes = value.inMinutes.toString().padLeft(2, '0');
    final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  String _size(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.library_music, size: 21),
          SizedBox(width: 9),
          Text('本地录音'),
        ],
      ),
      content: SizedBox(
        width: 700,
        height: 460,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    directory.isEmpty ? '正在读取录音目录' : directory,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xff687773),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '打开文件夹',
                  onPressed: directory.isEmpty ? null : _openDirectory,
                  icon: const Icon(Icons.folder_open),
                ),
                IconButton(
                  tooltip: '刷新',
                  onPressed: loading ? null : () => unawaited(_load()),
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
            if (hasActiveCall)
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text(
                  '通话进行中：可以查看列表，但暂时不能播放或删除。',
                  style: TextStyle(color: Color(0xff9a6700)),
                ),
              ),
            if (message != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  message!,
                  style: const TextStyle(color: Color(0xff52635f)),
                ),
              ),
            Expanded(
              child: loading
                  ? const Center(child: CircularProgressIndicator())
                  : recordings.isEmpty
                      ? const Center(child: Text('还没有本地录音'))
                      : ListView.separated(
                          itemCount: recordings.length,
                          separatorBuilder: (_, __) => const Divider(height: 1),
                          itemBuilder: (context, index) {
                            final recording = recordings[index];
                            final playing =
                                playingPath == recording.file.path;
                            return ListTile(
                              leading: IconButton(
                                tooltip: playing ? '停止' : '播放',
                                onPressed: hasActiveCall
                                    ? null
                                    : () => unawaited(
                                          _togglePlayback(recording),
                                        ),
                                icon: Icon(
                                  playing
                                      ? Icons.stop_circle
                                      : Icons.play_circle,
                                ),
                              ),
                              title: Text(
                                recording.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                '${_date(recording.modified)}  ·  '
                                '${_duration(recording.duration)}  ·  '
                                '${_size(recording.size)}',
                              ),
                              trailing: IconButton(
                                tooltip: '删除',
                                onPressed: hasActiveCall
                                    ? null
                                    : () => unawaited(_delete(recording)),
                                icon: const Icon(Icons.delete_outline),
                              ),
                            );
                          },
                        ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

class _CallSettingsDialog extends StatefulWidget {
  const _CallSettingsDialog({required this.bridge});

  final PjsipNativeBridge bridge;

  @override
  State<_CallSettingsDialog> createState() => _CallSettingsDialogState();
}

class _CallSettingsDialogState extends State<_CallSettingsDialog> {
  late bool autoHoldOnIncoming;
  late bool localCallRecordingEnabled;
  StreamSubscription<PjsipAudioDeviceState>? audioDeviceSubscription;
  PjsipAudioDeviceState? audioDevice;
  bool loading = true;
  bool saving = false;
  String? message;

  @override
  void initState() {
    super.initState();
    autoHoldOnIncoming = widget.bridge.autoHoldOnIncoming;
    localCallRecordingEnabled = widget.bridge.localCallRecordingEnabled;
    audioDevice = widget.bridge.currentAudioDevice;
    audioDeviceSubscription = widget.bridge.audioDeviceStream.listen((event) {
      if (mounted) setState(() => audioDevice = event);
    });
    unawaited(_loadSetting());
  }

  @override
  void dispose() {
    audioDeviceSubscription?.cancel();
    super.dispose();
  }

  Future<void> _loadSetting() async {
    await widget.bridge.settingsReady;
    if (!mounted) return;
    setState(() {
      autoHoldOnIncoming = widget.bridge.autoHoldOnIncoming;
      localCallRecordingEnabled = widget.bridge.localCallRecordingEnabled;
      loading = false;
    });
  }

  Future<void> _changeAutoHold(bool enabled) async {
    setState(() {
      saving = true;
      message = null;
    });
    try {
      final result = await widget.bridge.setAutoHoldOnIncoming(enabled);
      if (!mounted) return;
      setState(() {
        if (result.success) autoHoldOnIncoming = enabled;
        message = result.message;
      });
    } on PjsipBridgeException catch (error) {
      if (mounted) setState(() => message = error.message);
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Future<void> _changeLocalRecording(bool enabled) async {
    setState(() {
      saving = true;
      message = null;
    });
    try {
      final result =
          await widget.bridge.setLocalCallRecordingEnabled(enabled);
      if (!mounted) return;
      setState(() {
        if (result.success) localCallRecordingEnabled = enabled;
        message = result.message;
      });
    } on PjsipBridgeException catch (error) {
      if (mounted) setState(() => message = error.message);
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  void _showLocalRecordings() {
    showDialog<void>(
      context: context,
      builder: (context) => _LocalRecordingsDialog(bridge: widget.bridge),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.tune, size: 21),
          SizedBox(width: 9),
          Text('通话设定'),
        ],
      ),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Material(
              color: const Color(0xffedf4f1),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: const BorderSide(color: Color(0xffc8d9d3)),
              ),
              clipBehavior: Clip.antiAlias,
              child: SwitchListTile(
                value: autoHoldOnIncoming,
                onChanged: saving || loading
                    ? null
                    : (value) => unawaited(_changeAutoHold(value)),
                secondary: const Icon(Icons.call_received),
                title: const Text(
                  '接听新来电时自动保持当前通话',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                subtitle: Text(
                  autoHoldOnIncoming
                      ? '已开启。接听新来电前，会向其他已接通线路发送 SIP Hold。'
                      : '已关闭。不会自动发送 SIP Hold，多路音频可能同时接入，请按需手动保持线路。',
                ),
              ),
            ),
            const SizedBox(height: 12),
            Material(
              color: const Color(0xffedf4f1),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: const BorderSide(color: Color(0xffc8d9d3)),
              ),
              clipBehavior: Clip.antiAlias,
              child: SwitchListTile(
                value: localCallRecordingEnabled,
                onChanged: saving || loading
                    ? null
                    : (value) => unawaited(_changeLocalRecording(value)),
                secondary: const Icon(Icons.fiber_manual_record),
                title: const Text(
                  '自动保存本地通话录音',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                subtitle: Text(
                  localCallRecordingEnabled
                      ? '已开启。通话接通后自动录制双方声音。\n${widget.bridge.recordingDirectory}'
                      : '已关闭。通话不会在本机生成录音文件。',
                ),
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _showLocalRecordings,
              icon: const Icon(Icons.library_music),
              label: const Text('管理本地录音'),
            ),
            const SizedBox(height: 12),
            _buildAudioDeviceCard(),
            if (saving || loading) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(minHeight: 2),
            ],
            if (message != null) ...[
              const SizedBox(height: 12),
              Text(message!, style: const TextStyle(color: Color(0xff52635f))),
            ],
            const SizedBox(height: 12),
            const Text(
              '当前不会在活动通话结束后自动恢复被保持的线路。',
              style: TextStyle(fontSize: 12, color: Color(0xff687773)),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: saving || loading
              ? null
              : () => Navigator.of(context).pop(),
          child: const Text('完成'),
        ),
      ],
    );
  }

  Widget _buildAudioDeviceCard() {
    final device = audioDevice;
    final switching = device?.status == PjsipAudioDeviceStatus.switching;
    final failed = device?.status == PjsipAudioDeviceStatus.error;
    final accent = failed
        ? const Color(0xffb54708)
        : switching
            ? const Color(0xff315c70)
            : const Color(0xff007a5e);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: accent.withValues(alpha: 0.25)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.headphones, size: 19, color: accent),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    '音频设备',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
                const Text(
                  '跟随系统',
                  style: TextStyle(fontSize: 12, color: Color(0xff52635f)),
                ),
              ],
            ),
            const SizedBox(height: 12),
            _AudioDeviceRow(
              icon: Icons.mic,
              label: '输入设备',
              value: device?.captureDevice ?? '等待音频引擎初始化',
            ),
            const SizedBox(height: 9),
            _AudioDeviceRow(
              icon: Icons.volume_up,
              label: '输出设备',
              value: device?.playbackDevice ?? '等待音频引擎初始化',
            ),
            if (device != null && device.message.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text(
                device.message,
                style: TextStyle(fontSize: 12, color: accent),
              ),
            ],
            if (switching) ...[
              const SizedBox(height: 10),
              const LinearProgressIndicator(minHeight: 2),
            ],
          ],
        ),
      ),
    );
  }
}

class _AudioDeviceRow extends StatelessWidget {
  const _AudioDeviceRow({
    required this.icon,
    required this.label,
    required this.value,
  });

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 17, color: const Color(0xff52635f)),
        const SizedBox(width: 8),
        SizedBox(
          width: 68,
          child: Text(label, style: const TextStyle(fontSize: 12)),
        ),
        Expanded(
          child: Text(
            value,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }
}

class _BlindTransferDialog extends StatefulWidget {
  const _BlindTransferDialog({required this.remoteUri});

  final String remoteUri;

  @override
  State<_BlindTransferDialog> createState() =>
      _BlindTransferDialogState();
}

class _BlindTransferDialogState extends State<_BlindTransferDialog> {
  final destinationController = TextEditingController();
  String? errorText;

  void _submit() {
    final destination = destinationController.text.trim();
    if (destination.isEmpty) {
      setState(() => errorText = '请输入转接号码');
      return;
    }
    Navigator.of(context).pop(destination);
  }

  @override
  void dispose() {
    destinationController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.phone_forwarded, size: 21),
          SizedBox(width: 9),
          Text('盲转通话'),
        ],
      ),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.remoteUri,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Color(0xff52635f)),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: destinationController,
              autofocus: true,
              textInputAction: TextInputAction.done,
              decoration: InputDecoration(
                labelText: '转接号码或 SIP URI',
                hintText: '例如 6522',
                errorText: errorText,
                prefixIcon: const Icon(Icons.dialpad),
              ),
              onChanged: (_) {
                if (errorText != null) setState(() => errorText = null);
              },
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 12),
            const Text(
              '提交后将直接发送转接请求，不会先呼叫目标号码。',
              style: TextStyle(fontSize: 12, color: Color(0xff6b7572)),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton.icon(
          onPressed: _submit,
          icon: const Icon(Icons.phone_forwarded),
          label: const Text('确认转接'),
        ),
      ],
    );
  }
}

class _DtmfPad extends StatefulWidget {
  const _DtmfPad({required this.remoteUri, required this.onDigit});

  final String remoteUri;
  final Future<void> Function(String digit) onDigit;

  @override
  State<_DtmfPad> createState() => _DtmfPadState();
}

class _DtmfPadState extends State<_DtmfPad> {
  String enteredDigits = '';

  @override
  Widget build(BuildContext context) {
    const digits = <String>['1', '2', '3', '4', '5', '6', '7', '8', '9', '*', '0', '#'];
    return AlertDialog(
      title: const Text('DTMF 拨号键盘'),
      content: SizedBox(
        width: 280,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.remoteUri, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 10),
            Container(
              height: 44,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: const Color(0xffedf4f1),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                enteredDigits.isEmpty ? '按键将直接发送' : enteredDigits,
                style: const TextStyle(fontSize: 20, letterSpacing: 4),
              ),
            ),
            const SizedBox(height: 12),
            GridView.count(
              crossAxisCount: 3,
              shrinkWrap: true,
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
              childAspectRatio: 1.55,
              physics: const NeverScrollableScrollPhysics(),
              children: digits.map((digit) {
                return FilledButton.tonal(
                  onPressed: () {
                    setState(() => enteredDigits += digit);
                    unawaited(widget.onDigit(digit));
                  },
                  child: Text(digit, style: const TextStyle(fontSize: 22)),
                );
              }).toList(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
