// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../platform/desktop_caps.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/sonar/sonar_search_field.dart';
import '../../widgets/tg/tg_sheet.dart';
import '../../widgets/tg/tg_widgets.dart';

/// 登录页能选的国家区号。
class DialCode {
  const DialCode(this.code, this.region, this.en, this.zh, this.ja);

  /// 带加号，如 `+65`。
  final String code;

  /// 两个字母的国家或地区代码，国旗由它得出。
  final String region;
  final String en;
  final String zh;
  final String ja;

  /// 国旗表情就是两个区域指示符。
  String get flag => String.fromCharCodes(
      [for (final c in region.codeUnits) 0x1F1E6 + c - 0x41]);

  String name(AppLanguage language) => switch (language) {
        AppLanguage.en => en,
        AppLanguage.zh => zh,
        AppLanguage.ja => ja,
      };

  /// 三种语言的名字、区号都能搜。
  bool matches(String query) =>
      code.contains(query) ||
      [en, zh, ja].any((n) => n.toLowerCase().contains(query));
}

const List<DialCode> kDialCodes = [
  DialCode('+1', 'US', 'United States / Canada', '美国 / 加拿大', 'アメリカ / カナダ'),
  DialCode('+7', 'RU', 'Russia / Kazakhstan', '俄罗斯 / 哈萨克斯坦', 'ロシア / カザフスタン'),
  DialCode('+20', 'EG', 'Egypt', '埃及', 'エジプト'),
  DialCode('+27', 'ZA', 'South Africa', '南非', '南アフリカ'),
  DialCode('+30', 'GR', 'Greece', '希腊', 'ギリシャ'),
  DialCode('+31', 'NL', 'Netherlands', '荷兰', 'オランダ'),
  DialCode('+32', 'BE', 'Belgium', '比利时', 'ベルギー'),
  DialCode('+33', 'FR', 'France', '法国', 'フランス'),
  DialCode('+34', 'ES', 'Spain', '西班牙', 'スペイン'),
  DialCode('+36', 'HU', 'Hungary', '匈牙利', 'ハンガリー'),
  DialCode('+39', 'IT', 'Italy', '意大利', 'イタリア'),
  DialCode('+40', 'RO', 'Romania', '罗马尼亚', 'ルーマニア'),
  DialCode('+41', 'CH', 'Switzerland', '瑞士', 'スイス'),
  DialCode('+43', 'AT', 'Austria', '奥地利', 'オーストリア'),
  DialCode('+44', 'GB', 'United Kingdom', '英国', 'イギリス'),
  DialCode('+45', 'DK', 'Denmark', '丹麦', 'デンマーク'),
  DialCode('+46', 'SE', 'Sweden', '瑞典', 'スウェーデン'),
  DialCode('+47', 'NO', 'Norway', '挪威', 'ノルウェー'),
  DialCode('+48', 'PL', 'Poland', '波兰', 'ポーランド'),
  DialCode('+49', 'DE', 'Germany', '德国', 'ドイツ'),
  DialCode('+51', 'PE', 'Peru', '秘鲁', 'ペルー'),
  DialCode('+52', 'MX', 'Mexico', '墨西哥', 'メキシコ'),
  DialCode('+53', 'CU', 'Cuba', '古巴', 'キューバ'),
  DialCode('+54', 'AR', 'Argentina', '阿根廷', 'アルゼンチン'),
  DialCode('+55', 'BR', 'Brazil', '巴西', 'ブラジル'),
  DialCode('+56', 'CL', 'Chile', '智利', 'チリ'),
  DialCode('+57', 'CO', 'Colombia', '哥伦比亚', 'コロンビア'),
  DialCode('+58', 'VE', 'Venezuela', '委内瑞拉', 'ベネズエラ'),
  DialCode('+60', 'MY', 'Malaysia', '马来西亚', 'マレーシア'),
  DialCode('+61', 'AU', 'Australia', '澳大利亚', 'オーストラリア'),
  DialCode('+62', 'ID', 'Indonesia', '印度尼西亚', 'インドネシア'),
  DialCode('+63', 'PH', 'Philippines', '菲律宾', 'フィリピン'),
  DialCode('+64', 'NZ', 'New Zealand', '新西兰', 'ニュージーランド'),
  DialCode('+65', 'SG', 'Singapore', '新加坡', 'シンガポール'),
  DialCode('+66', 'TH', 'Thailand', '泰国', 'タイ'),
  DialCode('+81', 'JP', 'Japan', '日本', '日本'),
  DialCode('+82', 'KR', 'South Korea', '韩国', '韓国'),
  DialCode('+84', 'VN', 'Vietnam', '越南', 'ベトナム'),
  DialCode('+86', 'CN', 'China', '中国', '中国'),
  DialCode('+90', 'TR', 'Turkey', '土耳其', 'トルコ'),
  DialCode('+91', 'IN', 'India', '印度', 'インド'),
  DialCode('+92', 'PK', 'Pakistan', '巴基斯坦', 'パキスタン'),
  DialCode('+93', 'AF', 'Afghanistan', '阿富汗', 'アフガニスタン'),
  DialCode('+94', 'LK', 'Sri Lanka', '斯里兰卡', 'スリランカ'),
  DialCode('+95', 'MM', 'Myanmar', '缅甸', 'ミャンマー'),
  DialCode('+98', 'IR', 'Iran', '伊朗', 'イラン'),
  DialCode('+212', 'MA', 'Morocco', '摩洛哥', 'モロッコ'),
  DialCode('+213', 'DZ', 'Algeria', '阿尔及利亚', 'アルジェリア'),
  DialCode('+216', 'TN', 'Tunisia', '突尼斯', 'チュニジア'),
  DialCode('+218', 'LY', 'Libya', '利比亚', 'リビア'),
  DialCode('+351', 'PT', 'Portugal', '葡萄牙', 'ポルトガル'),
  DialCode('+352', 'LU', 'Luxembourg', '卢森堡', 'ルクセンブルク'),
  DialCode('+353', 'IE', 'Ireland', '爱尔兰', 'アイルランド'),
  DialCode('+354', 'IS', 'Iceland', '冰岛', 'アイスランド'),
  DialCode('+355', 'AL', 'Albania', '阿尔巴尼亚', 'アルバニア'),
  DialCode('+358', 'FI', 'Finland', '芬兰', 'フィンランド'),
  DialCode('+359', 'BG', 'Bulgaria', '保加利亚', 'ブルガリア'),
  DialCode('+370', 'LT', 'Lithuania', '立陶宛', 'リトアニア'),
  DialCode('+371', 'LV', 'Latvia', '拉脱维亚', 'ラトビア'),
  DialCode('+372', 'EE', 'Estonia', '爱沙尼亚', 'エストニア'),
  DialCode('+380', 'UA', 'Ukraine', '乌克兰', 'ウクライナ'),
  DialCode('+420', 'CZ', 'Czech Republic', '捷克', 'チェコ'),
  DialCode('+852', 'HK', 'Hong Kong', '香港', '香港'),
  DialCode('+853', 'MO', 'Macau', '澳门', 'マカオ'),
  DialCode('+855', 'KH', 'Cambodia', '柬埔寨', 'カンボジア'),
  DialCode('+886', 'TW', 'Taiwan', '台湾', '台湾'),
];

