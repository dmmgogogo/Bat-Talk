// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../models/user_profile.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/contact_avatar_seed.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/message_provider.dart';
import '../../../providers/user_provider.dart';
import '../../../services/contact_key_service.dart';
import '../../../services/e2ee/safety_number.dart';
import '../../contact_key_text.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_chat_metrics.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../widgets/settings/settings_list.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/sonar/sonar_support.dart';

/// 安全码页的展示部件：只按传进来的状态画，不读记录，也不做任何核对。

/// 页面可用宽度到这么多时，二维码和数字左右并排。
const double kSafetyWide = 600;

const double _wideContent = 720;
const double _narrowContent = 460;

double get _textSize => DesktopLayout.enabled ? TgMac.text : 15;

/// 页面骨架：限宽居中，从顶部排起。[split] 时内容可以排到左右两栏那么宽。
class SafetyPage extends StatelessWidget {
  const SafetyPage({super.key, required this.split, required this.children});

  final bool split;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SafeArea(
        top: false,
        bottom: false,
        child: SingleChildScrollView(
          padding:
              EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom),
          child: Center(
            child: Container(
              constraints: BoxConstraints(
                  maxWidth: split ? _wideContent : _narrowContent),
              padding: DesktopLayout.enabled
                  ? const EdgeInsets.fromLTRB(16, 4, 16, 12)
                  : const EdgeInsets.fromLTRB(16, 8, 16, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: children,
              ),
            ),
          ),
        ),
      );
}

/// 页首：双方头像、中间的连线，下面是对方名字和状态胶囊。
///
/// [status] 是记录里的状态；为空表示还不知道或不能显示，这时没有胶囊。
/// [warning] 是没有状态但要提醒的情况（只读、查看期间密钥变了）。
class SafetyHeader extends StatelessWidget {
  const SafetyHeader({
    super.key,
    required this.contactId,
    required this.contactName,
    required this.status,
    required this.text,
    this.warning = false,
  });

  final int contactId;
  final String contactName;
  final ContactKeyStatus? status;
  final bool warning;
  final AppText text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final chat = TgChatColors.of(context);
    final mac = DesktopLayout.enabled;
    final avatar = mac ? 52.0 : 60.0;
    final container = ProviderScope.containerOf(context, listen: false);
    // 没人用时会销毁，用 exists 避免为头像去请求
    final UserProfile? me = container.exists(userProfileProvider)
        ? container.read(userProfileProvider).valueOrNull
        : null;
    final myName = me?.displayName.trim() ?? '';
    final color = switch (status) {
      ContactKeyStatus.verified => chat.glassVerified,
      ContactKeyStatus.changed || ContactKeyStatus.unreadable => cs.error,
      _ => warning ? cs.error : cs.onSurfaceVariant,
    };
    // 锁只在能加密发送时出现
    final badge = switch (status) {
      ContactKeyStatus.verified ||
      ContactKeyStatus.unverified =>
        Icons.lock_rounded,
      ContactKeyStatus.changed ||
      ContactKeyStatus.unreadable =>
        Icons.priority_high_rounded,
      ContactKeyStatus.unknown => Icons.key_off_rounded,
      null => warning ? Icons.priority_high_rounded : null,
    };
    final line = status == ContactKeyStatus.unverified ||
            status == ContactKeyStatus.unknown ||
            (status == null && !warning)
        ? SettingsColors.separator(context)
        : color;

    Widget link(double t, Alignment from) => SizedBox(
          width: mac ? 30 : 34,
          child: Transform.scale(
            scaleX: t,
            alignment: from,
            child: Container(height: 2, color: line),
          ),
        );

