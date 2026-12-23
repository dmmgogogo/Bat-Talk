// 聊天列表：私聊和群聊混排、筛选、归档、一边失败、搜索。
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/auth_provider.dart';
import 'package:bat_talk/providers/chat_list_provider.dart';
import 'package:bat_talk/providers/group_preview_provider.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/ui/screens/home/chat_list_row.dart';
import 'package:bat_talk/ui/screens/home/conversations_tab.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/theme/tg_metrics.dart';
import 'package:bat_talk/ui/widgets/draft_preview.dart';
import 'package:bat_talk/ui/widgets/tg/tg_widgets.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/widgets/sonar/skin_avatar.dart';
import 'package:bat_talk/ui/widgets/sonar/sonar_bottom_nav.dart';
import 'package:bat_talk/ui/widgets/unread_badge.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'contact_key_test_helpers.dart';

final _base = DateTime(2026, 3, 1, 12);
int _sec(int minutes) =>
    _base.add(Duration(minutes: minutes)).millisecondsSinceEpoch ~/ 1000;

class _Chats extends ConversationsNotifier {
  _Chats(this.source) : super(MessageService());
  final _Source source;
  @override
  Future<List<Conversation>> fetchConversations() async =>
      source.chatsFail ? throw Exception('断网') : source.chats;
}

class _Groups extends GroupService {
  _Groups(this.source);
  final _Source source;
  @override
  Future<List<Group>> getUserGroups() async =>
      source.groupsFail ? throw Exception('断网') : source.groups;
}

class _Source {
  bool chatsFail = false, groupsFail = false;
  // 联系人 7 和群 7 编号相同，会话 id 也用 7
  List<Conversation> chats = [
    _chat(7, 'Alice', at: 10, unread: 3),
    _chat(8, 'Bob', at: 30),
  ];
  List<Group> groups = [
    _group(7, '爬山群', at: 20, unread: 5),
    _group(9, '新群', created: 40),
  ];
}

Conversation _chat(int id, String name, {required int at, int unread = 0}) =>
    Conversation(
      id: id,
      contactUserId: id,
      contactUsername: name,
      contactDisplayName: name,
      lastMessage: '$name 的消息',
      lastMessageType: 1,
      lastActiveAt: _sec(at),
      unreadCount: unread,
    );

Group _group(int id, String name, {int? at, int created = 0, int unread = 0}) =>
    Group(
      id: id,
      groupName: name,
      ownerId: 1,
      memberCount: 2,
      maxMembers: 500,
      isPrivate: false,
      unreadCount: unread,
      createdAt: _base.add(Duration(minutes: created)),
      lastMessageAt: at == null ? null : _base.add(Duration(minutes: at)),
    );

class _Set extends LocalGroupSetNotifier {
  _Set(super.prefix) : super(userId: 1);
}

const _alice = DetailTarget.chat(7), _bob = DetailTarget.chat(8);
const _hike = DetailTarget.group(7), _fresh = DetailTarget.group(9);