/// 手机设置里的地区对应的区号。不在列表里的（和取不到时）用 +1。
String localeDialCode() =>
    dialCodeForRegion(
        WidgetsBinding.instance.platformDispatcher.locale.countryCode) ??
    '+1';

/// 两个字母的地区代码对应的区号，不在列表里为 null。
String? dialCodeForRegion(String? region) {
  final wanted = switch (region?.toUpperCase()) {
    'CA' => 'US',
    'KZ' => 'RU',
    final other => other,
  };
  for (final item in kDialCodes) {
    if (item.region == wanted) return item.code;
  }
  return null;
}

/// 安卓上手机所在国家的区号：按连着的网络或 SIM 卡。系统语言带的地区不准，
/// 人在新加坡、系统是「中文（中国）」的很多。其他平台和没有信号时为 null。
Future<String?> networkDialCode() async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return null;
  try {
    return dialCodeForRegion(await const MethodChannel('secure_chat/push')
        .invokeMethod<String>('deviceRegion'));
  } catch (_) {
    return null;
  }
}

/// 弹出选区号的卡片，返回选中的区号，没选返回 null。
Future<String?> pickDialCode(BuildContext context, AppLanguage language,
        {required String selected}) =>
    showTgSheet<String>(
        context, (_) => _DialCodeScreen(language: language, selected: selected));

