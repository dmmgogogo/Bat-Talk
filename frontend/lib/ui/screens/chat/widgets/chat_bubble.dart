// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../../theme/app_skin.dart';
import '../../../theme/tg_chat_metrics.dart';

/// 单聊、群聊、外观预览共用的气泡：形状、底色、正文加时间的排版。尺寸见 tg_chat_metrics.dart。

/// 气泡在一串连发消息里的位置：[first] 是这一串的第一条，[last] 是最后一条（带尾巴）。
typedef BubbleRun = ({bool first, bool last});

const BubbleRun kSingleBubble = (first: true, last: true);

/// 圆角气泡，尾巴画在外框外面，不占排版宽度。
class ChatBubbleBorder extends ShapeBorder {
  const ChatBubbleBorder({
    required this.isMine,
    this.run = kSingleBubble,
    this.radius,
    this.side = BorderSide.none,
  });

  final bool isMine;
  final BubbleRun run;

  /// 默认 [TgChat.bubbleRadius]。
  final double? radius;
  final BorderSide side;

  @override
  EdgeInsetsGeometry get dimensions => EdgeInsets.zero;

  /// 按尾巴在左边画，自己发的左右翻转。
  Path _path(Rect rect) {
    final w = rect.width, h = rect.height;
    final r = math.min(radius ?? TgChat.bubbleRadius, math.min(w, h) / 2);
    final joined = math.min(TgChat.bubbleJoinedRadius, r);
    final top = run.first ? r : joined;
    final bottom = run.last ? 0.0 : joined;
    final path = Path()..moveTo(0, top);
    path.arcToPoint(Offset(top, 0), radius: Radius.circular(top));
    path.lineTo(w - r, 0);
    path.arcToPoint(Offset(w, r), radius: Radius.circular(r));
    path.lineTo(w, h - r);
    path.arcToPoint(Offset(w - r, h), radius: Radius.circular(r));
    if (run.last) {
      path
        ..lineTo(14, h)
        ..quadraticBezierTo(10, h - 0.3, 7, h - 3)
        ..quadraticBezierTo(2, h, -TgChat.tail, h)
        ..quadraticBezierTo(0, h - 4, 0, h - 8);
    } else {
      path
        ..lineTo(bottom, h)
        ..arcToPoint(Offset(0, h - bottom), radius: Radius.circular(bottom));
    }
    path.close();
    final matrix = isMine
        ? (Matrix4.translationValues(rect.right, rect.top, 0)
          ..multiply(Matrix4.diagonal3Values(-1, 1, 1)))
        : Matrix4.translationValues(rect.left, rect.top, 0);
    return path.transform(matrix.storage);
  }

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) => _path(rect);

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) => _path(rect);

  @override
  void paint(Canvas canvas, Rect rect, {TextDirection? textDirection}) {
    if (side.style == BorderStyle.none || side.width == 0) return;
    canvas.drawPath(_path(rect), side.toPaint()..style = PaintingStyle.stroke);
  }

  @override
  ShapeBorder scale(double t) => ChatBubbleBorder(
      isMine: isMine, run: run, 
      radius: (radius ?? TgChat.bubbleRadius) * t, side: side.scale(t));

  @override
  bool operator ==(Object other) =>
      other is ChatBubbleBorder &&
      other.isMine == isMine &&
      other.run == run &&
      other.radius == radius &&
      other.side == side;

  @override
  int get hashCode => Object.hash(isMine, run, radius, side);
}

/// 气泡的底色、描边和投影，颜色跟皮肤走。
Decoration chatBubbleDecoration(BuildContext context,
    {required bool isMine, BubbleRun run = kSingleBubble}) {
  final theme = Theme.of(context);
  final meta = theme.extension<ChatBubbleMeta>();
  final border = isMine ? meta?.sentBorderColor : meta?.receivedBorderColor;
  return ShapeDecoration(
    color: (isMine ? meta?.sentBgColor : meta?.receivedBgColor) ??
        theme.colorScheme.surfaceContainerHighest,
    shadows: isMine ? meta?.sentShadow : meta?.receivedShadow,
    shape: ChatBubbleBorder(
      isMine: isMine,
      run: run,
      side: border != null
          ? BorderSide(color: border, width: 0.8)
          : BorderSide(color: TgChatColors.of(context).bubbleEdge, width: 0.5),
    ),
  );
}

/// 气泡里的字色：正文、时间。
({Color text, Color meta}) chatBubbleColors(BuildContext context,
    {required bool isMine}) {
  final theme = Theme.of(context);
  final meta = theme.extension<ChatBubbleMeta>();
  return (
    text: (isMine ? meta?.sentTextColor : meta?.receivedTextColor) ??
        theme.colorScheme.onSurface,
    meta: (isMine ? meta?.sentMetaColor : meta?.receivedMetaColor) ??
        theme.colorScheme.onSurfaceVariant,
  );
}

