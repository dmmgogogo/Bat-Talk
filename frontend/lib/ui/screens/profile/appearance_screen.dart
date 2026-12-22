import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../theme/theme_skin_provider.dart';
import '../../widgets/settings/settings_list.dart';

String skinLabel(AppThemeSkin skin, AppText text) => text.t(switch (skin) {
      AppThemeSkin.modernBusiness => 'theme_modern_business',
      AppThemeSkin.cream => 'theme_cream',
      AppThemeSkin.graphitePurple => 'theme_graphite_purple',
      AppThemeSkin.sonar => 'theme_sonar',
      AppThemeSkin.sonarWarm => 'theme_sonar_warm',
      AppThemeSkin.sonarMidnight => 'theme_sonar_midnight',
      AppThemeSkin.classicBlue => 'theme_classic_blue',
      AppThemeSkin.classicNight => 'theme_classic_night',
    });

/// 卡片里的小预览用哪套配色。
ThemeData _themeOf(AppThemeSkin skin) => switch (skin) {
      AppThemeSkin.modernBusiness => AppSkin.modernBusinessLightTheme(),
      AppThemeSkin.cream => AppSkin.creamTheme(),
      AppThemeSkin.graphitePurple => AppSkin.graphitePurpleTheme(),
      AppThemeSkin.sonar => AppSkin.sonarLightTheme(),
      AppThemeSkin.sonarWarm => AppSkin.sonarWarmTheme(),
      AppThemeSkin.sonarMidnight => AppSkin.sonarMidnightTheme(),
      AppThemeSkin.classicBlue => AppSkin.classicBlueTheme(),
      AppThemeSkin.classicNight => AppSkin.classicNightTheme(),
    };

/// 「设置 → 外观」：上面是聊天预览，下面选主题，点选立即生效。
class AppearanceScreen extends ConsumerStatefulWidget {
  const AppearanceScreen({super.key});

  @override
  ConsumerState<AppearanceScreen> createState() => _AppearanceScreenState();
}

class _AppearanceScreenState extends ConsumerState<AppearanceScreen> {
  final _themes = {for (final skin in selectableSkins) skin: _themeOf(skin)};

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    final current = ref.watch(appThemeSkinProvider);
    return SettingsPage(title: text.t('appearance_settings'), children: [
      SettingsGroup(
        header: text.t('settings_chat_preview'),
        children: [_ChatPreview(text: text)],
      ),
      SettingsGroup(header: text.t('theme_style'), children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Wrap(spacing: 14, runSpacing: 14, children: [
            for (final MapEntry(key: skin, value: theme) in _themes.entries)
              _ThemeCard(
                theme: theme,
                label: skinLabel(skin, text),
                selected: skin == current,
                onTap: () =>
                    ref.read(appThemeSkinProvider.notifier).setSkin(skin),
              ),
          ]),
        ),
      ]),
    ]);
  }
}

class _ChatPreview extends StatelessWidget {
  const _ChatPreview({required this.text});

