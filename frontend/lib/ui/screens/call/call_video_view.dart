// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../platform/desktop_caps.dart';
import '../../../services/call_service.dart';
import '../../../services/call_signaling.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/toast.dart';
import 'call_security_view.dart';

/// 这通电话现在能不能开视频。
enum CallViewVideo {
  /// 还不知道，等接通。
  unknown,
  available,

  /// 控制通道还没打开，可能会恢复：按钮置灰。
  temporarilyUnavailable,

  /// 明文通话，或对方版本不支持：没有摄像头按钮。
  unavailable,
}

enum CallViewCamera { off, starting, on }

/// 通话界面要显示的内容，只读。由使用方从通话服务的状态映射过来。
@immutable
class CallViewState {
  final int contactId;
  final String contactName;
  final String? contactAvatar;

  /// 字母头像的取色种子，见 contactAvatarSeedOf。
  final String? avatarSeed;

  /// 自己的资料，关着摄像头时显示。取不到名字就用人形图标。
  final String selfName;
  final String? selfAvatar;
  final String? selfSeed;
  final CallState callState;

  /// 名字下面一行：「对方振铃中…」或通话时长。
  final String statusText;
  final CallSecurity security;
  final CallViewVideo video;

  /// 视频通话，或语音通话里任何一方开过摄像头。
  final bool isVideoCall;
  final CallViewCamera localCamera;

  /// 对方正在发送画面。为假时立刻换回头像，不留最后一帧。
  final bool remoteCameraOn;
  final bool isMuted;
  final bool isSpeakerOn;
  final bool isFullscreen;

  /// 接通后断线，正在等恢复。
  final bool reconnecting;

  /// 临时提示，例如「对方的版本可能不支持视频通话」。
  final String? notice;

  const CallViewState({
    required this.contactId,
    required this.contactName,
    this.contactAvatar,
    this.avatarSeed,
    this.selfName = '',
    this.selfAvatar,
    this.selfSeed,
    required this.callState,
    required this.statusText,
    this.security = const CallSecurity(CallSecurityPhase.none),
    this.video = CallViewVideo.unavailable,
    this.isVideoCall = false,
    this.localCamera = CallViewCamera.off,
    this.remoteCameraOn = false,
    this.isMuted = false,
    this.isSpeakerOn = false,
    this.isFullscreen = false,
    this.reconnecting = false,
    this.notice,
  });

  bool get _connected => callState == CallState.connected;
  bool get _waiting =>
      callState != CallState.connected && callState != CallState.ended;
}

/// 按钮的回调。为空的不显示，挂断除外。
@immutable
class CallViewActions {
  final VoidCallback onHangup;
  final VoidCallback? onToggleMute;
  final VoidCallback? onToggleCamera;
  final VoidCallback? onFlipCamera;
  final VoidCallback? onToggleSpeaker;

  /// 参数是按钮自己的 context，用来把设备菜单摆在按钮旁边。
  final ValueChanged<BuildContext>? onDevices;
  final VoidCallback? onToggleFullscreen;
  final VoidCallback? onCollapse;

  /// 左上角的返回，手机才有。
  final VoidCallback? onBack;

  /// 来电时才用。
  final VoidCallback? onAccept;
  final VoidCallback? onReject;

  const CallViewActions({
    required this.onHangup,
    this.onToggleMute,
    this.onToggleCamera,
    this.onFlipCamera,
    this.onToggleSpeaker,
    this.onDevices,
    this.onToggleFullscreen,
    this.onCollapse,
    this.onBack,
    this.onAccept,
    this.onReject,
  });
}

const _shadow = [
  Shadow(color: Color(0x99000000), blurRadius: 2),
  Shadow(color: Color(0x80000000), blurRadius: 10),
];
const _tabular = [FontFeature.tabularFigures()];

/// 通话界面和小窗的底色。接通前偏紫，接通后偏蓝绿，和 Telegram 一样一眼看出接通了没有。
List<Color> callBackground(CallViewState s) => s._connected
    ? const [Color(0xFF1F9FB5), Color(0xFF2474C6), Color(0xFF2D55B8)]
    : callWaitingColors;

/// 接通前的底色，来电框也用。
const callWaitingColors = [
  Color(0xFF3E7FDB),
  Color(0xFF5263CF),
  Color(0xFF7A52C0),
];

/// 双画面的摆法。同一通电话的界面收起再展开时由使用方留着，每通用新的。
class CallViewLayout {
  /// 自己在大画面、对方在小窗。
  bool swapped = false;

