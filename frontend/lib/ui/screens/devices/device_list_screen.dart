import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../platform/desktop_caps.dart';
import '../../../services/device_service.dart';
import '../../../services/pairing/pairing_codec.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/settings/settings_dialogs.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';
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

  /// 正在下线的设备号，期间不能再点别的。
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
    final confirmed = await showSettingsConfirm(
      context,
      title: text.t('md_remove_title'),
      messages: [_nameOf(device, text), text.t('md_remove_body')],
      confirmText: text.t('md_remove_action'),
      cancelText: text.t('cancel'),
      destructive: true,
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

  /// 能单独下线的其他设备。没有标出本机时返回空：分不清哪台是自己，不能批量处理。
  List<LoginDevice> get _removable {
    final devices = _devices ?? const <LoginDevice>[];
    if (!devices.any((d) => d.isCurrent)) return const [];
    return [
      for (final d in devices)
        if (!d.isCurrent && !d.isLegacy && d.deviceId.isNotEmpty) d,
    ];
  }

  /// 逐台下线所有其他设备，有一台失败就停下。旧版设备没有设备号，不在其中。
  Future<void> _removeAll() async {
    final text = AppText(ref.read(appLanguageProvider));
    final targets = _removable;
    final confirmed = await showSettingsConfirm(
      context,
      title: text.t('md_remove_all_title'),
      messages: [
        text.t('md_remove_all_body').replaceAll('{count}', '${targets.length}'),
      ],
      note: _hasLegacy ? text.t('md_remove_all_legacy') : null,
      confirmText: text.t('md_remove_all_confirm'),
      cancelText: text.t('cancel'),
      destructive: true,
    );
    if (confirmed != true || !mounted || _removing != null) return;
    var key = 'md_remove_all_done';
    try {
      for (final device in targets) {
        setState(() => _removing = device.deviceId);
        await widget.api.remove(device.deviceId);
        if (!mounted) return;
      }
    } catch (_) {
      key = 'md_remove_all_failed';
    }
    if (!mounted) return;
    setState(() => _removing = null);
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text.t(key))));
    await _load();
  }

  bool get _hasLegacy => _devices?.any((d) => d.isLegacy) ?? false;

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
    final text = AppText(ref.watch(appLanguageProvider));
    final devices = _devices;
    final current = devices?.where((d) => d.isCurrent).toList() ?? const [];
    final others = devices?.where((d) => !d.isCurrent).toList() ?? const [];

    return SettingsPage(
      title: text.t('md_list_title'),
      onRefresh: _load,
      children: [
        if (DesktopCaps.scan)
          SettingsGroup(
            footer: text.t('md_auth_entry_hint'),
            children: [
              SettingsRow(
                icon: Icons.qr_code_scanner_rounded,
                iconColor: SettingsIconColors.blue,
                title: text.t('md_auth_entry'),
                titleColor: Theme.of(context).colorScheme.primary,
                onTap: _authorize,
              ),
            ],
          ),
        if (_loadFailed) ...[
          SettingsErrorNotice(text.t('md_list_load_failed')),
          const SizedBox(height: 10),
          SettingsSecondaryButton(
            label: text.t('md_verify_retry'),
            icon: Icons.refresh_rounded,
            onPressed: _load,
          ),
          const SizedBox(height: 22),
        ] else if (devices == null)
          const SettingsCard(
            padding: EdgeInsets.all(28),
            child: Center(child: CircularProgressIndicator()),
          ),
        if (current.isNotEmpty)
          SettingsGroup(
            header: text.t('md_list_current'),
            footer: _removable.isEmpty
                ? null
                : [
                    text.t('md_remove_all_footer'),
                    if (_hasLegacy) text.t('md_remove_all_legacy'),
                  ].join('\n'),
            children: [
              for (final device in current) _deviceRow(text, device),
              if (_removable.isNotEmpty)
                SettingsDangerRow(
                  title: text.t('md_remove_all'),
                  onTap: _removing == null ? _removeAll : null,
                ),
            ],
          ),
        if (devices != null)
          SettingsGroup(
            header: text.t('md_list_others'),
            footer: text.t('md_list_self_reported'),
            children: [
              if (others.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    text.t('md_list_no_others'),
                    style: TextStyle(
                        fontSize: 15,
                        color: Theme.of(context).colorScheme.onSurfaceVariant),
                  ),
                ),
              for (final device in others) _deviceRow(text, device),
            ],
          ),
      ],
    );
  }

  Widget _deviceRow(AppText text, LoginDevice device) => _DeviceRow(
        device: device,
        name: _nameOf(device, text),
        text: text,
        removing: _removing == device.deviceId && _removing != null,
        // 本机和旧版设备不能单独下线
        showRemove: !device.isCurrent && !device.isLegacy,
        onRemove: _removing == null ? () => _remove(device) : null,
      );
}

