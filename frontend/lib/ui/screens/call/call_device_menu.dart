// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show MediaDeviceInfo;

import '../../../services/call_control.dart';
import '../../../services/call_media.dart';
import '../../../services/call_service.dart';
import '../../desktop/adaptive_sheet.dart';
import '../../i18n/app_text.dart';

/// 切换设备最多等多久，超过就提示没有成功。
const Duration kDeviceSwitchTimeout = Duration(seconds: 8);

/// 打开 Mac 的设备菜单（方案 5.3），[anchor] 是按钮的位置（全局坐标）。
///
/// 菜单关掉之后才知道切换失败时，用 [onMessage] 提示。
Future<void> showCallDeviceMenu(
  BuildContext context, {
  required CallService service,
  required AppText text,
  required ValueChanged<String> onMessage,
  Offset? anchor,
}) =>
    showAdaptiveSheet<void>(
      context: context,
      anchor: anchor,
      builder: (_) =>
          CallDeviceMenu(service: service, text: text, onMessage: onMessage),
    );

enum _Kind { microphone, speaker, camera }

/// 麦克风、扬声器、摄像头各一组，选中的打勾。通话结束时自己关闭。
class CallDeviceMenu extends StatefulWidget {
  final CallService service;
  final AppText text;
  final ValueChanged<String> onMessage;

  const CallDeviceMenu({
    super.key,
    required this.service,
    required this.text,
    required this.onMessage,
  });

  @override
  State<CallDeviceMenu> createState() => _CallDeviceMenuState();
}

class _CallDeviceMenuState extends State<CallDeviceMenu> {
  late final StreamSubscription<CallStateEvent> _states;

  /// 正在切换的那一行。
  (_Kind, String)? _switching;
  bool _failed = false;

  CallService get _service => widget.service;

  @override
  void initState() {
    super.initState();
    unawaited(_service.watchDevices());
    _states = _service.stateStream.listen((event) {
      if (!mounted) return;
      if (event.state != CallState.ended) return setState(() {});
      final route = ModalRoute.of(context);
      if (route != null && route.isActive) {
        Navigator.of(context).removeRoute(route);
      }
    });
  }

  @override
  void dispose() {
    _states.cancel();
    super.dispose();
  }

  /// 麦克风权限没有决定时，原生切换声音设备会一直卡住界面（方案 9.1.1 第 5 条）。
  /// 对方响铃或接通说明麦克风已经打开过，这时才让换。
  bool get _audioReady =>
      _service.state == CallState.ringing ||
      _service.state == CallState.connected;

  Future<void> _select(_Kind kind, String id) async {
    if (_switching != null) return;
    setState(() {
      _switching = (kind, id);
      _failed = false;
    });
    // 原生在主线程上等设备，先把「正在切换」画出来再调用
    await WidgetsBinding.instance.endOfFrame;
    bool ok;
    try {
      ok = await switch (kind) {
        _Kind.microphone => _service.selectMicrophone(id),
        _Kind.speaker => _service.selectSpeaker(id),
        _Kind.camera => _service.selectCamera(id).then((r) =>
            r == CallCameraResult.ok || r == CallCameraResult.cancelled),
      }
          .timeout(kDeviceSwitchTimeout);
    } catch (_) {
      ok = false;
    }
    if (mounted) {
      setState(() {
        _switching = null;
        _failed = !ok;
      });
    } else if (!ok &&
        _service.state != CallState.idle &&
        _service.state != CallState.ended) {
      widget.onMessage(widget.text.t('call_device_failed'));
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([_service.devices, _service.videoState]),
        builder: (context, _) {
          final d = _service.devices.value;
          final error = Theme.of(context).colorScheme.error;
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_failed)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
                    child: Text(widget.text.t('call_device_failed'),
                        style: TextStyle(fontSize: 12.5, color: error)),
                  ),
                ..._group(_Kind.microphone, 'call_device_microphone',
                    d.microphones, d.microphoneId),
                ..._group(_Kind.speaker, 'call_device_speaker', d.speakers,
                    d.speakerId),
                if (_service.videoState.value.availability !=
                    CallVideoAvailability.unavailable)
                  ..._group(_Kind.camera, 'call_device_camera', d.cameras,
                      d.cameraId),
              ],
            ),
          );
        },
      );

  /// 系统默认那一项原生给的是「default (设备名)」。
  String _label(MediaDeviceInfo d) {
    if (d.deviceId != 'default' && d.label.isNotEmpty) return d.label;
    final name = RegExp(r'^default\s*\((.+)\)$', caseSensitive: false)
        .firstMatch(d.label)
        ?.group(1);
    return name == null
        ? widget.text.t('call_device_default')
        : widget.text
            .t('call_device_default_named')
            .replaceAll('{name}', name);
  }

  List<Widget> _group(_Kind kind, String titleKey,
      List<MediaDeviceInfo> devices, String? selected) {
    final colors = Theme.of(context).colorScheme;
    final text = widget.text;
    final enabled = kind == _Kind.camera || _audioReady;
    // 有的系统把「默认」单独列成一项
    final current = selected ??
        devices
            .where((d) => d.deviceId == 'default')
            .map((d) => d.deviceId)
            .firstOrNull;
    Widget row(String label,
        {required bool checked, bool busy = false, VoidCallback? onTap}) {
      return Semantics(
        selected: checked,
        child: ListTile(
          enabled: onTap != null || checked,
          leading: SizedBox.square(
            dimension: 18,
            child: busy
                ? const CircularProgressIndicator(strokeWidth: 2)
                : checked
                    ? Icon(Icons.check_rounded, color: colors.primary)
                    : null,
          ),
          title: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: busy ? Text(text.t('call_device_switching')) : null,
          onTap: checked ? null : onTap,
        ),
      );
    }

    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
        child: Text(
          text.t(titleKey),
          style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: colors.onSurfaceVariant),
        ),
      ),
      if (devices.isEmpty)
        row(text.t('call_device_none'), checked: false)
      else ...[
        if (current == null)
          row(text.t('call_device_default'), checked: true),
        for (final d in devices)
          row(
            _label(d),
            checked: d.deviceId == current,
            busy: _switching == (kind, d.deviceId),
            onTap: enabled && _switching == null
                ? () => _select(kind, d.deviceId)
                : null,
          ),
      ],
    ];
  }
}

/// 通话中有设备被拔掉时，把它的名字交给 [onLost]。
/// 要先调 [CallService.watchDevices] 才有插拔事件。
class CallDeviceLossWatcher {
  final ValueListenable<CallDevices> devices;
  final ValueChanged<String> onLost;
  List<MediaDeviceInfo> _known;

  CallDeviceLossWatcher(this.devices, this.onLost)
      : _known = _all(devices.value) {
    devices.addListener(_onChanged);
  }

  static List<MediaDeviceInfo> _all(CallDevices d) =>
      [...d.microphones, ...d.speakers, ...d.cameras];

  void _onChanged() {
    final now = _all(devices.value);
    final before = _known;
    _known = now;
    // 通话结束时整个清空，不是拔掉
    if (now.isEmpty) return;
    final ids = {for (final d in now) (d.kind, d.deviceId)};
    // 耳机同时是麦克风和扬声器，只提示一次
    final lost = {
      for (final d in before)
        if (d.deviceId != 'default' &&
            d.label.isNotEmpty &&
            !ids.contains((d.kind, d.deviceId)))
          d.label
    };
    lost.forEach(onLost);
  }

  void dispose() => devices.removeListener(_onChanged);
}
