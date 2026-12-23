import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';

import '../../config/app_config.dart';
import '../../services/desktop_bridge.dart';
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';
import '../screens/call/call_video_view.dart' show CallCompactBar;
import '../route_stack.dart';
import '../screens/home/chat_list_row.dart';
import '../theme/tg_mac_metrics.dart';
import '../screens/chat/widgets/chat_date_separator.dart' show ChatServicePill;
import '../widgets/chat_wallpaper.dart';
import '../widgets/settings/settings_list.dart' show SettingsColors;
import 'desktop_call_overlay.dart';
import 'desktop_nav.dart';

/// 桌面的外壳（方案 1.1、1.2、1.7）：左窄栏放红绿灯和筛选，中栏是悬浮卡片，右栏铺满到
/// 窗口边。HomeScreen 只在 DesktopLayout.enabled
/// 时用它包住现有的 Scaffold，手机的组件树里没有它。
///
/// 窗口从宽到窄：三栏；收起左窄栏；只剩一栏。中栏和右栏始终挂载、在组件树里的位置不变，宽窄切换只改位置和是否显示，页面状态不丢。
class DesktopShell extends ConsumerStatefulWidget {
  const DesktopShell({
    super.key,
    required this.rail,
    required this.master,
    required this.currentTab,
    required this.onSelectTab,
  });

  /// 左窄栏的内容，窗口够宽时才建。参数是「切到聊天标签」、后面是不是聊天背景。
  final Widget Function(VoidCallback showChats, bool onWallpaper) rail;

  /// 中栏内容：现有的首页（四个标签和底栏）。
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
  static const double _railBreakpoint = 860;
  static const double _defaultLeft = TgMac.master;
  static const double _minLeft = 280;
  static const double _maxLeft = 460;
  static const double _minDetail = 420;
  static const double _handleWidth = 9;
  static const String _leftWidthKey = 'desktop_left_width';

  late final GlobalKey<NavigatorState> _masterKey;
  late final GlobalKey<NavigatorState> _detailKey;
  late final _detailObserver =
      _StackObserver(_onStackPop, (deep) => _covered.value = deep);

  /// 聊天页靠它知道自己有没有被资料页等盖住。
  final _detailStack = RouteStack();