/// 时间，自己发的后面有勾：单勾 = 已发送，双勾 = 已读。
class ChatBubbleTime extends StatelessWidget {
  const ChatBubbleTime({
    super.key,
    required this.time,
    required this.color,
    this.read,
    this.note,
  });

  final String time;
  final Color color;

  /// 为空时不画勾。
  final bool? read;

  /// 时间前面的补充，例如「3 人已读」。
  final String? note;

  @override
  Widget build(BuildContext context) {
    final style =
        TextStyle(fontSize: TgChat.timeSize, height: 1.2, color: color);
    // 字号很大时比气泡还宽，整体缩小
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerRight,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (note != null)
          Padding(
            padding: const EdgeInsets.only(right: 5),
            child: Text(note!, style: style),
          ),
        Text(time, style: style),
        if (read != null) ...[
          const SizedBox(width: 2),
          Icon(read! ? Icons.done_all : Icons.done, size: 14, color: color),
        ],
      ]),
    );
  }
}

/// 图片、贴纸右下角的时间胶囊，放在 Stack 里。
class ChatBubbleTimeOverlay extends StatelessWidget {
  const ChatBubbleTimeOverlay({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Positioned(
        left: TgChat.overlayInset,
        right: TgChat.overlayInset,
        bottom: TgChat.overlayInset,
        child: Align(
          alignment: Alignment.bottomRight,
          child: Container(
            constraints: const BoxConstraints(minHeight: TgChat.overlayHeight),
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(TgChat.overlayHeight / 2),
            ),
            child: Center(widthFactor: 1, heightFactor: 1, child: child),
          ),
        ),
      );
}

/// 图片气泡：外面一圈气泡底色，图片按气泡形状裁切。
class ChatImageBubble extends StatelessWidget {
  const ChatImageBubble({
    super.key,
    required this.isMine,
    this.run = kSingleBubble,
    required this.child,
  });

  final bool isMine;
  final BubbleRun run;
  final Widget child;

  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: chatBubbleDecoration(context, isMine: isMine, run: run),
        child: Padding(
          padding: const EdgeInsets.all(TgChat.imageBorder),
          child: ClipPath(
            clipper: ShapeBorderClipper(
              shape: ChatBubbleBorder(
                isMine: isMine,
                run: run,
                radius: TgChat.bubbleRadius - TgChat.imageBorder,
              ),
            ),
            child: child,
          ),
        ),
      );
}

/// 群里别人的名字，右边可以带身份标签。
class ChatBubbleSender extends StatelessWidget {
  const ChatBubbleSender(
      {super.key, required this.name, required this.color, this.tag});

  final String name;
  final Color color;
  final Widget? tag;

  @override
  Widget build(BuildContext context) => Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: TgChat.senderSize,
                  height: TgChat.senderLine / TgChat.senderSize,
                  fontWeight: FontWeight.w600,
                  color: color),
            ),
          ),
          if (tag != null)
            Padding(padding: const EdgeInsets.only(left: 16), child: tag),
        ],
      );
}

/// 群主、管理员的小标签。
class RoleTag extends StatelessWidget {
  const RoleTag({
    super.key,
    required this.label,
    required this.owner,
    this.height = TgChat.tagHeight,
  });

  final String label;
  final bool owner;
  final double height;

  @override
  Widget build(BuildContext context) {
    final colors = TgChatColors.of(context);
    final color = owner ? colors.owner : colors.admin;
    return Container(
      height: height,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: TgChat.tagPadding),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(height / 2),
      ),
      child: Text(label,
          maxLines: 1,
          textScaler: TextScaler.noScaling,
          style: TextStyle(
              fontSize: TgChat.tagTextSize, height: 1.2, color: color)),
    );
  }
}

/// 文字气泡：时间跟在最后一行后面，放不下就另起一行。
class ChatTextBubble extends StatelessWidget {
  const ChatTextBubble({
    super.key,
    required this.text,
    required this.isMine,
    required this.time,
    this.run = kSingleBubble,
    this.sender,
    this.muted = false,
  });

  final String text;
  final bool isMine;
  final Widget time;
  final BubbleRun run;
  final Widget? sender;

