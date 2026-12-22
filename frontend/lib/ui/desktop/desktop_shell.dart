import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';

import '../../config/app_config.dart';
import '../../providers/group_provider.dart';
import '../../providers/message_provider.dart';
import '../../services/desktop_bridge.dart';
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';
import '../screens/chat/chat_screen.dart';
import '../screens/groups/group_chat_screen.dart';
import '../theme/app_skin.dart';
import 'desktop_nav.dart';

/// 桌面的双栏外壳（方案 1.1、1.2、1.7）。HomeScreen 只在 DesktopLayout.enabled
/// 时用它包住现有的 Scaffold，手机的组件树里没有它。
///
/// 两栏始终挂载、在组件树里的位置不变，宽窄切换只改位置和是否显示，页面状态不丢。
class DesktopShell extends ConsumerStatefulWidget {
  const DesktopShell({
    super.key,
    required this.master,
    required this.currentTab,
    required this.onSelectTab,
  });

  /// 左栏内容：现有的首页（四个标签和底栏）。
  final Widget master;

  /// 当前标签，决定上一个 / 下一个会话取哪个列表的顺序。
  final DesktopTab currentTab;

  /// ⌘1 到 ⌘4、⌘F、⌘, 切换标签时调用。
  final ValueChanged<DesktopTab> onSelectTab;

