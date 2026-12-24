// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// 窗口顶部条里按下的位置上是什么，由 MainFlutterWindow 问。
enum WindowHit {
  /// 能拖窗口，双击缩放。
  blank,

  /// 按钮：能拖窗口，双击不缩放。
  control,

  /// 自己要用拖动的：分隔线、滚动条、通话小窗。
  drag,

  /// 输入框，拖动是选字。
  text,
}

const _channel = MethodChannel('bat_talk/window');

/// 比这个高的点按区是整页的（点空白收键盘），不算按钮。
const double _maxControlHeight = 80;

/// 只能沿一个方向拖的，窄成一条才算拖动控件（分隔线）。列表也带这种手势，但鼠标拖不动它。
const double _maxHandleWidth = 20;

WindowHit windowHitAt(int viewId, Offset position) {
  final result = HitTestResult();
  WidgetsBinding.instance.hitTestInView(result, position, viewId);
  for (final entry in result.path) {
    final target = entry.target;
    if (target is RenderEditable) return WindowHit.text;
    if (target is RenderCustomPaint && entry is BoxHitTestEntry) {
      final painter = target.foregroundPainter;
      if (painter is ScrollbarPainter &&
          painter.hitTestInteractive(
              entry.localPosition, PointerDeviceKind.mouse)) {
        return WindowHit.drag;
      }
    }
    if (target is RenderSemanticsGestureHandler && _dragsByMouse(target)) {
      return WindowHit.drag;
    }
    // GestureDetector 是前一种，InkWell 和各种按钮是后一种
    final tappable = switch (target) {
      RenderSemanticsGestureHandler() => target.onTap != null,
      RenderSemanticsAnnotations() => target.properties.onTap != null,
      _ => false,
    };
    if (tappable &&
        (target as RenderBox).size.height <= _maxControlHeight) {
      return WindowHit.control;
    }
  }
  return WindowHit.blank;
}

bool _dragsByMouse(RenderSemanticsGestureHandler target) {
  final horizontal = target.onHorizontalDragUpdate != null;
  final vertical = target.onVerticalDragUpdate != null;
  return horizontal && vertical ||
      (horizontal || vertical) && target.size.shortestSide <= _maxHandleWidth;
}

int? _pressed;
bool _installed = false;

/// 应用启动时调用一次，登录前的页面也要用。
void answerWindowHits() {
  if (_installed) return;
  _installed = true;
  GestureBinding.instance.pointerRouter.addGlobalRoute((event) {
    if (event is PointerDownEvent) {
      _pressed = event.pointer;
    } else if ((event is PointerUpEvent || event is PointerCancelEvent) &&
        event.pointer == _pressed) {
      _pressed = null;
    }
  });
  _channel.setMethodCallHandler((call) async {
    switch (call.method) {
      case 'target':
        final view = WidgetsBinding.instance.platformDispatcher.implicitView;
        if (view == null) return WindowHit.blank.name;
        final [x, y] = (call.arguments as List).cast<num>();
        return windowHitAt(view.viewId, Offset(x.toDouble(), y.toDouble()))
            .name;
      case 'cancel':
        // 改成拖窗口了：这次按下作废，之后的松开不会再算成点击
        if (_pressed case final pointer?) {
          GestureBinding.instance.cancelPointer(pointer);
        }
        return null;
    }
    throw MissingPluginException();
  });
}