  /// 右栏的聊天上面压着资料页等灰底页面。
  final _covered = ValueNotifier(false);
  late final StreamSubscription<String> _menuCommands;
  late double _leftWidth = _savedLeftWidth();
  double? _widthBeforeDrag;
  ModalRoute<dynamic>? _route;
  bool _wide = true;
  DesktopCallSession? _call;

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
        meta: true,
        includeRepeats: false): () => _selectTab(DesktopTab.settings),
    const SingleActivator(LogicalKeyboardKey.arrowDown, meta: true, alt: true):
        () => _openAdjacent(1),
    const SingleActivator(LogicalKeyboardKey.arrowUp, meta: true, alt: true):
        () => _openAdjacent(-1),
    const SingleActivator(LogicalKeyboardKey.tab, control: true): () =>
        _openAdjacent(1),
    const SingleActivator(LogicalKeyboardKey.tab, control: true, shift: true):
        () => _openAdjacent(-1),
  };

  /// 通话中静音。只用带 ⌘ 的组合键，不和打字冲突。
  static const _muteShortcut = SingleActivator(LogicalKeyboardKey.keyM,
      meta: true, shift: true, includeRepeats: false);
  static const _exitFullscreen =
      SingleActivator(LogicalKeyboardKey.escape, includeRepeats: false);

  @override
  void initState() {
    super.initState();
    DesktopNav.attachShell(this);
    _masterKey = DesktopNav.masterKey;
    _detailKey = DesktopNav.detailKey;
    DesktopNav.current.addListener(_onCurrentChanged);
    DesktopNav.settingsPage.addListener(_onSettingsPage);
    DesktopCommands.focusComposer.addListener(_revealDetail);
    DesktopCommands.revealDetail.addListener(_revealDetail);
    DesktopCallOverlay.current.addListener(_onCallChanged);
    _call = DesktopCallOverlay.current.value?..addListener(_onCallLayout);
    // 不用 CallbackShortcuts：它要求焦点在外壳里面，而关掉聊天页、隐藏一栏之后焦点会落到外面
    FocusManager.instance.addEarlyKeyEventHandler(_onKeyEvent);
    _menuCommands = DesktopBridge.menuCommands.listen((name) {
      if (name == 'settings' && _isActive) _selectTab(DesktopTab.settings);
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
    DesktopNav.settingsPage.removeListener(_onSettingsPage);
    DesktopCommands.focusComposer.removeListener(_revealDetail);
    DesktopCommands.revealDetail.removeListener(_revealDetail);
    DesktopCallOverlay.current.removeListener(_onCallChanged);
    _call?.removeListener(_onCallLayout);
    // 换成新的首页时通话接着显示；没有首页了才结束
    if (DesktopNav.detailKey == _detailKey) DesktopCallOverlay.shutdown();
    DesktopNav.detachShell(this);
    _covered.dispose();
    super.dispose();
  }

  void _onCurrentChanged() {
    if (DesktopNav.current.value != null) _revealDetail();
    if (mounted) setState(() {});
  }

  void _onStackPop() => DesktopNav.syncCurrent(this);

  void _onSettingsPage() {
    if (mounted) setState(() {});
    if (DesktopNav.settingsPage.value != null) _revealDetail();
  }

  /// 右栏打开了别的内容：通话收成通话条。
  void _revealDetail() => _call?.collapse();

  void _onCallChanged() {
    _call?.removeListener(_onCallLayout);
    _call = DesktopCallOverlay.current.value?..addListener(_onCallLayout);
    _onCallLayout();
  }

  void _onCallLayout() {
    if (mounted) setState(() {});
  }

  /// 有整窗的弹窗或页面盖着时，快捷键不生效。
  bool get _isActive =>
      DesktopNav.detailKey == _detailKey && (_route?.isCurrent ?? true);

  KeyEventResult _onKeyEvent(KeyEvent event) {
    if (!_isActive) return KeyEventResult.ignored;
    final call = _call;
    if (call != null) {
      final keyboard = HardwareKeyboard.instance;
      if (_muteShortcut.accepts(event, keyboard)) {
        call.controller.toggleMute();
        return KeyEventResult.handled;
      }
      // 全屏时没有别的东西要用 Esc
      if (call.fullscreen && _exitFullscreen.accepts(event, keyboard)) {
        call.toggleFullscreen();
        return KeyEventResult.handled;
      }
    }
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
    if (!_wide || (_call?.fullscreen ?? false)) _revealDetail();
    _masterKey.currentState?.popUntil((route) => route.isFirst);
    widget.onSelectTab(tab);
  }

  void _search() {
    _selectTab(DesktopTab.chats);
    DesktopCommands.search.fire();
  }

  void _openAdjacent(int step) {
    final order = DesktopNav.visibleOrder[widget.currentTab] ?? const [];
    if (order.isEmpty) return;
    final current = DesktopNav.current.value;
    final at = current == null ? -1 : order.indexOf(current);
    final next = at < 0 ? (step > 0 ? 0 : order.length - 1) : at + step;
    if (next < 0 || next >= order.length) return;
    openListedChat(context, ref, order[next]);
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
  double _fitLeft(double width, double total) =>
      width.clamp(_minLeft, math.min(_maxLeft, total - _minDetail));

  @override
  Widget build(BuildContext context) {
    // 外层 Scaffold 接住用根 context 弹的 SnackBar；两栏各有自己的 ScaffoldMessenger，
    // 否则一条提示会在两栏各显示一次
    return Scaffold(
      body: LayoutBuilder(builder: (context, constraints) {
        final total = constraints.maxWidth, height = constraints.maxHeight;
        final wide = _wide = total >= _wideBreakpoint;
        final rail = total >= _railBreakpoint;
        // 中栏左边、上下的空隙
        final gap = wide ? TgMac.gap : 0.0;
        final masterLeft = rail ? TgMac.gap * 2 + TgMac.rail : gap;
        final left = wide ? _fitLeft(_leftWidth, total - masterLeft) : total;
        final detailLeft = wide ? masterLeft + left : 0.0;
        final showDetail = wide || DesktopNav.current.value != null;
        final call = _call;
        final expanded = call != null && call.expanded;
        // 单栏时浮层和通话条都占整个窗口宽
        final covered = expanded && (!wide || call.fullscreen);
        final bar = call != null && !expanded ? CallCompactBar.height : 0.0;
        // 没有左窄栏时红绿灯在最左边一栏上面，内容往下让；通话条自己让开之后下面的不用再让
        const inset = TgMac.titleInset;
        final barTop = wide ? 0.0 : inset;
        final masterTop = wide || bar == 0 ? gap : barTop + bar;
        final masterInset = rail || (!wide && bar > 0) ? 0.0 : inset - gap;
        final detailInset = wide || bar > 0 ? 0.0 : inset;
        return Stack(children: [
          // 整窗只有这一份背景，栏和页面都浮在上面；开着灰底页面时藏起来但不拆
          Positioned.fill(
            child: ValueListenableBuilder(
              valueListenable: _covered,
              builder: (context, deep, _) {
                final plain = deep || DesktopNav.settingsPage.value != null;
                return ColoredBox(
                  color: SettingsColors.background(context),
                  child: Offstage(
                    offstage: plain,
                    child: const ChatWallpaper(child: SizedBox.expand()),
                  ),
                );
              },
            ),
          ),
          Positioned.fill(
            child: DesktopPaneScope(
              isWide: wide,
              hasRail: rail,
              child: Stack(children: [
                if (rail)
                  Positioned(
                    left: TgMac.gap,
                    top: TgMac.gap,
                    bottom: TgMac.gap,
                    width: TgMac.rail,
                    child: ExcludeFocus(
                      excluding: covered,
                      child: ValueListenableBuilder(
                        valueListenable: _covered,
                        builder: (context, deep, _) => widget.rail(
                            () => _selectTab(DesktopTab.chats),
                            !deep && DesktopNav.settingsPage.value == null),
                      ),
                    ),
                  ),
                Positioned(
                  key: const ValueKey('master'),
                  left: masterLeft,
                  top: masterTop,
                  bottom: gap,
                  width: left,
                  child: ClipRRect(
                    borderRadius:
                        BorderRadius.circular(wide ? TgMac.paneRadius : 0),
                    child: _Pane(
                      visible: wide || !showDetail,
                      covered: covered,
                      top: masterInset,
                      size: Size(left, height - masterTop - gap),
                      child: _MasterSlot(
                        master: widget.master,
                        child: Navigator(
                          key: _masterKey,
                          onGenerateRoute: (settings) =>
                              MaterialPageRoute<void>(
                                  settings: settings, builder: _MasterSlot.of),
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  key: const ValueKey('detail'),
                  left: detailLeft,
                  top: barTop * (bar > 0 ? 1 : 0) + bar,
                  bottom: 0,
                  width: total - detailLeft,
                  child: _Pane(
                    visible: showDetail,
                    covered: expanded,
                    top: detailInset,
                    size: Size(total - detailLeft,
                        height - barTop * (bar > 0 ? 1 : 0) - bar),
                    child: Navigator(
                      key: _detailKey,
                      observers: [_detailObserver, _detailStack],
                      onGenerateRoute: (settings) => MaterialPageRoute<void>(
                          settings: settings,
                          builder: (_) => const DesktopEmptyDetail()),
                    ),
                  ),
                ),
                if (call != null)
                  Positioned(
                    key: ValueKey(expanded),
                    left: covered ? 0 : detailLeft,
                    top: expanded ? 0 : barTop,
                    right: 0,
                    bottom: expanded ? 0 : null,
                    child: MediaQuery(
                      data: MediaQuery.of(context).copyWith(
                          padding: EdgeInsets.only(top: covered ? inset : 0)),
                      child: expanded
                          ? DesktopCallPanel(session: call, canFullscreen: wide)
                          : DesktopCallBar(session: call),
                    ),
                  ),
                if (wide && !covered)
                  Positioned(
                    left: detailLeft - _handleWidth / 2,
                    top: 0,
                    bottom: 0,
                    width: _handleWidth,
                    child: MouseRegion(
                      cursor: SystemMouseCursors.resizeColumn,
                      child: GestureDetector(
                        key: const ValueKey('desktop_divider'),
                        behavior: HitTestBehavior.opaque,
                        onHorizontalDragStart: (_) =>
                            _widthBeforeDrag = _leftWidth,
                        onHorizontalDragUpdate: (details) => setState(() =>
                            _leftWidth = _fitLeft(
                                details.globalPosition.dx - masterLeft,
                                total - masterLeft)),
                        onHorizontalDragEnd: (_) {
                          if (_leftWidth != _widthBeforeDrag) _saveLeftWidth();
                        },
                      ),
                    ),
                  ),
              ]),
            ),
          ),
        ]);
      }),
    );
  }
}

/// 一栏。隐藏时保持挂载，但不参与点击、焦点和动画。
class _Pane extends StatelessWidget {
  const _Pane({
    required this.visible,
    required this.covered,
    required this.size,
    required this.top,
    required this.child,
  });

  final bool visible;

  /// 被通话浮层整个盖住：按键不能落到看不见的输入框里。
  final bool covered;
  final Size size;

  /// 给红绿灯让出的高度，页面当作状态栏处理。
  final double top;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
        // 每栏单独一个容器：栏里导航的遮罩会挡掉同一容器里先画的内容，不隔开的话
        // 读屏读不到左边两栏
        container: true,
        explicitChildNodes: true,
        child: Offstage(
          offstage: !visible,
          child: TickerMode(
            enabled: visible,
            child: ExcludeFocus(
              excluding: !visible || covered,
              child: ExcludeSemantics(
                excluding: covered,
                // 页面按屏宽算的布局拿到的是栏宽
                child: MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                      size: size,
                      padding: EdgeInsets.only(top: top),
                      viewPadding: EdgeInsets.only(top: top)),
                  child: ScaffoldMessenger(child: child),
                ),
              ),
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
  _StackObserver(this.onChanged, this.onCovered);

  final VoidCallback onChanged;

  /// 会话页上面有没有压着别的整页，变化时调用。
  final ValueChanged<bool> onCovered;
  int _pages = 0;
  bool _covered = false;

  void _count(Route<dynamic>? route, int step) {
    if (route is! PageRoute) return;
    _pages += step;
    // 第一页是空状态，第二页是会话；挂载时只有第一页，不会在 build 里通知
    if (_pages <= 2) {
      if (_covered) onCovered(_covered = false);
      return;
    }
    // 打开时等转场放完：聊天页是透明的，提前换成灰底会闪一下
    final animation = route.animation;
    if (step < 0 || animation == null || animation.isCompleted) {
      return _cover();
    }
    late final AnimationStatusListener listener;
    listener = (status) {
      if (status.isAnimating) return;
      animation.removeStatusListener(listener);
      if (status.isCompleted) _cover();
    };
    animation.addStatusListener(listener);
  }

  void _cover() {
    if (_covered || _pages <= 2) return;
    onCovered(_covered = true);
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _count(route, 1);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _count(route, -1);
    onChanged();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _count(route, -1);
    onChanged();
  }
}

/// 右栏没有打开会话时的空状态：聊天背景上居中一个提示胶囊。
class DesktopEmptyDetail extends ConsumerWidget {
  const DesktopEmptyDetail({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
        backgroundColor: Colors.transparent,
        body: ChatWallpaper(
          child: Center(
            child: ChatServicePill(AppText(ref.watch(appLanguageProvider))
                .t('desktop_empty_detail')),
          ),
        ),
      );
}