  final AppText text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final meta = theme.extension<ChatBubbleMeta>();
    return ColoredBox(
      color: meta?.chatBackgroundColor ?? theme.scaffoldBackgroundColor,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
        child: Column(children: [
          _Bubble(text: text.t('settings_preview_theirs'), time: '9:41'),
          const SizedBox(height: 8),
          _Bubble(
              text: text.t('settings_preview_mine'), time: '9:42', mine: true),
        ]),
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble({required this.text, required this.time, this.mine = false});

  final String text;
  final String time;
  final bool mine;

  @override
  Widget build(BuildContext context) {
    final meta = Theme.of(context).extension<ChatBubbleMeta>();
    final cs = Theme.of(context).colorScheme;
    final radius = Radius.circular(meta?.bubbleRadius ?? 16);
    final tail = Radius.circular(meta?.tailRadius ?? 5);
    final border = mine ? meta?.sentBorderColor : meta?.receivedBorderColor;
    final metaColor = (mine ? meta?.sentMetaColor : meta?.receivedMetaColor) ??
        cs.onSurfaceVariant;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 300),
        padding: const EdgeInsets.fromLTRB(12, 8, 10, 7),
        decoration: BoxDecoration(
          color: (mine ? meta?.sentBgColor : meta?.receivedBgColor) ??
              cs.surfaceContainerHighest,
          border: border == null ? null : Border.all(color: border),
          boxShadow: mine ? meta?.sentShadow : meta?.receivedShadow,
          borderRadius: BorderRadius.only(
            topLeft: radius,
            topRight: radius,
            bottomLeft: mine ? radius : tail,
            bottomRight: mine ? tail : radius,
          ),
        ),
        child: Wrap(
          alignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.end,
          spacing: 8,
          children: [
            Text(text,
                style: TextStyle(
                    fontSize: 15,
                    height: 1.35,
                    color: (mine
                            ? meta?.sentTextColor
                            : meta?.receivedTextColor) ??
                        cs.onSurface)),
            Row(mainAxisSize: MainAxisSize.min, children: [
              Text(time, style: TextStyle(fontSize: 11, color: metaColor)),
              if (mine) ...[
                const SizedBox(width: 3),
                Icon(Icons.done_all, size: 14, color: metaColor),
              ],
            ]),
          ],
        ),
      ),
    );
  }
}

class _ThemeCard extends StatelessWidget {
  const _ThemeCard({
    required this.theme,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final ThemeData theme;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  static const double _width = 104;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final meta = theme.extension<ChatBubbleMeta>()!;
    Widget bar(double width, Color color, Alignment side, BoxBorder? border) =>
        Align(
          alignment: side,
          child: Container(
            width: width,
            height: 17,
            decoration: BoxDecoration(
                color: color,
                border: border,
                borderRadius: BorderRadius.circular(8)),
          ),
        );
    BoxBorder? edge(Color? color) =>
        color == null ? null : Border.all(color: color);
    return Semantics(
      button: true,
      inMutuallyExclusiveGroup: true,
      checked: selected,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: SizedBox(
          width: _width,
          child: Column(children: [
            Stack(children: [
              Container(
                height: 124,
                // 描边画在外圈，选中前后里面的预览大小不变
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                      color: selected
                          ? cs.primary
                          : cs.onSurface.withValues(alpha: 0.14),
                      width: 2),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: Column(children: [
                    Container(
                      height: 24,
                      color: theme.colorScheme.surface,
                      padding: const EdgeInsets.symmetric(horizontal: 7),
                      child: Row(children: [
                        CircleAvatar(
                            radius: 6,
                            backgroundColor: theme.colorScheme.primary),
                        const SizedBox(width: 5),
                        Container(
                          width: 34,
                          height: 5,
                          decoration: BoxDecoration(
                            color: theme.colorScheme.onSurface
                                .withValues(alpha: 0.35),
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                      ]),
                    ),
                    Expanded(
                      child: Container(
                        color: meta.chatBackgroundColor ??
                            theme.scaffoldBackgroundColor,
                        padding: const EdgeInsets.all(7),
                        child: Column(children: [
                          bar(50, meta.receivedBgColor, Alignment.centerLeft,
                              edge(meta.receivedBorderColor)),
                          const SizedBox(height: 5),
                          bar(42, meta.sentBgColor, Alignment.centerRight,
                              edge(meta.sentBorderColor)),
                          const SizedBox(height: 5),
                          bar(34, meta.receivedBgColor, Alignment.centerLeft,
                              edge(meta.receivedBorderColor)),
                        ]),
                      ),
                    ),
                  ]),
                ),
              ),
              if (selected)
                Positioned(
                  right: 10,
                  bottom: 10,
                  child: CircleAvatar(
                    radius: 11,
                    backgroundColor: cs.primary,
                    child: Icon(Icons.check_rounded,
                        size: 16, color: cs.onPrimary),
                  ),
                ),
            ]),
            const SizedBox(height: 8),
            Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                color: selected ? cs.primary : cs.onSurface,
              ),
            ),
            const SizedBox(height: 4),
          ]),
        ),
      ),
    );
  }
}