    return Padding(
      padding: EdgeInsets.fromLTRB(8, 0, 8, mac ? 10 : 18),
      child: Column(children: [
        ExcludeSemantics(
          child: TweenAnimationBuilder<double>(
            tween: Tween(begin: 0, end: 1),
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 320),
            curve: Curves.easeOutCubic,
            builder: (context, t, _) => Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                SkinAvatar(
                  seed: me?.username ?? '',
                  label: myName.isEmpty
                      ? ''
                      : myName.characters.first.toUpperCase(),
                  icon: myName.isEmpty ? Icons.person_rounded : null,
                  size: avatar,
                  avatarUrl: me?.avatarUrl,
                ),
                const SizedBox(width: 6),
                link(t, Alignment.centerLeft),
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: color.withValues(alpha: 0.14),
                  ),
                  child: badge == null
                      ? null
                      : Icon(badge, size: 15, color: color),
                ),
                link(t, Alignment.centerRight),
                const SizedBox(width: 6),
                SkinAvatar(
                  seed: contactAvatarSeedOf(context, contactId),
                  label: contactName.isEmpty
                      ? '?'
                      : contactName.characters.first.toUpperCase(),
                  size: avatar,
                  avatarUrl: _contactAvatar(container),
                ),
              ],
            ),
          ),
        ),
        SizedBox(height: mac ? 10 : 12),
        // 不省略：开头相同的两个人要分得清
        Text(contactName,
            textAlign: TextAlign.center,
            style: TextStyle(
                fontSize: mac ? TgMac.dialogTitle : 20,
                height: 1.3,
                fontWeight: FontWeight.w600,
                color: cs.onSurface)),
        if (status case final status?) ...[
          SizedBox(height: mac ? 6 : 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(100),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              if (status == ContactKeyStatus.verified)
                _pillIcon(Icons.check_rounded, color)
              else if (status == ContactKeyStatus.changed ||
                  status == ContactKeyStatus.unreadable)
                _pillIcon(Icons.warning_rounded, color),
              Flexible(
                child: Text(contactKeyStatusText(status, text),
                    style: TextStyle(
                        fontSize: mac ? 12 : 13,
                        height: 1.4,
                        fontWeight: FontWeight.w500,
                        // 只有图标和底色带颜色，文字要看得清
                        color: cs.onSurface)),
              ),
            ]),
          ),
        ],
      ]),
    );
  }

  Widget _pillIcon(IconData icon, Color color) => Padding(
        padding: const EdgeInsets.only(right: 4),
        child: Icon(icon, size: 14, color: color),
      );

  /// 已经加载过的会话或好友里的头像，都没有就用字母头像。
  String? _contactAvatar(ProviderContainer container) {
    if (container.exists(conversationsProvider)) {
      for (final c
          in container.read(conversationsProvider).valueOrNull ?? const []) {
        if (c.contactUserId == contactId) return c.contactAvatar;
      }
    }
    if (container.exists(friendListProvider)) {
      for (final f
          in container.read(friendListProvider).valueOrNull ?? const []) {
        if (f.userId == contactId) return f.avatar;
      }
    }
    return null;
  }
}

/// 提醒：带颜色的底、图标、一段或几段文字，下面可以带一个操作。
class SafetyNotice extends StatelessWidget {
  const SafetyNotice({
    super.key,
    required this.icon,
    required this.color,
    required this.paragraphs,
    this.action,
  });

  final IconData icon;
  final Color color;
  final List<String> paragraphs;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mac = DesktopLayout.enabled;
    return Container(
      padding: mac
          ? const EdgeInsets.fromLTRB(12, 10, 14, 10)
          : const EdgeInsets.fromLTRB(14, 12, 16, 12),
      decoration: BoxDecoration(
        color: Color.alphaBlend(
            color.withValues(alpha: 0.12), SettingsColors.card(context)),
        borderRadius: BorderRadius.circular(TgMac.cardRadius),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, size: mac ? 18 : 21, color: color),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (i, paragraph) in paragraphs.indexed) ...[
                if (i > 0) const SizedBox(height: 6),
                Text(paragraph,
                    style: TextStyle(
                        fontSize: _textSize,
                        height: 1.45,
                        color: cs.onSurface)),
              ],
              if (action != null)
                Align(
                    alignment: AlignmentDirectional.centerEnd, child: action),
            ],
          ),
        ),
      ]),
    );
  }
}

/// 核对的两步和结论。
class SafetySteps extends StatelessWidget {
  const SafetySteps(this.text, {super.key});

  final AppText text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mac = DesktopLayout.enabled;
    final badge = mac ? 18.0 : 22.0;
    final style =
        TextStyle(fontSize: _textSize, height: 1.4, color: cs.onSurface);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, key)
            in const ['safety_step_open', 'safety_step_compare'].indexed)
          Padding(
            padding: EdgeInsets.only(bottom: mac ? 6 : 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: badge,
                  height: badge,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: cs.primary.withValues(alpha: 0.14)),
                  child: Text('${i + 1}',
                      textScaler: TextScaler.noScaling,
                      style: TextStyle(
                          fontSize: mac ? 11 : 13,
                          height: 1,
                          fontWeight: FontWeight.w600,
                          color: cs.primary)),
                ),
                const SizedBox(width: 10),
                Expanded(child: Text(text.t(key), style: style)),
              ],
            ),
          ),
        Padding(
          padding: EdgeInsets.only(left: badge + 10),
          child: Text(text.t('safety_step_result'),
              style: style.copyWith(color: cs.onSurfaceVariant)),
        ),
      ],
    );
  }
}