class _DialCodeScreen extends StatefulWidget {
  const _DialCodeScreen({required this.language, required this.selected});

  final AppLanguage language;
  final String selected;

  @override
  State<_DialCodeScreen> createState() => _DialCodeScreenState();
}

class _DialCodeScreenState extends State<_DialCodeScreen> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _pick(DialCode item) =>
      // 卡片里自带一层导航，结果要从外面那层返回
      Navigator.of(context, rootNavigator: true).pop(item.code);

  @override
  Widget build(BuildContext context) {
    final text = AppText(widget.language);
    final mac = DesktopLayout.enabled;
    final query = _search.text.trim().toLowerCase();
    final shown = [
      for (final item in kDialCodes)
        if (item.matches(query)) item
    ];
    return Scaffold(
      backgroundColor: TgColors.of(context).sheet,
      body: Column(children: [
        TgHeader(
          title: text.t('login_country_code_select'),
          trailing: TgButton(
            icon: Icons.close_rounded,
            iconSize: mac ? 18 : 29,
            tooltip: text.t('close'),
            onPressed: () => closeTgSheet(context),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(Tg.side, 4, Tg.side, 8),
          child: SonarSearchField(
            hintText: text.t('login_country_code_search_hint'),
            controller: _search,
            query: query,
            onChanged: (_) => setState(() {}),
            onClear: () => setState(_search.clear),
          ),
        ),
        Expanded(
          child: shown.isEmpty
              ? Center(child: Text(text.t('login_country_code_no_results')))
              : ListView.builder(
                  padding: EdgeInsets.only(
                      bottom: MediaQuery.paddingOf(context).bottom + 12),
                  itemCount: shown.length,
                  itemBuilder: (_, i) => _row(shown[i]),
                ),
        ),
      ]),
    );
  }

  Widget _row(DialCode item) {
    final cs = Theme.of(context).colorScheme;
    final selected = item.code == widget.selected;
    final mac = DesktopLayout.enabled;
    final flagWidth = mac ? 30.0 : 40.0;
    final style = TextStyle(
        fontSize: mac ? TgMac.text : 17, height: 1.25, letterSpacing: 0);
    return TgDivided(
      show: true,
      indent: Tg.side + flagWidth,
      endIndent: Tg.side,
      child: Semantics(
        selected: selected,
        child: InkWell(
          onTap: () => _pick(item),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: mac ? 36 : 50),
            child: Padding(
              padding: EdgeInsets.symmetric(
                  horizontal: Tg.side, vertical: mac ? 5 : 8),
              child: Row(children: [
                SizedBox(
                  width: flagWidth,
                  child: ExcludeSemantics(
                    child: Text(item.flag,
                        textScaler: TextScaler.noScaling,
                        style: TextStyle(fontSize: mac ? 18 : 26, height: 1.2)),
                  ),
                ),
                Expanded(
                  child: Text(item.name(widget.language),
                      style: style.copyWith(color: cs.onSurface)),
                ),
                const SizedBox(width: 12),
                Text(item.code,
                    style: style.copyWith(color: TgColors.of(context).secondary)),
                if (selected) ...[
                  const SizedBox(width: 10),
                  Icon(Icons.check_rounded,
                      size: mac ? 17 : 22, color: cs.primary),
                ],
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
