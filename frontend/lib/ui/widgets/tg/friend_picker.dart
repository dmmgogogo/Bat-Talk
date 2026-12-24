// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../models/friend_model.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/contact_avatar_seed.dart';
import '../../../providers/contact_key_provider.dart';
import '../../../providers/friend_provider.dart';
import '../../../utils/last_seen.dart';
import '../../../utils/name_index.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../theme/tg_metrics.dart';
import '../empty_state.dart';
import '../settings/settings_list.dart' show kSettingsContentWidth;
import '../sonar/skin_avatar.dart';
import 'tg_widgets.dart';

/// 选好友：顶部输入框里显示已选的人，下面按首字母分组，右侧字母索引。
/// 建群和邀请好友共用。[friends] 只能是已经是好友的人。
class FriendPicker extends ConsumerStatefulWidget {
  const FriendPicker({
    super.key,
    required this.friends,
    required this.selected,
    required this.onToggle,
    this.memberIds = const {},
  });

  final List<Friend> friends;
  final Set<int> selected;

  /// 为空时不能改。
  final ValueChanged<int>? onToggle;

  /// 已经在群里的人，显示出来但不能选。
  final Set<int> memberIds;

  @override
  ConsumerState<FriendPicker> createState() => _FriendPickerState();
}

class _FriendPickerState extends ConsumerState<FriendPicker> {
  final _search = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();

  @override
  void dispose() {
    _search.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  String get _query => _search.text.trim().toLowerCase();

  static String _seed(Friend f) => contactAvatarSeed(f.userId, f.username);

  /// 按首字母分组，「#」在最后；组内按名字排。
  Map<String, List<Friend>> _sections() {
    final query = _query;
    final shown = [
      for (final f in widget.friends)
        if (query.isEmpty ||
            f.displayName.toLowerCase().contains(query) ||
            f.username.toLowerCase().contains(query))
          f
    ]..sort((a, b) =>
        a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase()));
    final groups = <String, List<Friend>>{};
    for (final f in shown) {
      (groups[nameIndexLetter(f.displayName)] ??= []).add(f);
    }
    int rank(String letter) => letter == '#' ? 0xFFFF : letter.codeUnitAt(0);
    return {
      for (final letter in groups.keys.toList()
        ..sort((a, b) => rank(a).compareTo(rank(b))))
        letter: groups[letter]!
    };
  }

  bool _selectable(Friend f) =>
      !widget.memberIds.contains(f.userId) &&
      !ref.read(contactKeyStateProvider(f.userId)).blocked;