/// 主卡片：上面是说明，下面是二维码和数字，[wide] 时左右并排。
class SafetyCompareCard extends StatelessWidget {
  const SafetyCompareCard({
    super.key,
    required this.intro,
    required this.qrData,
    required this.qrLabel,
    required this.qrHint,
    required this.digits,
    required this.wide,
    this.large = false,
  });

  final Widget intro;
  final String qrData;

  /// 二维码的读屏说明。
  final String qrLabel;
  final String qrHint;
  final String digits;
  final bool wide;

  /// 高度够时用大一号的二维码。
  final bool large;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mac = DesktopLayout.enabled;
    final size = large ? 232.0 : 188.0;
    final code = Column(mainAxisSize: MainAxisSize.min, children: [
      // 二维码固定白底黑码，四周留够空白，任何皮肤下都能被扫
      Container(
        width: size,
        height: size,
        padding: EdgeInsets.all(size * 0.09),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: const Color(0x1F000000), width: 0.5),
        ),
        child: QrImageView(
          data: qrData,
          backgroundColor: Colors.white,
          padding: EdgeInsets.zero,
          semanticsLabel: qrLabel,
        ),
      ),
      const SizedBox(height: 8),
      SizedBox(
        width: wide ? size : null,
        child: Text(qrHint,
            textAlign: TextAlign.center,
            style: TextStyle(
                fontSize: mac ? TgMac.note : 13,
                height: 1.35,
                color: cs.onSurfaceVariant)),
      ),
    ]);
    return SafetyCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          intro,
          Padding(
            padding: EdgeInsets.symmetric(vertical: mac ? 14 : 16),
            child: Divider(
                height: 0.5,
                thickness: 0.5,
                color: SettingsColors.separator(context)),
          ),
          if (wide)
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              code,
              const SizedBox(width: 20),
              Expanded(child: SafetyDigits(digits, height: size, large: large)),
            ])
          else ...[
            code,
            const SizedBox(height: 16),
            SafetyDigits(digits),
          ],
        ],
      ),
    );
  }
}

/// 和设置卡片同底色、同圆角，内边距按这一页的内容来。
class SafetyCard extends StatelessWidget {
  const SafetyCard({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: SettingsColors.card(context),
          borderRadius: BorderRadius.circular(TgMac.cardRadius),
        ),
        child: child,
      );
}

/// 60 位数字，每 5 位一组，3 列 4 行，方便逐组对照。读屏一组一组、一位一位地念。
class SafetyDigits extends StatelessWidget {
  const SafetyDigits(this.digits,
      {super.key, this.height, this.large = false});

  final String digits;

  /// 和旁边的二维码一样高。字号调大放不下时可以更高。
  final double? height;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mac = DesktopLayout.enabled;
    final groups = formatSafetyNumber(digits).split(' ');
    final style = TextStyle(
      // 要逐组念给对方对照，比正文大
      fontSize: large ? 23 : (mac ? 19 : 20),
      height: 1.3,
      fontFamily: kSonarMono,
      fontWeight: FontWeight.w500,
      letterSpacing: 1.5,
      color: cs.onSurface,
    );
    return Container(
      constraints: BoxConstraints(minHeight: height ?? 0),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
      alignment: height == null ? null : Alignment.center,
      decoration: BoxDecoration(
        color: cs.onSurface.withValues(alpha: 0.045),
        borderRadius: BorderRadius.circular(14),
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: large ? 370 : 340),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var row = 0; row < groups.length; row += 3)
              Padding(
                padding: EdgeInsets.symmetric(vertical: height == null ? 4 : 7),
                child: Row(
                  children: [
                    for (final group in groups.skip(row).take(3))
                      Expanded(
                        child: Semantics(
                          container: true,
                          label: group.split('').join(' '),
                          child: ExcludeSemantics(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(group, style: style),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 一个或两个按钮，[wide] 时并排、一样高。
class SafetyButtons extends StatelessWidget {
  const SafetyButtons({super.key, required this.wide, required this.children});

  final bool wide;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    if (wide && children.length > 1) {
      return IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (i, child) in children.indexed) ...[
              if (i > 0) const SizedBox(width: 12),
              Expanded(child: child),
            ],
          ],
        ),
      );
    }
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: wide ? 340 : double.infinity),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (i, child) in children.indexed) ...[
              if (i > 0) const SizedBox(height: 10),
              child,
            ],
          ],
        ),
      ),
    );
  }
}
