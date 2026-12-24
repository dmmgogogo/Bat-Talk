// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:collection';
import 'package:flutter/foundation.dart';
import 'package:logger/logger.dart';

/// 内存环形日志缓冲区
///
/// 两种方式捕获日志（双保险）：
/// 1. Zone 拦截 print()（debug 模式有效）
/// 2. 自定义 LogOutput 直接写入（profile/release 模式也有效）
///
/// 真机上可通过 DebugLogScreen 查看。
class DebugLogBuffer {
  DebugLogBuffer._();
  static final DebugLogBuffer instance = DebugLogBuffer._();

  /// 最大保留条数（防止内存溢出）
  static const int maxEntries = 2000;

  final _entries = Queue<LogEntry>();
  final _listeners = <void Function()>[];

  /// 所有日志条目
  List<LogEntry> get entries => _entries.toList();

  /// 当前条目数
  int get length => _entries.length;

  /// 添加一条日志
  void add(String line) {
    final entry = LogEntry(
      time: DateTime.now(),
      message: _stripAnsi(line),
    );

    _entries.addLast(entry);

    // 超出上限丢弃最旧的
    while (_entries.length > maxEntries) {
      _entries.removeFirst();
    }

    // 通知监听者
    for (final listener in _listeners) {
      listener();
    }
  }

  /// 清空所有日志
  void clear() {
    _entries.clear();
    for (final listener in _listeners) {
      listener();
    }
  }

  /// 注册监听（新日志到达时回调）
  void addListener(void Function() listener) {
    _listeners.add(listener);
  }

  /// 移除监听
  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  /// 导出为纯文本（用于复制/分享）
  String export() {
    final buffer = StringBuffer();
    for (final entry in _entries) {
      buffer.writeln('[${_formatTime(entry.time)}] ${entry.message}');
    }
    return buffer.toString();
  }

  /// 去除 ANSI 颜色转义码
  static String _stripAnsi(String text) {
    // 匹配 \e[...m 或 \^[[...m 等常见 ANSI 转义序列
    return text
        .replaceAll(RegExp(r'\x1B\[[0-9;]*m'), '')
        .replaceAll(RegExp(r'\\\^\[\[[0-9;]*m'), '')
        .replaceAll(RegExp(r'\^?\[{1,2}[0-9;]*[a-zA-Z]'), '');
  }

  static String _formatTime(DateTime time) {
    final h = time.hour.toString().padLeft(2, '0');
    final m = time.minute.toString().padLeft(2, '0');
    final s = time.second.toString().padLeft(2, '0');
    final ms = time.millisecond.toString().padLeft(3, '0');
    return '$h:$m:$s.$ms';
  }
}

/// 单条日志
class LogEntry {
  final DateTime time;
  final String message;

  const LogEntry({required this.time, required this.message});
}

/// 自定义 LogOutput：写入内存缓冲区，并在 debug 时同时输出到控制台
///
/// 用法：在 main() 中调用 `BufferedLogOutput.install()` 即可。
/// 之后所有 `Logger()` 创建的实例都会自动使用此 Output。
class BufferedLogOutput extends LogOutput {
  BufferedLogOutput._();
  static final BufferedLogOutput _instance = BufferedLogOutput._();

  /// 安装：让后续所有 Logger() 实例使用此 Output
  ///
  /// 通过替换 Logger 的默认构造行为实现。
  /// 返回 LogOutput 实例，可传给 Logger(output: ...)。
  static LogOutput get instance => _instance;

  @override
  void output(OutputEvent event) {
    for (final line in event.lines) {
      DebugLogBuffer.instance.add(line);
      if (kDebugMode) {
        debugPrint(line); // 开发时同时输出到控制台，便于 flutter run / Xcode 看 log
      }
    }
  }
}

/// 创建带缓冲输出的 Logger（替代直接 Logger()）
///
/// 用法：将所有 `Logger()` 替换为 `createLogger()`
/// 或者在构造时指定 `Logger(output: BufferedLogOutput.instance)`
Logger createLogger() {
  return Logger(
    printer: CompactLogPrinter(),
    output: BufferedLogOutput.instance,
  );
}

/// 紧凑日志格式：`YYYY-M-D HH:mm:ss [I] message`
class CompactLogPrinter extends LogPrinter {
  @override
  List<String> log(LogEvent event) {
    final now = DateTime.now();
    final h = now.hour.toString().padLeft(2, '0');
    final m = now.minute.toString().padLeft(2, '0');
    final s = now.second.toString().padLeft(2, '0');
    final ts = '${now.year}-${now.month}-${now.day} $h:$m:$s';
    final level = _levelTag(event.level);
    final lines = <String>[];

    final text = event.message.toString();
    for (final line in text.split('\n')) {
      if (line.trim().isEmpty) continue;
      lines.add('$ts [$level] $line');
    }

    if (event.error != null) {
      lines.add('$ts [$level] error: ${event.error}');
    }
    if (event.stackTrace != null) {
      for (final line in event.stackTrace.toString().split('\n')) {
        if (line.trim().isEmpty) continue;
        lines.add('$ts [$level] $line');
      }
    }

    if (lines.isEmpty) {
      lines.add('$ts [$level]');
    }
    return lines;
  }

  String _levelTag(Level level) {
    switch (level) {
      case Level.trace:
        return 'T';
      case Level.debug:
        return 'D';
      case Level.info:
        return 'I';
      case Level.warning:
        return 'W';
      case Level.error:
        return 'E';
      case Level.fatal:
        return 'F';
      default:
        return '?';
    }
  }
}