class _DeviceRow extends StatelessWidget implements SettingsSeparated {
  const _DeviceRow({
    required this.device,
    required this.name,
    required this.text,
    required this.removing,
    required this.showRemove,
    required this.onRemove,
  });

  final LoginDevice device;
  final String name;
  final AppText text;
  final bool removing;
  final bool showRemove;
  final VoidCallback? onRemove;

  static const double _iconSize = 40;

  @override
  double get separatorIndent => 16 + _iconSize + 14;

  static (IconData, Color) _look(String type) => switch (type) {
        'ios' => (Icons.phone_iphone_rounded, SettingsIconColors.blue),
        'android' => (Icons.phone_android_rounded, SettingsIconColors.green),
        'macos' => (Icons.laptop_mac_rounded, SettingsIconColors.blue),
        'windows' => (Icons.desktop_windows_rounded, SettingsIconColors.cyan),
        _ => (Icons.devices_other_rounded, SettingsIconColors.grey),
      };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final (icon, color) = _look(device.type);
    final muted =
        TextStyle(fontSize: 13, height: 1.35, color: cs.onSurfaceVariant);
    final lastSeen = device.lastSeenAt;
    final type = deviceTypeLabel(device.type);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: _iconSize,
            height: _iconSize,
            decoration: BoxDecoration(
                color: color, borderRadius: BorderRadius.circular(10)),
            child: Icon(icon, size: 24, color: Colors.white),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: DesktopLayout.enabled ? 15 : 16,
                        height: 1.3,
                        fontWeight: FontWeight.w500,
                        color: cs.onSurface)),
                if (type.isNotEmpty) Text(type, style: muted),
                // 在线时这个时间是上次连接留下的，已经过时
                if (lastSeen != null && !device.isOnline)
                  Text(
                    text.t('md_list_last_seen').replaceAll(
                        '{time}',
                        DateFormat('yyyy-MM-dd HH:mm')
                            .format(lastSeen.toLocal())),
                    style: muted,
                  ),
                // 旧版设备没有证明过持有密钥，不等于待授权，只给旧版说明
                if (device.isLegacy)
                  Text(text.t('md_list_legacy'), style: muted)
                else if (!device.isCurrent && !device.authorized)
                  Text(text.t('md_list_pending'),
                      style: muted.copyWith(color: cs.error)),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                text.t(device.isOnline ? 'md_list_online' : 'md_list_offline'),
                style: muted.copyWith(
                    color: device.isOnline ? cs.primary : null),
              ),
              if (showRemove)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: removing
                      ? const Padding(
                          padding: EdgeInsets.all(8),
                          child: SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        )
                      : TextButton(
                          onPressed: onRemove,
                          style: TextButton.styleFrom(
                            foregroundColor: cs.error,
                            minimumSize: const Size(44, 34),
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            backgroundColor: cs.error.withValues(alpha: 0.10),
                            shape: const StadiumBorder(),
                            textStyle: const TextStyle(
                                fontSize: 14, fontWeight: FontWeight.w500),
                          ),
                          child: Text(text.t('md_remove_action')),
                        ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