  /// 键盘回车：选中搜到的第一个还没选的人，接着输入下一个。
  void _submit() {
    if (_query.isNotEmpty) {
      for (final f in _sections().values.expand((list) => list)) {
        if (_selectable(f) && !widget.selected.contains(f.userId)) {
          widget.onToggle?.call(f.userId);
          _search.clear();
          setState(() {});
          break;
        }
      }
    }
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    final sections = _sections();
    final headerHeight = Tg.scaled(context, Tg.sectionHeader);
    final rowHeight = TgPersonRow.height(context);
    final items = <(String?, Friend?, bool)>[];
    final offsets = <String, double>{};
    var offset = 0.0;
    for (final MapEntry(key: letter, value: friends) in sections.entries) {
      offsets[letter] = offset;
      items.add((letter, null, false));
      for (final (i, f) in friends.indexed) {
        items.add((null, f, i < friends.length - 1));
      }
      offset += headerHeight + rowHeight * friends.length;
    }
    return LayoutBuilder(builder: (context, constraints) {
      // 右栏很宽时内容居中
      final side =
          math.max(0.0, (constraints.maxWidth - kSettingsContentWidth) / 2 - Tg.side);
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: side),
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
                Tg.side, 6, Tg.side, Tg.headerBottom - 2),
            child: _tokenField(context, text),
          ),
          Expanded(
            child: items.isEmpty
                ? SingleChildScrollView(
                    child: EmptyState(
                      icon: Icons.search_rounded,
                      title: text.t('search_no_results'),
                      topOffset: 48,
                    ),
                  )
                : Stack(children: [
                    ListView.builder(
                      controller: _scroll,
                      padding: EdgeInsets.only(
                          bottom: MediaQuery.paddingOf(context).bottom + 16),
                      itemCount: items.length,
                      // 高度固定，字母索引才能直接算出位置
                      itemExtentBuilder: (i, _) => i >= items.length
                          ? null
                          : items[i].$1 != null
                              ? headerHeight
                              : rowHeight,
                      itemBuilder: (context, i) {
                        final (letter, friend, divider) = items[i];
                        return letter != null
                            ? _header(context, letter)
                            : _row(friend!, text, divider);
                      },
                    ),
                    if (sections.length > 1)
                      Positioned(
                        right: 0,
                        top: 0,
                        bottom: 0,
                        child: _IndexBar(
                          letters: offsets.keys.toList(),
                          onLetter: (letter) => _scroll.jumpTo(math.min(
                              offsets[letter]!,
                              _scroll.position.maxScrollExtent)),
                        ),
                      ),
                  ]),
          ),
        ]),
      );
    });
  }

  Widget _header(BuildContext context, String letter) => Semantics(
        header: true,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Tg.side, 6, Tg.side, 0),
          child: Text(letter,
              style: TextStyle(
                  fontSize: Tg.sectionTextSize,
                  height: 1.2, letterSpacing: 0,
                  color: Theme.of(context)
                      .colorScheme
                      .onSurface
                      .withValues(alpha: 0.6))),
        ),
      );

  /// 每行只监听自己的公钥状态。
  Widget _row(Friend f, AppText text, bool divider) => Consumer(
        key: ValueKey(f.userId),
        builder: (context, ref, _) {
          final cs = Theme.of(context).colorScheme;
          final member = widget.memberIds.contains(f.userId);
          final blocked = ref.watch(contactKeyStateProvider(f.userId)).blocked;
          final enabled = !member && !blocked;
          final toggle = widget.onToggle;
          return TgPersonRow(
            checked: member || widget.selected.contains(f.userId),
            enabled: enabled,
            seed: _seed(f),
            name: f.displayName,
            avatarUrl: f.avatar,
            subtitle: member
                ? text.t('already_in_group')
                : blocked
                    ? text.t('group_key_changed_member')
                    : formatLastSeen(f.lastSeenAt, text, online: f.isOnline),
            subtitleColor: member
                ? null
                : blocked
                    ? cs.error
                    : isOnlineNow(f.lastSeenAt, online: f.isOnline)
                        ? cs.primary
                        : null,
            divider: divider,
            onTap: enabled && toggle != null ? () => toggle(f.userId) : null,
          );
        },
      );

  Widget _tokenField(BuildContext context, AppText text) {
    final cs = Theme.of(context).colorScheme;
    final colors = TgColors.of(context);
    final field = DesktopLayout.enabled ? TgMac.control : Tg.field;
    final byId = {for (final f in widget.friends) f.userId: f};
    final chosen = [
      for (final id in widget.selected)
        if (byId[id] case final f?) f
    ];
    final style =
        TextStyle(fontSize: DesktopLayout.enabled ? TgMac.text : Tg.tokenTextSize, height: 1.2, letterSpacing: 0, color: cs.onSurface);
    return Container(
      constraints: BoxConstraints(minHeight: field),
      decoration: BoxDecoration(
        color: colors.glass,
        borderRadius: BorderRadius.circular(field / 2),
        border: Border.all(color: colors.glassBorder, width: Tg.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AnimatedSize(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: chosen.isEmpty
                ? const SizedBox(width: double.infinity)
                : ConstrainedBox(
                    // 最多露出两行多一点，其余滚动
                    constraints: const BoxConstraints(maxHeight: 88),
                    child: SingleChildScrollView(
                      reverse: true,
                      padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
                      child: Align(
                        alignment: AlignmentDirectional.topStart,
                        child: Wrap(spacing: 6, runSpacing: 6, children: [
                          for (final f in chosen) _chip(context, f),
                        ]),
                      ),
                    ),
                  ),
          ),
          TextField(
            controller: _search,
            focusNode: _focus,
            autocorrect: false,
            textInputAction: TextInputAction.done,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submit(),
            style: style,
            decoration: InputDecoration(
              hintText: text.t('picker_hint'),
              hintStyle: style.copyWith(color: colors.placeholder),
              isDense: true,
              // 电脑默认的紧凑密度会让文字偏上
              visualDensity: VisualDensity.standard,
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              contentPadding: EdgeInsets.symmetric(
                  horizontal: 16, vertical: (field - 1 - 18) / 2),
            ),
          ),
        ],
      ),
    );
  }

  Widget _chip(BuildContext context, Friend f) {
    final cs = Theme.of(context).colorScheme;
    final toggle = widget.onToggle;
    return Material(
      key: ValueKey('selected_${f.userId}'),
      color: cs.primary.withValues(alpha: 0.12),
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: toggle == null ? null : () => toggle(f.userId),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(3, 3, 8, 3),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            SkinAvatar(
              seed: _seed(f),
              label: f.displayName.isEmpty
                  ? '?'
                  : f.displayName.characters.first.toUpperCase(),
              size: 26,
              avatarUrl: f.avatar,
            ),
            const SizedBox(width: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 110),
              child: Text(f.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 14, color: cs.primary)),
            ),
            const SizedBox(width: 4),
            Icon(Icons.close_rounded, size: 14, color: cs.primary),
          ]),
        ),
      ),
    );
  }
}

