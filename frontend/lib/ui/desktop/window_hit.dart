import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// 窗口顶部条里按下的位置上是什么，由 MainFlutterWindow 问：输入框里拖动是选字，不拖窗口；
/// 双击按钮不缩放窗口。
enum WindowHit { blank, control, text }

const _channel = MethodChannel('bat_talk/window');

/// 比这个高的点按区是整页的（点空白收键盘），不算按钮。
const double _maxControlHeight = 80;

WindowHit windowHitAt(int viewId, Offset position) {
  final result = HitTestResult();
  WidgetsBinding.instance.hitTestInView(result, position, viewId);
  for (final entry in result.path) {
    final target = entry.target;
    if (target is RenderEditable) return WindowHit.text;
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

/// 外壳挂载时调用。
void answerWindowHits(int viewId) =>
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'target') throw MissingPluginException();
      final [x, y] = (call.arguments as List).cast<num>();
      return windowHitAt(viewId, Offset(x.toDouble(), y.toDouble())).name;
    });