  /// 占位文字（已撤回、不可信的附件），用灰色斜体。
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final colors = chatBubbleColors(context, isMine: isMine);
    return DecoratedBox(
      decoration: chatBubbleDecoration(context, isMine: isMine, run: run),
      child: _BubbleLayout(
        timeRight: isMine ? TgChat.checkRight : TgChat.timeRight,
        sender: sender,
        time: time,
        body: Text(
          text,
          textWidthBasis: TextWidthBasis.longestLine,
          style: TextStyle(
            fontSize: TgChat.message,
            height: TgChat.messageHeight,
            leadingDistribution: TextLeadingDistribution.even,
            color: muted ? colors.meta : colors.text,
            fontStyle: muted ? FontStyle.italic : null,
          ),
        ),
      ),
    );
  }
}

enum _Slot { sender, body, time }

class _BubbleLayout
    extends SlottedMultiChildRenderObjectWidget<_Slot, RenderBox> {
  const _BubbleLayout({
    required this.timeRight,
    required this.sender,
    required this.body,
    required this.time,
  });

  final double timeRight;
  final Widget? sender;
  final Widget body;
  final Widget time;

  @override
  Iterable<_Slot> get slots => _Slot.values;

  @override
  Widget? childForSlot(_Slot slot) => switch (slot) {
        _Slot.sender => sender,
        _Slot.body => body,
        _Slot.time => time,
      };

  @override
  _RenderBubble createRenderObject(BuildContext context) =>
      _RenderBubble(timeRight);

  @override
  void updateRenderObject(BuildContext context, _RenderBubble renderObject) =>
      renderObject.timeRight = timeRight;
}

class _RenderBubble extends RenderBox
    with SlottedContainerRenderObjectMixin<_Slot, RenderBox> {
  _RenderBubble(this._timeRight);

  /// 标签比正文更靠近气泡右边。
  static const double _senderRight = 5;

  /// 从右往左写的文字，最后一行的末端在左边，时间一律另起一行。
  static final _rtl = RegExp(r'[\u0590-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFC]');

  double _timeRight;
  set timeRight(double value) {
    if (_timeRight == value) return;
    _timeRight = value;
    markNeedsLayout();
  }

  RenderBox? get _sender => childForSlot(_Slot.sender);
  RenderBox get _body => childForSlot(_Slot.body)!;
  RenderBox get _time => childForSlot(_Slot.time)!;

  /// 最后一行文字的右端；算不出来时按占满一行处理。
  double _lastLineEnd() {
    RenderObject? node = _body;
    while (node != null && node is! RenderParagraph) {
      RenderObject? next;
      node.visitChildren((child) => next ??= child);
      node = next;
    }
    if (node is! RenderParagraph) return double.infinity;
    final text = node.text.toPlainText();
    if (_rtl.hasMatch(text)) return double.infinity;
    return node
        .getOffsetForCaret(TextPosition(offset: text.length), Rect.zero)
        .dx;
  }

  static void _place(RenderBox child, double x, double y) =>
      (child.parentData! as BoxParentData).offset = Offset(x, y);

  @override
  void performLayout() {
    final x = TgChat.bubblePaddingX, y = TgChat.bubblePaddingY;
    final max = constraints.maxWidth;
    final loose = BoxConstraints(maxWidth: math.max(0, max - x * 2));
    _body.layout(loose, parentUsesSize: true);
    _time.layout(loose, parentUsesSize: true);
    final body = _body.size, time = _time.size;
    final inline =
        x + _lastLineEnd() + TgChat.timeGap + time.width + _timeRight;
    final fits = inline <= max;
    var width = math.max(
        body.width + x * 2, fits ? inline : x + time.width + _timeRight);
    final sender = _sender;
    var top = y;
    if (sender != null) {
      width = math.max(
          width,
          x +
              sender.getMaxIntrinsicWidth(double.infinity).ceilToDouble() +
              _senderRight);
    }
    width = constraints.constrainWidth(width);
    if (sender != null) {
      sender.layout(
          BoxConstraints.tightFor(width: math.max(0, width - x - _senderRight)),
          parentUsesSize: true);
      _place(sender, x, y);
      top += sender.size.height;
    }
    _place(_body, x, top);
    final bottom =
        top + math.max(body.height, time.height) + (fits ? 0 : time.height);
    _place(_time, width - _timeRight - time.width, bottom - time.height);
    size = constraints.constrain(Size(width, bottom + y));
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    for (final child in children) {
      context.paintChild(
          child, offset + (child.parentData! as BoxParentData).offset);
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    for (final child in children.toList().reversed) {
      final hit = result.addWithPaintOffset(
        offset: (child.parentData! as BoxParentData).offset,
        position: position,
        hitTest: (result, p) => child.hitTest(result, position: p),
      );
      if (hit) return true;
    }
    return false;
  }
}