  /// 小窗靠哪个角。
  Alignment corner = Alignment.bottomRight;
}

/// 一对一通话界面，语音和视频共用。铺满父组件，手机竖屏、横屏和电脑浮层都能放。
///
/// 视频通话接通后始终有两个画面：一个铺满，一个是角上的小窗，点小窗互换。开着摄像头的
/// 显示画面，关着的显示头像。铺满的是实时画面时，几秒没有操作就收起文字和按钮，
/// 点一下或移动鼠标再出现。
/// [remoteVideo]、[localVideo] 由使用方提供并自己铺满（含前置镜像），
/// 只在对应的摄像头开着时才放进界面。
class CallVideoView extends StatefulWidget {
  final CallViewState state;
  final CallViewActions actions;
  final AppText text;
  final Widget? remoteVideo;
  final Widget? localVideo;

  /// 语音通话接通后名字下面的音量波形。
  final Widget? voiceWave;

  /// 不传就自己记着，界面拆掉就没了。
  final CallViewLayout? layout;

  const CallVideoView({
    super.key,
    required this.state,
    required this.actions,
    required this.text,
    this.remoteVideo,
    this.localVideo,
    this.voiceWave,
    this.layout,
  });

  static const hideAfter = Duration(seconds: 4);
  static const swapGuard = Duration(milliseconds: 300);
  static const _fade = Duration(milliseconds: 250);

  @override
  State<CallVideoView> createState() => _CallVideoViewState();
}

class _CallVideoViewState extends State<CallVideoView> {
  bool _controlsVisible = true;
  Timer? _hideTimer;

  final _ownLayout = CallViewLayout();
  CallViewLayout get _layout => widget.layout ?? _ownLayout;

  /// 拖动小窗时跟手的位置。
  Offset? _dragging;

  /// 刚互换完，按钮先不接受点击：连点两下的第二下不能落到刚出来的按钮上。
  Timer? _swapGuard;
  bool get _buttonsLocked => _swapGuard?.isActive ?? false;

  /// 正在互换。其余时候（例如拉窗口）大画面直接跟着变，不做过渡。
  bool _moving = false;

  /// 上次处理时大画面是不是实时画面。
  bool _wasLive = false;

  CallViewState get _s => widget.state;

  bool get _remoteLive =>
      _s._connected && _s.remoteCameraOn && widget.remoteVideo != null;
  bool get _localOn =>
      _s.callState != CallState.ended && _s.localCamera != CallViewCamera.off;
  bool get _localLive =>
      _localOn &&
      _s.localCamera == CallViewCamera.on &&
      widget.localVideo != null;

  /// 等待接听时自己的画面铺满，接通后缩成小窗。
  bool get _localFull => _s._waiting && _localLive;

  /// 同时有大画面和小窗。双方都没开过摄像头的语音通话没有。
  bool get _dual =>
      _s._connected && (_s.isVideoCall || _localOn || _s.remoteCameraOn);

