import 'dart:collection';

/// 内存环形日志缓冲区
///
/// 在 main() 中通过 Zone 拦截所有 print() 输出并存入缓冲区，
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