void main() {
  late _Source source;
  late Box local;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('chat_list')).path);
    await initializeDateFormatting('zh_CN');
  });
  setUp(() async {
    mockPlugins();
    MessageCacheService.debugAccount = 'dev_u1_';
    await (await openMemoryBox(AppConfig.settingsBox)).put('app_language', 'zh');
    await openMemoryBox(AppConfig.userBox);
    await openMemoryBox(AppConfig.keysBox);
    local = await openMemoryBox('chat_local_state');
    source = _Source();
  });
  tearDown(() async {
    DesktopLayout.debugOverride = null;
    MessageCacheService.debugAccount = null;
    await Hive.close();
  });

  Future<ProviderContainer> show(WidgetTester tester,
      {ThemeData? theme, double width = 390, double height = 900}) async {
    tester.view.physicalSize = Size(width, height);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        conversationsProvider.overrideWith((ref) => _Chats(source)),
        groupServiceProvider.overrideWithValue(_Groups(source)),
        groupPreviewProvider
            .overrideWith((ref) => GroupPreviewNotifier(open: (_) => throw '')),
        groupPinProvider.overrideWith((ref) => _Set('pinned_groups')),
        groupMuteProvider.overrideWith((ref) => _Set('muted_groups')),
        userIdProvider.overrideWithValue(2),
      ],
      child: MaterialApp(
          theme: theme ?? AppSkin.classicBlueTheme(),
          home: const ConversationsTab()),
    ));
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(
        tester.element(find.byType(ConversationsTab)));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  }

  List<DetailTarget> shown(WidgetTester tester) => [
        for (final row in tester.widgetList<ChatListRow>(find.byType(ChatListRow)))
          row.target
      ];

  /// 点了会写盘的，放进真实异步
  Future<void> tapReal(WidgetTester tester, Finder finder) async {
    await tester.runAsync(() async {
      await tester.tap(finder);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3)); // 等提示条自己收起
    await tester.pumpAndSettle();
  }

  for (final (name, theme) in [
    ('声呐', AppSkin.classicBlueTheme()),
    ('旧版式', AppSkin.modernBusinessLightTheme()),
  ]) {
    testWidgets('混排：按时间倒序，没有消息的群按建群时间；置顶在上：$name', (tester) async {
      final container = await show(tester, theme: theme);
      expect(shown(tester), [_fresh, _bob, _hike, _alice]);

      // 群里来了新消息，不用重新拉列表就排到上面
      container
          .read(groupActivityProvider.notifier)
          .touch(7, _base.add(const Duration(minutes: 50)));
      await tester.pumpAndSettle();
      expect(shown(tester), [_hike, _fresh, _bob, _alice]);

      await tester.longPress(find.text('Alice'));
      await tester.pumpAndSettle();
      await tapReal(tester, find.text('置顶'));
      expect(shown(tester), [_alice, _hike, _fresh, _bob]);
      // 编号相同的群没有跟着置顶
      expect(container.read(groupPinProvider), isEmpty);
      expect(local.get('dev_u1_pinned_conversations'), [7]);
      await close(tester);
    });
  }

  testWidgets('手机没有筛选行，也不受筛选状态影响；会话再少搜索框也收着，下拉才出来', (tester) async {
    final container = await show(tester);
    expect(find.byType(TgSegments), findsNothing);
    container.read(chatFilterProvider.notifier).state = ChatFilter.unread;
    await tester.pumpAndSettle();
    expect(shown(tester), hasLength(4));

    // 标题下面直接是第一行，没有空白
    double firstRow() => tester.getTopLeft(find.byType(ChatListRow).first).dy;
    final top = tester.getRect(find.byType(TgHeader)).bottom;
    expect(firstRow(), top);
    expect(find.text('搜索').hitTestable(), findsNothing);
    final list = find.byType(CustomScrollView);
    // 露出不到一半收回去，超过一半完全露出来
    await tester.drag(list, const Offset(0, 24));
    await tester.pumpAndSettle();
    expect(firstRow(), top);
    await tester.drag(list, const Offset(0, 70));
    await tester.pumpAndSettle();
    expect(find.text('搜索').hitTestable(), findsOneWidget);
    expect(firstRow(), top + Tg.field + Tg.searchBottom);
    await tester.drag(list, const Offset(0, -80));
    await tester.pumpAndSettle();
    expect(firstRow(), top);
    await close(tester);
  });

  testWidgets('电脑窄窗口的筛选：未读带数量、群聊；读过之后从未读里消失', (tester) async {
    DesktopLayout.debugOverride = true;
    final container = await show(tester);
    await tester.tap(find.text('未读 2'));
    await tester.pumpAndSettle();
    expect(shown(tester), [_hike, _alice]);
    container.read(groupListProvider.notifier).clearUnreadCount(7);
    await tester.pumpAndSettle();
    expect(shown(tester), [_alice]);
    await tester.tap(find.text('群聊'));
    await tester.pumpAndSettle();
    expect(shown(tester), [_fresh, _hike]);
    await close(tester);
  });

  testWidgets('归档群：移出主列表并取消置顶，只动群 7 不动编号相同的私聊；归档页混排、能取消', (tester) async {
    await tester.runAsync(() => local.putAll({
          'pinned_groups_1': [7],
          'dev_u1_archived_conversations': [8],
        }));
    final container = await show(tester);
    expect(shown(tester), [_hike, _fresh, _alice]);
    await tester.longPress(find.text('爬山群'));
    await tester.pumpAndSettle();
    await tapReal(tester, find.text('归档'));
    expect(shown(tester), [_fresh, _alice]);
    expect(container.read(groupPinProvider), isEmpty);
    expect(local.get('dev_u1_archived_groups'), [7]);
    expect(local.get('dev_u1_archived_conversations'), [8]);

    // 入口的未读合计包括群；免打扰的群不计，与底栏角标一致
    int entry() => tester
        .widget<UnreadBadge>(find.descendant(
            of: find.widgetWithText(ChatRowFrame, '已归档的聊天'),
            matching: find.byType(UnreadBadge)))
        .count;
    expect(entry(), 5);
    await tester.runAsync(
        () => container.read(groupMuteProvider.notifier).toggle(7));
    await tester.pumpAndSettle();
    expect(entry(), 0);

    await tester.tap(find.text('已归档的聊天'));
    await tester.pumpAndSettle();
    expect(shown(tester), [_bob, _hike]);
    await tapReal(tester, find.byIcon(Icons.unarchive_outlined).last);
    expect(shown(tester), [_bob]);
    expect(local.get('dev_u1_archived_groups'), isEmpty);
    await close(tester);
  });

  testWidgets('一边失败：另一边照常显示并能重试；刷新失败时保留原来的', (tester) async {
    source.groupsFail = true;
    final container = await show(tester);
    expect(shown(tester), [_bob, _alice]);
    source.groupsFail = false;
    await tester.tap(find.text('群聊没有加载出来，点这里重试'));
    await tester.pumpAndSettle();
    expect(shown(tester), hasLength(4));
    expect(find.textContaining('重试'), findsNothing);

    source.chatsFail = true;
    await container.read(conversationsProvider.notifier).refresh();
    await tester.pumpAndSettle();
    expect(shown(tester), hasLength(4), reason: '已经显示的不能消失');
    expect(find.text('私聊没有加载出来，点这里重试'), findsOneWidget);
    await close(tester);
  });

  testWidgets('没有内容时：两边都成功才说暂无会话；有一边失败显示错误', (tester) async {
    source
      ..chats = []
      ..groups = [];
    await show(tester);
    expect(find.text('暂无会话'), findsOneWidget);
    await close(tester);
    source.groupsFail = true;
    await show(tester);
    expect(find.text('暂无会话'), findsNothing);
    expect(find.text('重试'), findsOneWidget);
    source.chatsFail = true;
    await close(tester);
    await show(tester);
    expect(find.text('重试'), findsOneWidget);
    await close(tester);
  });

  testWidgets('搜索：好友和群都按名字找得到，私聊没有加载出来也能搜群', (tester) async {
    source.chatsFail = true;
    await show(tester);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 80));
    await tester.pumpAndSettle();
    await tester.tap(find.text('搜索'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '爬山');
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '爬山群'), findsOneWidget);
    await close(tester);
  });

  testWidgets('一个会话来消息，其他行不重建', (tester) async {
    final container = await show(tester);
    final rebuilt = <DetailTarget>[];
    for (final target in [_alice, _bob, _hike, _fresh]) {
      container.listen(chatRowProvider(target), (_, __) => rebuilt.add(target));
    }
    var orders = 0;
    container.listen(
        visibleChatsProvider(ChatFilter.all), (_, __) => orders++);
    container.read(conversationsProvider.notifier).onNewMessage(
        fromUserId: 7, lastMessage: '你好', timestamp: _sec(60));
    await tester.pumpAndSettle();
    expect(rebuilt, [_alice]);
    expect(orders, 1);
    // 已经在最上面，再来一条顺序不变
    container.read(conversationsProvider.notifier).onNewMessage(
        fromUserId: 7, lastMessage: '在吗', timestamp: _sec(61));
    await tester.pumpAndSettle();
    expect(rebuilt, [_alice, _alice]);
    expect(orders, 1);

    // 界面上也只重建这一行
    final built = <Object>[];
    debugOnRebuildDirtyWidget = (element, _) {
      final widget = element.widget;
      if (widget is ConversationsTab) built.add('整页');
      if (widget is ChatListRow) built.add(widget.target);
    };
    addTearDown(() => debugOnRebuildDirtyWidget = null);
    container.read(conversationsProvider.notifier).onNewMessage(
        fromUserId: 7, lastMessage: '出来吃饭', timestamp: _sec(62));
    await tester.pumpAndSettle();
    debugOnRebuildDirtyWidget = null;
    expect(find.text('出来吃饭'), findsOneWidget);
    expect(built, [_alice]);
    await close(tester);
  });

  testWidgets('置顶变了、位置没动，顶栏也按新的置顶区重新算底色', (tester) async {
    await tester.runAsync(() => local.putAll({
          'pinned_groups_1': [7],
          'dev_u1_pinned_conversations': [7],
        }));
    final container = await show(tester, height: 250);
    Color header() => ((tester
                .widget<Container>(find
                    .ancestor(
                        of: find.byType(TgHeader),
                        matching: find.byWidgetPredicate((w) =>
                            w is Container && w.foregroundDecoration != null))
                    .first)
                .decoration! as BoxDecoration)
            .color!)
        .withValues(alpha: 1);
    final context = tester.element(find.byType(ConversationsTab));
    final grey = TgColors.of(context).pinned;
    final position = tester
        .state<ScrollableState>(find.descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable)).first)
        .position;
    position.jumpTo(180);
    await tester.pumpAndSettle();
    expect(header(), grey, reason: '两个置顶的，还没滚过去');
    await tester
        .runAsync(() => container.read(groupPinProvider.notifier).toggle(7));
    await tester.pumpAndSettle();
    expect(position.pixels, 180);
    expect(header(), isNot(grey), reason: '只剩一个置顶的，已经滚过去了');
    await close(tester);
  });

  test('换了账号：上一个账号的列表不留着', () {
    final notifier = LoadedNotifier<Conversation>((c) => c.contactUserId)
      ..accept(AsyncData(source.chats));
    Map<int, Conversation>? seen;
    notifier.addListener((state) => seen = state);
    notifier.accept(const AsyncLoading());
    expect(seen, hasLength(2), reason: '同一个账号刷新时保留');
    MessageCacheService.debugAccount = 'dev_u2_';
    notifier.accept(const AsyncLoading());
    expect(seen, isNull);
  });

  testWidgets('桌面：上一个 / 下一个会话按混排后的顺序', (tester) async {
    DesktopLayout.debugOverride = true;
    await show(tester, width: 280);
    expect(tester.takeException(), isNull);
    expect(DesktopNav.visibleOrder[DesktopTab.chats],
        [_fresh, _bob, _hike, _alice]);
    await close(tester);
  });

  const realFont = '/System/Library/Fonts/Supplemental/Arial Unicode.ttf';
  testWidgets('左栏最窄 280 时底栏四个标签放得下，三种语言', (tester) async {
    DesktopLayout.debugOverride = true;
    tester.view.physicalSize = const Size(280, 200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // 测试字体每个字都是方的，比真实字体宽得多
    await tester.runAsync(() async {
      final bytes =
          File(realFont).readAsBytesSync();
      final loader = FontLoader('real')
        ..addFont(Future.value(ByteData.sublistView(bytes)));
      await loader.load();
    });
    final skin = AppSkin.classicBlueTheme();
    for (final language in AppLanguage.values) {
      final t = AppText(language).t;
      final labels = [t('tab_contacts'), t('calls_title'), t('tab_chats'), t('settings')];
      await tester.pumpWidget(MaterialApp(
        theme: skin.copyWith(textTheme: skin.textTheme.apply(fontFamily: 'real')),
        home: Scaffold(
          bottomNavigationBar: SonarBottomNav(
            currentIndex: 2,
            onTap: (_) {},
            items: [
              for (final label in labels)
                SonarNavItem(icon: Icons.call, label: label, badge: 120)
            ],
          ),
        ),
      ));
      expect(tester.takeException(), isNull);
      for (final label in labels) {
        final text = tester.renderObject<RenderParagraph>(
            find.descendant(of: find.text(label), matching: find.byType(RichText)));
        expect(text.didExceedMaxLines, isFalse, reason: '$label 被截断');
      }
    }
  }, skip: !File(realFont).existsSync());

  testWidgets('底栏「设置」用头像代替图标，选中时外面加一圈，大小和位置不变', (tester) async {
    Future<Rect> show(int index, {Widget? avatar}) async {
      await tester.pumpWidget(MaterialApp(
        theme: AppSkin.classicBlueTheme(),
        home: Scaffold(
          bottomNavigationBar: SonarBottomNav(
            currentIndex: index,
            onTap: (_) {},
            items: [
              const SonarNavItem(icon: Icons.forum, label: '聊天'),
              SonarNavItem(icon: Icons.settings, label: '设置', avatar: avatar),
            ],
          ),
        ),
      ));
      await tester.pumpAndSettle();
      return tester.getRect(avatar == null
          ? find.byIcon(Icons.settings)
          : find.byType(SkinAvatar));
    }

    BorderSide ring() => ((tester
            .widgetList<Container>(find.ancestor(
                of: find.byType(SkinAvatar), matching: find.byType(Container)))
            .map((c) => c.foregroundDecoration)
            .whereType<ShapeDecoration>()
            .single)
        .shape as CircleBorder)
        .side;

    final icon = await show(0);
    const me = SkinAvatar(seed: 'me', label: '我', size: Tg.navAvatar);
    final off = await show(0, avatar: me);
    expect(find.byIcon(Icons.settings), findsNothing);
    expect(off.center, icon.center, reason: '和原来的图标占同样的位置');
    expect(off.height + Tg.navAvatarRing * 2, lessThanOrEqualTo(icon.height),
        reason: '加上圈也不碰到下面的字');
    expect(ring().color, Colors.transparent);
    final on = await show(1, avatar: me);
    expect(on, off);
    expect(ring().color, AppSkin.classicBlueTheme().colorScheme.primary);
    expect(ring().strokeAlign, BorderSide.strokeAlignOutside);
  });

  // 几种字体的上下比例不同，混在一行会互相撑高
  const latinFont = '/System/Library/Fonts/SFNS.ttf';
  const cjkFont = '/System/Library/Fonts/STHeiti Medium.ttc';
  const emojiFont = '/System/Library/Fonts/Apple Color Emoji.ttc';
  testWidgets('中英文混排时预览每行一样高，不超出会话行', (tester) async {
    await tester.runAsync(() async {
      for (final (family, path) in [
        ('latin', latinFont),
        ('cjk', cjkFont),
        ('emoji', emojiFont)
      ]) {
        final bytes = File(path).readAsBytesSync();
        await (FontLoader(family)
              ..addFont(Future.value(ByteData.sublistView(bytes))))
            .load();
      }
    });
    Future<double> height(String? sender, String preview) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          // 高度不限，量到的就是内容自己的高度
          body: SingleChildScrollView(
            child: Builder(
              builder: (context) => DraftPreview(
                key: const ValueKey('preview'),
                target: const DetailTarget.group(1),
                sender: sender,
                preview: preview,
                text: const AppText(AppLanguage.zh),
                style: ChatRowFrame.previewStyle(context).copyWith(
                    fontFamily: 'latin', fontFamilyFallback: ['cjk', 'emoji']),
              ),
            ),
          ),
        ),
      ));
      return tester.getSize(find.byKey(const ValueKey('preview'))).height;
    }

    final two = Tg.chatLineHeight * 2;
    expect(await height('jiatest01', '[文件]'), two);
    expect(await height('小林 Lin', 'ok 😀 好'), two);
    expect(await height(null, '第一行 abc 😀 ' * 20), two);
  }, skip: [latinFont, cjkFont, emojiFont].any((f) => !File(f).existsSync()));
}