  /// 接通后铺满的是实时画面，而不是头像。
  bool get _bigLive => _dual && (_layout.swapped ? _localLive : _remoteLive);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _restartHideTimer();
  }

  @override
  void didUpdateWidget(CallVideoView old) {
    super.didUpdateWidget(old);
    if (!_dual) _dragging = null;
    if (!_s._connected) {
      _layout.swapped = false;
      _layout.corner = Alignment.bottomRight;
    }
    // 计时每秒都会重建，只有画面出现或消失时才重新算
    if (_bigLive != _wasLive) _showControls();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _swapGuard?.cancel();
    super.dispose();
  }

  void _restartHideTimer() {
    _hideTimer?.cancel();
    _wasLive = _bigLive;
    // 读屏用户找不到会消失的按钮，所以不收起
    if (!_bigLive || MediaQuery.accessibleNavigationOf(context)) {
      _controlsVisible = true;
      return;
    }
    if (!_controlsVisible) return;
    _hideTimer = Timer(CallVideoView.hideAfter, () {
      if (_dragging == null) setState(() => _controlsVisible = false);
    });
  }

  void _showControls() {
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _restartHideTimer();
  }

  void _onTapBackground() {
    if (!_bigLive) return;
    if (_controlsVisible && !MediaQuery.accessibleNavigationOf(context)) {
      _hideTimer?.cancel();
      setState(() => _controlsVisible = false);
    } else {
      _showControls();
    }
  }

  void _swap() {
    setState(() {
      _layout.swapped = !_layout.swapped;
      _moving = true;
    });
    _swapGuard?.cancel();
    _swapGuard = Timer(CallVideoView.swapGuard, () => setState(() {}));
    _showControls();
  }

  @override
  Widget build(BuildContext context) {
    final onVideo = _dual || _localFull;
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: Material(
        color: const Color(0xFF10141C),
        child: LayoutBuilder(builder: (context, box) {
          final size = box.biggest;
          final metrics = _Metrics(size, MediaQuery.paddingOf(context));
          return MouseRegion(
            onHover: (_) => _showControls(),
            // 点按钮、拖小窗也算操作
            child: Listener(
              onPointerDown: (_) {
                if (_controlsVisible) _restartHideTimer();
              },
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _buildPane(size, metrics,
                      self: _localFull || (_dual && _layout.swapped), big: true),
                  if (_bigLive && !_layout.swapped && _s.reconnecting)
                    _buildReconnecting(),
                  if (onVideo) ...[
                    _scrim(top: true, metrics: metrics),
                    _scrim(top: false, metrics: metrics),
                    _buildVideoHeader(metrics),
                  ],
                  if (_dual)
                    _buildPane(size, metrics, self: !_layout.swapped, big: false),
                  _buildBottom(metrics, onVideo),
                  if (widget.actions.onBack != null) _buildBack(metrics),
                ],
              ),
            ),
          );
        }),
      ),
    );
  }

  /// 断线时画面停在最后一帧：压暗并说明，不跟着按钮收起。
  Widget _buildReconnecting() => IgnorePointer(
        child: ColoredBox(
          key: const ValueKey('call_reconnecting'),
          color: const Color(0xA6000000),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox.square(
                  dimension: 24,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Colors.white),
                ),
                const SizedBox(height: 12),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    widget.text.t('call_reconnecting'),
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: DesktopLayout.enabled ? TgMac.text : 16),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

  /// 和按钮一起收起，点一下画面再出现。
  Widget _buildBack(_Metrics m) => Positioned(
        left: m.padding.left + 10,
        top: m.padding.top + 6,
        child: _fading(
          child: AbsorbPointer(
            absorbing: _buttonsLocked,
            child: IconButton(
              key: const ValueKey('call_back'),
              tooltip: widget.text.t('call_collapse'),
              onPressed: widget.actions.onBack,
              icon: const Icon(Icons.close_fullscreen_rounded,
                  size: 20, color: Colors.white),
              style: IconButton.styleFrom(
                backgroundColor: const Color(0x4D000000),
                fixedSize: const Size.square(44),
                minimumSize: const Size.square(44),
                padding: EdgeInsets.zero,
              ),
            ),
          ),
        ),
      );

  Widget _fading({required Widget child}) => IgnorePointer(
        ignoring: !_controlsVisible,
        child: ExcludeSemantics(
          excluding: !_controlsVisible,
          child: AnimatedOpacity(
            opacity: _controlsVisible ? 1 : 0,
            duration: CallVideoView._fade,
            child: child,
          ),
        ),
      );

  /// 画面再亮，白字也要看得清：文字和按钮后面一直够深，过了才淡出。
  Widget _scrim({required bool top, required _Metrics metrics}) {
    // 矮窗口里上下两段不能叠在一起，否则整个画面发灰
    final fade = metrics.short ? 40.0 : 120.0;
    final solid = top
        ? metrics.padding.top + (metrics.short ? 104 : 142)
        : metrics.bottomSpace;
    final height = solid + fade;
    return Align(
      key: ValueKey(top),
      alignment: top ? Alignment.topCenter : Alignment.bottomCenter,
      child: IgnorePointer(
        child: _fading(
          child: Container(
            key: ValueKey(top ? 'call_scrim_top' : 'call_scrim_bottom'),
            height: height,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: top ? Alignment.topCenter : Alignment.bottomCenter,
                end: top ? Alignment.bottomCenter : Alignment.topCenter,
                colors: const [
                  Color(0xA6000000),
                  Color(0x94000000),
                  Color(0x38000000),
                  Color(0x00000000),
                ],
                stops: [0, solid / height, (solid + fade * 0.5) / height, 1],
              ),
            ),
          ),
        ),
      ),
    );
  }

  TextStyle _nameStyle(double size) => TextStyle(
        color: Colors.white,
        fontSize: size,
        fontWeight: FontWeight.w600,
        height: 1.2,
      );

  Widget _badge({Color color = Colors.white70}) => CallSecurityBadge(
        phase: _s.security.phase,
        text: widget.text,
        style: const TextStyle(fontSize: 12),
        readyKey: 'call_e2e_encrypted',
        readyColor: color,
        neutralColor: color,
      );

  Widget _sas({Color color = Colors.white70}) => CallSasView(
        security: _s.security,
        text: widget.text,
        hintStyle: TextStyle(color: color, fontSize: 12),
      );

  /// 画面上方：对方的名字、时长、校验 emoji，互换后也不变。没核对成功的警告不跟着收起。
  Widget _buildVideoHeader(_Metrics m) {
    final warns = _s.security.phase == CallSecurityPhase.sasMissing ||
        _s.security.phase == CallSecurityPhase.plain;
    final name = Text(
      _s.contactName,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: _nameStyle(m.short ? 17 : (DesktopLayout.enabled ? 16 : 22)),
    );
    final status = Text(
      _s.statusText,
      style: TextStyle(
          color: Colors.white,
          fontSize: DesktopLayout.enabled ? TgMac.text : 15,
          fontFeatures: _tabular),
    );
    return Positioned(
      key: const ValueKey('call_header'),
      top: m.padding.top + (m.short ? 10 : 14),
      left: m.padding.left + 20,
      right: m.padding.right + 20,
      child: IgnorePointer(
        child: DefaultTextStyle.merge(
          style: const TextStyle(shadows: _shadow),
          child: Column(
            children: [
              _fading(
                // 长名字不压到左上角的返回按钮
                child: Padding(
                  padding: EdgeInsets.symmetric(
                      horizontal: widget.actions.onBack == null ? 0 : 40),
                  child: m.short
                      ? Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Flexible(child: name),
                            const SizedBox(width: 10),
                            status,
                          ],
                        )
                      : Column(children: [
                          name,
                          const SizedBox(height: 4),
                          status,
                        ]),
                ),
              ),
              const SizedBox(height: 8),
              if (warns)
                // 暗角收起后它还在，自己带底色
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                  decoration: BoxDecoration(
                    color: const Color(0xB3000000),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: IntrinsicWidth(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      _badge(color: Colors.white),
                      const SizedBox(height: 4),
                      _sas(color: Colors.white),
                    ]),
                  ),
                )
              else
                _fading(child: _sas(color: Colors.white)),
            ],
          ),
        ),
      ),
    );
  }

  /// 语音通话，或接通前没有自己的画面：渐变底、头像、名字、状态、校验 emoji。矮的时候左右排。
  Widget _buildAvatarStage(_Metrics m) {
    final s = _s;
    final avatar = CallAvatarHalo(
      size: m.avatar,
      pulsing: s._waiting,
      child: SkinAvatar(
        seed: s.avatarSeed ?? '${s.contactId}-${s.contactName}',
        label: s.contactName.isEmpty
            ? '?'
            : s.contactName.characters.first.toUpperCase(),
        size: m.avatar,
        avatarUrl: s.contactAvatar,
      ),
    );
    final details = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          s.contactName,
          maxLines: m.short ? 1 : 2,
          textAlign: TextAlign.center,
          overflow: TextOverflow.ellipsis,
          style: _nameStyle(m.short ? 24 : (DesktopLayout.enabled ? 22 : 28)),
        ),
        const SizedBox(height: 6),
        Text(
          s.statusText,
          textAlign: TextAlign.center,
          style: TextStyle(
              color: Colors.white,
              fontSize: DesktopLayout.enabled ? 14 : 17,
              fontFeatures: _tabular),
        ),
        const SizedBox(height: 10),
        _badge(),
        SizedBox(height: m.short ? 10 : 18),
        // 先把位置留好，emoji 出来时上面的内容不跳
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 60),
          child: _sas(),
        ),
        if (widget.voiceWave != null)
          SizedBox(
            width: 220,
            height: 46,
            child: s._connected ? widget.voiceWave : null,
          ),
      ],
    );
    return AnimatedContainer(
      duration: const Duration(milliseconds: 600),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: callBackground(s),
        ),
      ),
      padding: EdgeInsets.fromLTRB(m.padding.left + 24, m.padding.top + 16,
          m.padding.right + 24, m.bottomSpace + (_hint == null ? 0 : 36)),
      alignment: Alignment(0, m.short ? 0 : -0.35),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: m.short
            ? Row(children: [
                Padding(padding: const EdgeInsets.all(30), child: avatar),
                SizedBox(width: 290, child: details),
              ])
            : SizedBox(
                width: 340,
                child: Column(children: [
                  Padding(padding: const EdgeInsets.all(34), child: avatar),
                  details,
                ]),
              ),
      ),
    );
  }

  /// 自己或对方的一格，铺满或在角上。
  ///
  /// 互换只改位置和大小：两格各有固定的 key，画面组件一直是同一个，不会重建黑一下。
  Widget _buildPane(Size size, _Metrics m,
      {required bool self, required bool big}) {
    final range = _windowRange(size, m);
    final rest = Offset(
      _layout.corner.x < 0 ? range.left : range.right,
      _layout.corner.y < 0 ? range.top : range.bottom,
    );
    final rect =
        big ? Offset.zero & size : (_dragging ?? rest) & m.local;
    final still = big ? !_moving : _dragging != null;
    final radius = BorderRadius.circular(big ? 0 : 14);

    return AnimatedPositioned.fromRect(
      key: ValueKey(self ? 'call_pane_self' : 'call_pane_peer'),
      duration: still ? Duration.zero : const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
      onEnd: () => _moving = false,
      rect: rect,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: radius,
          boxShadow: [
            if (!big)
              const BoxShadow(
                  color: Color(0x66000000),
                  blurRadius: 16,
                  offset: Offset(0, 4)),
          ],
        ),
        child: ClipRRect(
          borderRadius: radius,
          child: Stack(
            fit: StackFit.expand,
            children: [
              _buildContent(m, self: self, big: big),
              if (!big && !self && _remoteLive && _s.reconnecting)
                const ColoredBox(
                  key: ValueKey('call_reconnecting_small'),
                  color: Color(0xA6000000),
                  child: _Spinner(),
                ),
              if (big)
                GestureDetector(
                  key: const ValueKey('call_background'),
                  behavior: HitTestBehavior.opaque,
                  onTap: _onTapBackground,
                )
              else
                _buildWindowTouch(range, rest),
            ],
          ),
        ),
      ),
    );
  }

  /// 一格里的内容。摄像头一关就换成头像，不管这一格在哪。
  Widget _buildContent(_Metrics m, {required bool self, required bool big}) {
    final live = self ? _localLive : _remoteLive;
    final (kind, child) = !_dual && !_localFull
        ? ('stage', _buildAvatarStage(m))
        : live
            ? ('video', self ? widget.localVideo! : widget.remoteVideo!)
            : self && _localOn
                ? (
                    'starting',
                    const ColoredBox(color: Color(0xFF2A3140), child: _Spinner())
                  )
                : ('avatar', _buildAvatar(m, self: self, big: big));
    return AnimatedSwitcher(
      duration: CallVideoView._fade,
      // 换回头像时画面立刻拿掉，不带着最后一帧淡出
      reverseDuration: Duration.zero,
      layoutBuilder: (current, previous) => Stack(
        fit: StackFit.expand,
        children: [...previous, if (current != null) current],
      ),
      child: KeyedSubtree(key: ValueKey(kind), child: child),
    );
  }

  /// 视频通话里没开摄像头的一方：深色底上的头像。小窗的底色浅一点，和大画面分得开。
  Widget _buildAvatar(_Metrics m, {required bool self, required bool big}) {
    final s = _s;
    final name = self ? s.selfName : s.contactName;
    final size = big ? m.avatar : m.local.shortestSide * 0.5;
    return ColoredBox(
      color: Color(big ? 0xFF171C26 : 0xFF343D4F),
      child: Center(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: SkinAvatar(
            seed: self
                ? s.selfSeed ?? name
                : s.avatarSeed ?? '${s.contactId}-$name',
            label: name.isEmpty ? '?' : name.characters.first.toUpperCase(),
            icon: self && name.isEmpty ? Icons.person_rounded : null,
            size: size,
            avatarUrl: self ? s.selfAvatar : s.contactAvatar,
          ),
        ),
      ),
    );
  }

  /// 小窗左上角能到的范围。上方的文字收起后可以贴边；按钮收起了也要让开它们的位置，
  /// 否则点小窗时按钮出来，正好在手指下面。
  Rect _windowRange(Size size, _Metrics m) {
    final belowHeader = _controlsVisible && !m.short && size.width < 800;
    final area = Rect.fromLTRB(
      m.padding.left + 12,
      belowHeader ? m.headerSpace : m.padding.top + 12,
      size.width - m.padding.right - 12,
      size.height - m.bottomSpace,
    );
    return Rect.fromLTRB(
      area.left,
      area.top,
      (area.right - m.local.width).clamp(area.left, double.infinity),
      (area.bottom - m.local.height).clamp(area.top, double.infinity),
    );
  }

  /// 小窗的点击互换和拖动。盖在画面上面，画面组件不跟着它重建。
  Widget _buildWindowTouch(Rect range, Offset rest) => Semantics(
        key: const ValueKey('call_small_window'),
        button: true,
        label: widget.text.t('call_swap_views'),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _swap,
          onPanStart: (_) => setState(() => _dragging = rest),
          onPanUpdate: (d) {
            final p = (_dragging ?? rest) + d.delta;
            setState(() => _dragging = Offset(
                  p.dx.clamp(range.left, range.right),
                  p.dy.clamp(range.top, range.bottom),
                ));
          },
          onPanCancel: () => setState(() => _dragging = null),
          onPanEnd: (d) {
            // 甩出去的算上惯性
            final p =
                (_dragging ?? rest) + d.velocity.pixelsPerSecond * 0.15;
            setState(() {
              _layout.corner = Alignment(
                p.dx < range.center.dx ? -1 : 1,
                p.dy < range.center.dy ? -1 : 1,
              );
              _dragging = null;
            });
            _restartHideTimer();
          },
        ),
      );

  /// 按钮上方的一句话，最要紧的一条。
  String? get _hint {
    if (_s.reconnecting && !(_bigLive && !_layout.swapped)) {
      return widget.text.t('call_reconnecting');
    }
    if (_s.notice != null) return _s.notice;
    if (!_s._connected) return null;
    if (_s.video == CallViewVideo.temporarilyUnavailable &&
        widget.actions.onToggleCamera != null) {
      return widget.text.t('call_video_unavailable');
    }
    if (_localOn && !_s.remoteCameraOn) {
      return widget.text.t('call_remote_camera_off');
    }
    return null;
  }

  Widget _buildBottom(_Metrics m, bool onVideo) {
    final hint = _hint;
    // 不压在小窗上：宽的时候两边都让开，保持居中；窄的时候只让一边，挨着小窗
    final beside = _dual && _layout.corner.y > 0 ? m.local.width + 12 : 0.0;
    final narrow = beside > 0 && !m.short && !m._wide;
    return Positioned(
      left: m.padding.left + 12,
      right: m.padding.right + 12,
      bottom: m.padding.bottom + (m.short ? 14 : 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (hint != null)
            Align(
              alignment: narrow ? Alignment(_layout.corner.x, 0) : Alignment.center,
              heightFactor: 1,
              child: IgnorePointer(
                child: Padding(
                  padding: EdgeInsets.only(
                      bottom: m.short ? 10 : 18,
                      left: narrow && _layout.corner.x > 0 ? 0 : beside,
                      right: narrow && _layout.corner.x < 0 ? 0 : beside),
                  child: ToastCapsule(hint,
                      color: Color(onVideo ? 0xA6000000 : 0x59000000)),
                ),
              ),
            ),
          _fading(
            // 吞掉点击，不能漏到背景上把按钮又收起来
            child: AbsorbPointer(
              absorbing: _buttonsLocked,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: _buttons(m, onVideo),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _buttons(_Metrics m, bool onVideo) {
    final s = _s, a = widget.actions, t = widget.text;
    Widget button(
      IconData icon,
      String key,
      VoidCallback? onTap, {
      bool? active,
      Color? color,
      bool busy = false,
      double? gap,
    }) =>
        Padding(
          padding: EdgeInsets.symmetric(horizontal: gap ?? m.gap / 2),
          child: CallRoundButton(
            icon: icon,
            label: t.t(key),
            showLabel: !m.short,
            onTap: onTap,
            active: active,
            color: color,
            onVideo: onVideo,
            busy: busy,
          ),
        );

    if (s.callState == CallState.incoming &&
        a.onAccept != null &&
        a.onReject != null) {
      return [
        button(Icons.call_end_rounded, 'call_reject', a.onReject,
            color: callRejectColor, gap: 44),
        button(Icons.call_rounded, 'call_answer', a.onAccept,
            color: callAcceptColor, gap: 44),
      ];
    }

    final cameraOn = s.localCamera == CallViewCamera.on;
    final showsCamera =
        a.onToggleCamera != null && s.video != CallViewVideo.unavailable;
    return [
      if (showsCamera)
        button(
          cameraOn ? Icons.videocam_rounded : Icons.videocam_off_rounded,
          'call_camera',
          // 开着或正在打开的随时能关；开着才能在等待时预览
          s.localCamera != CallViewCamera.off ||
                  s.video == CallViewVideo.available
              ? a.onToggleCamera
              : null,
          active: cameraOn,
          busy: s.localCamera == CallViewCamera.starting,
        ),
      if (showsCamera && cameraOn && a.onFlipCamera != null)
        button(Icons.cameraswitch_rounded, 'call_flip', a.onFlipCamera),
      if (a.onToggleMute != null)
        button(s.isMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
            'call_mute', a.onToggleMute,
            active: s.isMuted),
      if (a.onToggleSpeaker != null)
        button(Icons.volume_up_rounded, 'call_speaker', a.onToggleSpeaker,
            active: s.isSpeakerOn),
      if (a.onDevices != null)
        Builder(
          builder: (context) => button(
              Icons.tune_rounded, 'call_devices', () => a.onDevices!(context)),
        ),
      if (a.onToggleFullscreen != null)
        button(
            s.isFullscreen
                ? Icons.fullscreen_exit_rounded
                : Icons.fullscreen_rounded,
            s.isFullscreen ? 'call_exit_fullscreen' : 'call_fullscreen',
            a.onToggleFullscreen),
      if (a.onCollapse != null)
        button(Icons.close_fullscreen_rounded, 'call_collapse', a.onCollapse),
      button(Icons.call_end_rounded, 'call_hangup', a.onHangup, color: callRejectColor),
    ];
  }
}

class _Spinner extends StatelessWidget {
  const _Spinner();

  @override
  Widget build(BuildContext context) => const Center(
        child: SizedBox.square(
          dimension: 22,
          child: CircularProgressIndicator(
              strokeWidth: 2, color: Colors.white70),
        ),
      );
}

const callRejectColor = Color(0xFFEB4B45);
const callAcceptColor = Color(0xFF34C15A);

/// 随可用空间变化的尺寸。
class _Metrics {
  final Size size;
  final EdgeInsets padding;
  const _Metrics(this.size, this.padding);

  /// 手机横屏或很矮的浮层：按钮不带文字，头像和名字左右排。
  bool get short => size.height < 480;
  bool get _wide => size.width >= 600;

  double get avatar => short ? 96 : (_wide ? 136 : 128);
  double get gap => _wide ? 20 : 14;

  /// 名字、时长、emoji 占的高度。
  double get headerSpace => padding.top + (short ? 70 : 150);

  /// 按钮排加上下留白。
  double get bottomSpace =>
      padding.bottom +
      (short ? 14 + CallRoundButton.size + 14 : 24 + CallRoundButton.size + 24 + 20);

  Size get local => short
      ? const Size(152, 114)
      : _wide
          ? const Size(208, 156)
          : const Size(108, 152);
}

/// 通话界面和来电框的圆形按钮。
class CallRoundButton extends StatelessWidget {
  static const double size = 56;

  final IconData icon;
  final String label;
  final bool showLabel;
  final VoidCallback? onTap;

  /// 开关类按钮：开着是白底深色图标。为空的不是开关。
  final bool? active;
  final Color? color;
  final bool onVideo;
  final bool busy;

  const CallRoundButton({
    super.key,
    required this.icon,
    required this.label,
    this.showLabel = true,
    required this.onTap,
    this.active,
    this.color,
    this.onVideo = false,
    this.busy = false,
  });

  @override
  Widget build(BuildContext context) {
    final on = active == true;
    final fill = color ??
        (on
            ? Colors.white
            : onVideo
                ? const Color(0xB3262B35)
                : const Color(0x38FFFFFF));
    final enabled = onTap != null;
    final circle = Material(
      color: fill,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: enabled ? onTap : null,
        customBorder: const CircleBorder(),
        child: SizedBox.square(
          dimension: size,
          child: busy
              ? const Padding(
                  padding: EdgeInsets.all(18),
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Colors.white),
                )
              : Icon(icon,
                  size: 27, color: on ? const Color(0xFF1C2433) : Colors.white),
        ),
      ),
    );
    return Semantics(
      button: true,
      enabled: enabled,
      toggled: active,
      label: label,
      excludeSemantics: true,
      onTap: enabled ? onTap : null,
      child: Opacity(
        opacity: onTap == null && !busy ? 0.4 : 1,
        child: showLabel
            ? SizedBox(
                width: size + 8,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    circle,
                    const SizedBox(height: 7),
                    // 英文、日文比较长，缩小而不是换行
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        label,
                        maxLines: 1,
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          height: 1.3,
                          shadows: onVideo ? _shadow : null,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            : Tooltip(message: label, child: circle),
      ),
    );
  }
}

/// 头像外两圈光晕，等待接听时缓慢起伏，接通后停下。
class CallAvatarHalo extends StatefulWidget {
  final double size;
  final bool pulsing;
  final Widget child;

  const CallAvatarHalo(
      {super.key, required this.size, required this.pulsing, required this.child});

  @override
  State<CallAvatarHalo> createState() => _CallAvatarHaloState();
}

class _CallAvatarHaloState extends State<CallAvatarHalo>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1500));

  bool _running = false;

  void _sync() {
    final run = widget.pulsing && !MediaQuery.disableAnimationsOf(context);
    if (run == _running) return;
    _running = run;
    run
        ? _pulse.repeat(reverse: true)
        : _pulse.animateTo(0, duration: const Duration(milliseconds: 300));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(CallAvatarHalo old) {
    super.didUpdateWidget(old);
    if (old.pulsing != widget.pulsing) _sync();
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _pulse,
        builder: (context, child) {
          final t = Curves.easeInOut.transform(_pulse.value);
          return DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                    color: const Color(0x1FFFFFFF), spreadRadius: 26 + 8 * t),
                BoxShadow(
                    color: const Color(0x29FFFFFF), spreadRadius: 13 + 5 * t),
              ],
            ),
            child: child,
          );
        },
        child: widget.child,
      );
}