/// 右侧字母索引，点或上下滑动跳到对应分组。
class _IndexBar extends StatefulWidget {
  const _IndexBar({required this.letters, required this.onLetter});

  final List<String> letters;
  final ValueChanged<String> onLetter;

  @override
  State<_IndexBar> createState() => _IndexBarState();
}

class _IndexBarState extends State<_IndexBar> {
  String? _last;

  void _pick(double dy, double extent) {
    final at = (dy / extent).floor().clamp(0, widget.letters.length - 1);
    final letter = widget.letters[at];
    if (letter == _last) return;
    _last = letter;
    HapticFeedback.selectionClick();
    widget.onLetter(letter);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, constraints) {
          final extent = math.min(
              Tg.indexLetter, constraints.maxHeight / widget.letters.length);
          // 读屏用搜索框和分组标题，不念这一串字母
          return ExcludeSemantics(
            child: Center(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: (d) => _pick(d.localPosition.dy, extent),
                onTapUp: (_) => _last = null,
                onVerticalDragStart: (d) => _pick(d.localPosition.dy, extent),
                onVerticalDragUpdate: (d) => _pick(d.localPosition.dy, extent),
                onVerticalDragEnd: (_) => _last = null,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final letter in widget.letters)
                      SizedBox(
                        width: 20,
                        height: extent,
                        child: Center(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(letter,
                                textScaler: TextScaler.noScaling,
                                style: TextStyle(
                                    fontSize: Tg.indexTextSize,
                                    height: 1.2, letterSpacing: 0,
                                    fontWeight: FontWeight.w600,
                                    color: Theme.of(context)
                                        .colorScheme
                                        .primary)),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          );
        },
      );
}

/// 从 [selected] 里去掉不能再选的人，在 build 里调用，被搜索过滤掉的也会检查：
/// 已经不是好友的；公钥有未确认的变更、不能给他群密钥的。
void pruneSelection(WidgetRef ref, Set<int> selected) {
  // 刷新途中和失败时好友名单不准，先不动
  if (ref.watch(friendListProvider) case AsyncData(value: final all)) {
    final friends = {
      for (final f in all)
        if (f.status == FriendStatus.accepted) f.userId
    };
    selected.removeWhere((id) => !friends.contains(id));
  }
  selected
      .removeWhere((id) => ref.watch(contactKeyStateProvider(id)).blocked);
}

/// 选人页的好友：加载中、失败、一个好友都没有时显示对应的内容。
class FriendsLoader extends ConsumerWidget {
  const FriendsLoader(
      {super.key,
      required this.value,
      required this.onRetry,
      required this.emptyText,
      required this.builder});

  final AsyncValue<List<Friend>> value;
  final VoidCallback onRetry;
  final String emptyText;

  /// 参数只有已经通过的好友，不为空。
  final Widget Function(List<Friend> friends) builder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = AppText(ref.watch(appLanguageProvider));
    return value.when(
      data: (all) {
        final friends = [
          for (final f in all)
            if (f.status == FriendStatus.accepted) f
        ];
        return friends.isEmpty
            ? SingleChildScrollView(
                child: EmptyState(
                    icon: Icons.people_alt_rounded, title: emptyText))
            : builder(friends);
      },
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (_, __) => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(text.t('load_friends_failed')),
          const SizedBox(height: 16),
          ElevatedButton(onPressed: onRetry, child: Text(text.t('retry'))),
        ]),
      ),
    );
  }
}
