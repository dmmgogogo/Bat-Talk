import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../platform/desktop_caps.dart';
import '../../../services/device_service.dart';
import '../../../services/pairing/pairing_codec.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../auth/key_gate_screen.dart';
import 'pairing_authorize_screen.dart';

/// 设备列表用到的接口，测试里换成假实现。
class DeviceListApi {
  const DeviceListApi();

  Future<List<LoginDevice>> list() => DeviceService().getLoginDevices();
  Future<void> remove(String deviceId) =>
      DeviceService().removeDevice(deviceId);
}

/// 「设置 → 所有设备」（规格 2.3）。
class DeviceListScreen extends ConsumerStatefulWidget {
  const DeviceListScreen(
      {super.key, @visibleForTesting this.api = const DeviceListApi()});

  final DeviceListApi api;

  @override
  ConsumerState<DeviceListScreen> createState() => _DeviceListScreenState();
}

class _DeviceListScreenState extends ConsumerState<DeviceListScreen> {
  List<LoginDevice>? _devices;
  bool _loadFailed = false;

  /// 正在下线的设备号。
  String? _removing;

  /// 只采用最后一次加载的结果。
  int _loadId = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final id = ++_loadId;
    List<LoginDevice>? devices;
    try {
      devices = await widget.api.list();
    } catch (_) {
      // 下面显示加载失败，已有的列表留着
    }
    if (!mounted || id != _loadId) return;
    setState(() {
      _loadFailed = devices == null;
      _devices = devices ?? _devices;
    });
  }

  Future<void> _authorize() async {
    await Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const PairingAuthorizeScreen()));
    if (mounted) _load();
  }

  Future<void> _remove(LoginDevice device) async {
    final text = AppText(ref.read(appLanguageProvider));
    final confirmed = await showConfirmDialog(
      context,
      text.t('md_remove_title'),
      '${_nameOf(device, text)}\n\n${text.t('md_remove_body')}',
      confirmText: text.t('md_remove_action'),
      cancelText: text.t('cancel'),
    );
    if (confirmed != true || !mounted || _removing != null) return;
    setState(() => _removing = device.deviceId);
    var key = 'md_remove_done';
    try {
      await widget.api.remove(device.deviceId);
    } catch (_) {
      key = 'md_remove_failed';
    }
    if (!mounted) return;
    setState(() => _removing = null);
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text.t(key))));
    await _load();
  }

  /// 列表里有重名时带上设备号后 4 位，否则两台同型号的分不清。旧版设备没有设备号。
  String _nameOf(LoginDevice device, AppText text) {
    final name = cleanDeviceName(device.name);
    final shown = name.isEmpty ? text.t('md_list_unnamed') : name;
    final id = device.deviceId;
    final sameName = (_devices ?? const <LoginDevice>[])
        .where((d) => cleanDeviceName(d.name) == name);
    if (id.length < 4 || sameName.length < 2) return shown;
    return '$shown #${id.substring(id.length - 4)}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));
    final devices = _devices;

    return Scaffold(
      appBar: AppBar(title: Text(text.t('md_list_title'))),
      body: AppSkin.background(
        child: SafeArea(
          child: RefreshIndicator(
            onRefresh: _load,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(16),
              children: [
                if (DesktopCaps.scan) ...[
                  ElevatedButton.icon(
                    onPressed: _authorize,
                    icon: const Icon(Icons.qr_code_scanner),
                    label: Text(text.t('md_auth_entry')),
                    style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 16)),
                  ),
                  const SizedBox(height: 16),
                ],
                if (_loadFailed) ...[
                  KeyGateErrorBox(text.t('md_list_load_failed')),
                  TextButton(
                      onPressed: _load, child: Text(text.t('md_verify_retry'))),
                ] else if (devices == null)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(child: CircularProgressIndicator()),
                  ),
                for (final device in devices ?? const <LoginDevice>[]) ...[
                  _buildDevice(theme, text, device),
                  const SizedBox(height: 12),
                ],
                if (devices != null)
                  Text(
                    text.t('md_list_self_reported'),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDevice(ThemeData theme, AppText text, LoginDevice device) {
    final muted = theme.textTheme.bodySmall
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final lastSeen = device.lastSeenAt;
    // 旧版设备没有证明过持有密钥，不等于待授权，只给旧版说明
    final tag = device.isCurrent
        ? 'md_list_current'
        : !device.isLegacy && !device.authorized
            ? 'md_list_pending'
            : null;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: AppSkin.panelDecoration(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(_nameOf(device, text),
                    style: theme.textTheme.titleMedium),
              ),
              if (tag != null)
                Text(text.t(tag),
                    style: theme.textTheme.labelMedium?.copyWith(
                        color: device.isCurrent
                            ? theme.colorScheme.primary
                            : theme.colorScheme.error)),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            [
              deviceTypeLabel(device.type),
              text.t(device.isOnline ? 'md_list_online' : 'md_list_offline'),
            ].where((s) => s.isNotEmpty).join(' · '),
            style: muted,
          ),
          // 在线时这个时间是上次连接留下的，已经过时
          if (lastSeen != null && !device.isOnline)
            Text(
              text.t('md_list_last_seen').replaceAll('{time}',
                  DateFormat('yyyy-MM-dd HH:mm').format(lastSeen.toLocal())),
              style: muted,
            ),
          if (device.isLegacy)
            Text(text.t('md_list_legacy'), style: muted)
          else if (!device.isCurrent)
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton(
                onPressed: _removing == null ? () => _remove(device) : null,
                child: Text(text.t('md_remove_action'),
                    style: TextStyle(
                        color: _removing == null
                            ? theme.colorScheme.error
                            : null)),
              ),
            ),
        ],
      ),
    );
  }
}
