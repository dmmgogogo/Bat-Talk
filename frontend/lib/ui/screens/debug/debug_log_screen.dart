import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../utils/debug_log_buffer.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';

/// 调试日志查看器
class DebugLogScreen extends ConsumerStatefulWidget {
  const DebugLogScreen({super.key});

  @override
  ConsumerState<DebugLogScreen> createState() => _DebugLogScreenState();
}

class _DebugLogScreenState extends ConsumerState<DebugLogScreen> {
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _filterController = TextEditingController();
  String _filter = '';
  bool _autoScroll = true;
  bool _paused = false;

  @override
  void initState() {
    super.initState();
    DebugLogBuffer.instance.addListener(_onNewLog);
  }

  @override
  void dispose() {
    DebugLogBuffer.instance.removeListener(_onNewLog);
    _scrollController.dispose();
    _filterController.dispose();
    super.dispose();
  }

  void _onNewLog() {
    if (_paused) return;
    if (mounted) {
      setState(() {});
      if (_autoScroll) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scrollController.hasClients) {
            _scrollController.jumpTo(
              _scrollController.position.maxScrollExtent,
            );
          }
        });
      }
    }
  }

  List<LogEntry> get _filteredEntries {
    final all = DebugLogBuffer.instance.entries;
    if (_filter.isEmpty) return all;
    final lower = _filter.toLowerCase();
    return all.where((e) => e.message.toLowerCase().contains(lower)).toList();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));
    final entries = _filteredEntries;

    return Scaffold(
      appBar: AppBar(
        title: Text('${text.t('debug_log')} (${entries.length})'),
        actions: [
          // 暂停/继续
          IconButton(
            icon: Icon(_paused ? Icons.play_arrow : Icons.pause),
            tooltip: _paused ? text.t('debug_resume') : text.t('debug_pause'),
            onPressed: () => setState(() => _paused = !_paused),
          ),
          // 自动滚动
          IconButton(
            icon: Icon(
              Icons.vertical_align_bottom,
              color: _autoScroll ? theme.colorScheme.primary : null,
            ),
            tooltip: text.t('debug_auto_scroll'),
            onPressed: () => setState(() => _autoScroll = !_autoScroll),
          ),
          // 复制全部
          IconButton(
            icon: const Icon(Icons.copy),
            tooltip: text.t('debug_copy'),
            onPressed: () {
              final exported = DebugLogBuffer.instance.export();
              Clipboard.setData(ClipboardData(text: exported));
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(text.t('debug_copied')),
                  duration: const Duration(seconds: 1),
                ),
              );
            },
          ),
          // 清空
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: text.t('debug_clear'),
            onPressed: () {
              DebugLogBuffer.instance.clear();
              setState(() {});
            },
          ),
        ],
      ),
      body: Column(
        children: [
          // 搜索/过滤栏
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: TextField(
              controller: _filterController,
              decoration: InputDecoration(
                hintText: text.t('debug_filter_hint'),
                prefixIcon: const Icon(Icons.search, size: 20),
                suffixIcon: _filter.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () {
                          _filterController.clear();
                          setState(() => _filter = '');
                        },
                      )
                    : null,
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              style: const TextStyle(fontSize: 13),
              onChanged: (v) => setState(() => _filter = v),
            ),
          ),

          // 日志列表
          Expanded(
            child: entries.isEmpty
                ? Center(
                    child: Text(
                      text.t('debug_empty'),
                      style: theme.textTheme.bodyLarge?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: _scrollController,
                    itemCount: entries.length,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    itemBuilder: (context, index) {
                      final entry = entries[index];
                      return _buildLogLine(entry, theme);
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildLogLine(LogEntry entry, ThemeData theme) {
    // 根据内容着色
    final color = _getLogColor(entry.message, theme);
    final time = _formatTime(entry.time);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 0.5),
      child: GestureDetector(
        onLongPress: () {
          Clipboard.setData(ClipboardData(text: entry.message));
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Copied'),
              duration: Duration(milliseconds: 800),
            ),
          );
        },
        child: RichText(
          text: TextSpan(
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 11,
              height: 1.4,
            ),
            children: [
              TextSpan(
                text: '$time ',
                style: TextStyle(
                  color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
                ),
              ),
              TextSpan(
                text: entry.message,
                style: TextStyle(color: color),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Color _getLogColor(String msg, ThemeData theme) {
    if (msg.contains('❌') || msg.contains('Error') || msg.contains('error') || msg.contains('SEVERE')) {
      return Colors.redAccent;
    }
    if (msg.contains('⚠') || msg.contains('Warn') || msg.contains('warn')) {
      return Colors.orangeAccent;
    }
    if (msg.contains('✅') || msg.contains('成功') || msg.contains('success')) {
      return Colors.greenAccent;
    }
    if (msg.contains('💡') || msg.contains('INFO') || msg.contains('info')) {
      return Colors.lightBlueAccent;
    }
    if (msg.contains('┌') || msg.contains('└') || msg.contains('├') || msg.contains('│')) {
      return theme.colorScheme.onSurface.withValues(alpha: 0.4);
    }
    return theme.colorScheme.onSurface.withValues(alpha: 0.75);
  }

  String _formatTime(DateTime t) {
    final h = t.hour.toString().padLeft(2, '0');
    final m = t.minute.toString().padLeft(2, '0');
    final s = t.second.toString().padLeft(2, '0');
    return '$h:$m:$s';
  }
}