  @override
  ConsumerState<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends ConsumerState<DesktopShell> {
  static const double _wideBreakpoint = 760;
  static const double _defaultLeft = 340;
  static const double _minLeft = 280;
  static const double _maxLeft = 460;
  static const double _minDetail = 420;
  static const double _dividerWidth = 1;
  static const double _handleWidth = 9;
  static const String _leftWidthKey = 'desktop_left_width';

  late final GlobalKey<NavigatorState> _masterKey;
  late final GlobalKey<NavigatorState> _detailKey;
  late final _detailObserver =
      _StackObserver(() => DesktopNav.syncCurrent(this));
  late final StreamSubscription<String> _menuCommands;
  late double _leftWidth = _savedLeftWidth();
  ModalRoute<dynamic>? _route;
  bool _wide = true;

  late final Map<SingleActivator, VoidCallback> _shortcuts = {
    for (final key in [LogicalKeyboardKey.keyF, LogicalKeyboardKey.keyK])
      SingleActivator(key, meta: true, includeRepeats: false): _search,
    for (final (i, key) in [
      LogicalKeyboardKey.digit1,
      LogicalKeyboardKey.digit2,
      LogicalKeyboardKey.digit3,
      LogicalKeyboardKey.digit4,
    ].indexed)
      SingleActivator(key, meta: true, includeRepeats: false): () =>
          _selectTab(DesktopTab.values[i]),
    const SingleActivator(LogicalKeyboardKey.comma,
        meta: true, includeRepeats: false): () => _selectTab(DesktopTab.me),
    const SingleActivator(LogicalKeyboardKey.arrowDown, meta: true, alt: true):
        () => _openAdjacent(1),
    const SingleActivator(LogicalKeyboardKey.arrowUp, meta: true, alt: true):
        () => _openAdjacent(-1),
    const SingleActivator(LogicalKeyboardKey.tab, control: true): () =>
        _openAdjacent(1),
    const SingleActivator(LogicalKeyboardKey.tab, control: true, shift: true):
        () => _openAdjacent(-1),
  };

  @override
  void initState() {
    super.initState();
    DesktopNav.attachShell(this);
    _masterKey = DesktopNav.masterKey;
    _detailKey = DesktopNav.detailKey;
    DesktopNav.current.addListener(_onCurrentChanged);
    // 不用 CallbackShortcuts：它要求焦点在外壳里面，而关掉聊天页、隐藏一栏之后焦点会落到外面
    FocusManager.instance.addEarlyKeyEventHandler(_onKeyEvent);
    _menuCommands = DesktopBridge.menuCommands.listen((name) {
      if (name == 'settings' && _isActive) _selectTab(DesktopTab.me);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  @override
  void dispose() {
    _menuCommands.cancel();
    FocusManager.instance.removeEarlyKeyEventHandler(_onKeyEvent);
    DesktopNav.current.removeListener(_onCurrentChanged);
    DesktopNav.detachShell(this);
    super.dispose();
  }

  void _onCurrentChanged() {
    if (mounted) setState(() {});
  }

  /// 有整窗的弹窗或页面盖着时，快捷键不生效。
  bool get _isActive =>
      DesktopNav.detailKey == _detailKey && (_route?.isCurrent ?? true);

  KeyEventResult _onKeyEvent(KeyEvent event) {
    if (!_isActive) return KeyEventResult.ignored;
    for (final MapEntry(key: shortcut, value: action) in _shortcuts.entries) {
      if (shortcut.accepts(event, HardwareKeyboard.instance)) {
        action();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  /// 切标签并让它露出来：收起左栏里盖着的页面，单栏时关掉聊天页。
  void _selectTab(DesktopTab tab) {
    if (!_wide) DesktopNav.closeDetail();
    _masterKey.currentState?.popUntil((route) => route.isFirst);
    widget.onSelectTab(tab);
  }

  void _search() {
    _selectTab(DesktopTab.messages);
    DesktopCommands.search.fire();
  }

  void _openAdjacent(int step) {
    final order = DesktopNav.visibleOrder[widget.currentTab] ?? const [];
    if (order.isEmpty) return;
    final current = DesktopNav.current.value;
    final at = current == null ? -1 : order.indexOf(current);
    final next = at < 0 ? (step > 0 ? 0 : order.length - 1) : at + step;
    if (next < 0 || next >= order.length) return;
    _open(order[next]);
  }

  void _open(DetailTarget target) {
    if (target.isGroup) {
      // 与群列表里点开一致：先清掉本地未读
      ref.read(groupUnreadProvider.notifier).clear(target.id);
      openChatRoute<void>(context,
          target: target, builder: (_) => GroupChatScreen(groupId: target.id));
      return;
    }
    for (final c in ref.read(conversationsProvider).valueOrNull ?? const []) {
      if (c.contactUserId != target.id) continue;
      openChatRoute<void>(context,
          target: target,
          builder: (_) => ChatScreen(
                conversationId: c.id,
                contactId: c.contactUserId,
                contactName: c.contactDisplayName,
                contactAvatar: c.contactAvatar,
              ));
      return;
    }
  }

  static double _savedLeftWidth() {
    if (!Hive.isBoxOpen(AppConfig.settingsBox)) return _defaultLeft;
    final saved = Hive.box(AppConfig.settingsBox).get(_leftWidthKey);
    return saved is num
        ? saved.toDouble().clamp(_minLeft, _maxLeft)
        : _defaultLeft;
  }

  void _saveLeftWidth() {
    if (!Hive.isBoxOpen(AppConfig.settingsBox)) return;
    Hive.box(AppConfig.settingsBox).put(_leftWidthKey, _leftWidth);
  }

  /// 右栏至少留 [_minDetail]。只影响显示，不改用户拖出来的宽度。
  double _fitLeft(double width, double total) => width.clamp(
      _minLeft, math.min(_maxLeft, total - _dividerWidth - _minDetail));

  @override
  Widget build(BuildContext context) {
    // 外层 Scaffold 接住用根 context 弹的 SnackBar；两栏各有自己的 ScaffoldMessenger，
    // 否则一条提示会在两栏各显示一次
    return Scaffold(
      body: LayoutBuilder(builder: (context, constraints) {
        final total = constraints.maxWidth, height = constraints.maxHeight;
        final wide = _wide = total >= _wideBreakpoint;
        final left = wide ? _fitLeft(_leftWidth, total) : total;
        final detailLeft = wide ? left + _dividerWidth : 0.0;
        final showDetail = wide || DesktopNav.current.value != null;
        return DesktopPaneScope(
          isWide: wide,
          child: Stack(children: [
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: left,
              child: _Pane(
                visible: wide || !showDetail,
                size: Size(left, height),
                child: _MasterSlot(
                  master: widget.master,
                  child: Navigator(
                    key: _masterKey,
                    onGenerateRoute: (settings) => MaterialPageRoute<void>(
                        settings: settings, builder: _MasterSlot.of),
                  ),
                ),
              ),
            ),
            Positioned(
              left: detailLeft,
              top: 0,
              bottom: 0,
              width: total - detailLeft,
              child: _Pane(
                visible: showDetail,
                size: Size(total - detailLeft, height),
                child: Navigator(
                  key: _detailKey,
                  observers: [_detailObserver],
                  onGenerateRoute: (settings) => MaterialPageRoute<void>(
                      settings: settings,
                      builder: (_) => const DesktopEmptyDetail()),
                ),
              ),
            ),
            if (wide) ...[
              Positioned(
                left: left,
                top: 0,
                bottom: 0,
                width: _dividerWidth,
                child: ColoredBox(
                    color: Theme.of(context).colorScheme.outlineVariant),
              ),
              Positioned(
                left: left - (_handleWidth - _dividerWidth) / 2,
                top: 0,
                bottom: 0,
                width: _handleWidth,
                child: MouseRegion(
                  cursor: SystemMouseCursors.resizeColumn,
                  child: GestureDetector(
                    key: const ValueKey('desktop_divider'),
                    behavior: HitTestBehavior.opaque,
                    onHorizontalDragUpdate: (details) => setState(() =>
                        _leftWidth =
                            _fitLeft(details.globalPosition.dx, total)),
                    onHorizontalDragEnd: (_) => _saveLeftWidth(),
                  ),
                ),
              ),
            ],
          ]),
        );
      }),
    );
  }
}

/// 一栏。隐藏时保持挂载，但不参与点击、焦点和动画。
class _Pane extends StatelessWidget {
  const _Pane({required this.visible, required this.size, required this.child});

  final bool visible;
  final Size size;
  final Widget child;

  @override
  Widget build(BuildContext context) => Offstage(
        offstage: !visible,
        child: TickerMode(
          enabled: visible,
          child: ExcludeFocus(
            excluding: !visible,
            // 页面按屏宽算的布局拿到的是栏宽
            child: MediaQuery(
              data: MediaQuery.of(context).copyWith(size: size),
              child: ScaffoldMessenger(child: child),
            ),
          ),
        ),
      );
}

/// 把左栏首页传给左栏导航的首个路由，HomeScreen 重建时内容跟着更新。
class _MasterSlot extends InheritedWidget {
  const _MasterSlot({required this.master, required super.child});

  final Widget master;

  static Widget of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_MasterSlot>()!.master;

  @override
  bool updateShouldNotify(_MasterSlot oldWidget) => oldWidget.master != master;
}

class _StackObserver extends NavigatorObserver {
  _StackObserver(this.onChanged);

  final VoidCallback onChanged;

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      onChanged();

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      onChanged();
}

/// 右栏没有打开会话时的空状态。
class DesktopEmptyDetail extends ConsumerWidget {
  const DesktopEmptyDetail({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));
    return Scaffold(
      backgroundColor: theme.extension<ChatBubbleMeta>()?.chatBackgroundColor,
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Opacity(
              opacity: 0.4,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: Image.asset('assets/icon/app_icon.png',
                    width: 64, height: 64),
              ),
            ),
            const SizedBox(height: 14),
            DecoratedBox(
              decoration: BoxDecoration(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
                child: Text(
                  text.t('desktop_empty_detail'),
                  style: TextStyle(
                    fontSize: 13,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