/// 收起后的通话条：对方名字、时长、静音、挂断，点其余位置展开。
class CallCompactBar extends StatelessWidget {
  static const double height = 48;

  final CallViewState state;
  final AppText text;
  final VoidCallback onExpand;
  final VoidCallback onToggleMute;
  final VoidCallback onHangup;

  const CallCompactBar({
    super.key,
    required this.state,
    required this.text,
    required this.onExpand,
    required this.onToggleMute,
    required this.onHangup,
  });

  @override
  Widget build(BuildContext context) {
    final s = state;
    Widget button(IconData icon, String key, VoidCallback onTap,
            {Color color = const Color(0x33FFFFFF),
            Color iconColor = Colors.white,
            bool? toggled}) =>
        Semantics(
          toggled: toggled,
          child: IconButton(
            tooltip: text.t(key),
            onPressed: onTap,
            icon: Icon(icon, size: 18, color: iconColor),
            style: IconButton.styleFrom(
              backgroundColor: color,
              fixedSize: const Size.square(32),
              minimumSize: const Size.square(32),
              padding: EdgeInsets.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        );

    final status = Text(
      s.statusText,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(
          color: Colors.white, fontSize: 13, fontFeatures: _tabular),
    );
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.2,
      child: Material(
        child: Ink(
          height: height,
          decoration:
              BoxDecoration(gradient: LinearGradient(colors: callBackground(s))),
          child: InkWell(
            onTap: onExpand,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  SkinAvatar(
                    seed: s.avatarSeed ?? '${s.contactId}-${s.contactName}',
                    label: s.contactName.isEmpty
                        ? '?'
                        : s.contactName.characters.first.toUpperCase(),
                    size: 30,
                    avatarUrl: s.contactAvatar,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Row(children: [
                      Flexible(
                        child: Text(
                          s.contactName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                              fontWeight: FontWeight.w600),
                        ),
                      ),
                      const SizedBox(width: 10),
                      // 等待时的文字可能很长；时长很短，不和名字分宽度
                      if (s._waiting) Flexible(child: status) else status,
                      if (s.reconnecting) ...[
                        const SizedBox(width: 10),
                        Flexible(
                          child: Text(
                            text.t('call_reconnecting'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white, fontSize: 13),
                          ),
                        ),
                      ],
                      if (s.localCamera == CallViewCamera.on) ...[
                        const SizedBox(width: 10),
                        Icon(Icons.videocam_rounded,
                            size: 18,
                            color: Colors.white,
                            semanticLabel: text.t('call_camera')),
                      ],
                    ]),
                  ),
                  const SizedBox(width: 10),
                  button(s.isMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                      'call_mute', onToggleMute,
                      color: s.isMuted ? Colors.white : const Color(0x33FFFFFF),
                      iconColor:
                          s.isMuted ? const Color(0xFF1C2433) : Colors.white,
                      toggled: s.isMuted),
                  const SizedBox(width: 8),
                  button(Icons.call_end_rounded, 'call_hangup', onHangup,
                      color: callRejectColor),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
