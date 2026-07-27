# 声呐 · 暖版（SkinKind.sonar）落地计划

> 来源：Claude Design 项目「聊天应用重设计方案」→ `方向A 声呐 · 暖版.dc.html`
> 设计稿与 support.js 已导入 `design-previews/claude-design/`，可本地渲染比对。

## 决策（已与用户确认）

- **范围**：完整落地、分阶段推进。
- **接入方式**：作为**可选的第 4 套皮肤 `sonar`** 接入现有多皮肤架构；所有结构性改动 **gate 在 sonar 皮肤下**，`modernBusiness / cream / graphitePurple` 三套零影响。
- **字体**：打包 IBM Plex TTF 到 `assets/fonts/`（离线，不向 Google 发请求）。
  - `IBMPlexSans-Variable.ttf`（wght 轴，覆盖 400/500/600）→ family `IBM Plex Sans`
  - `IBMPlexMono-Regular/Medium.ttf` → family `IBM Plex Mono`
  - 拉丁/数字走 Plex；中文继续走系统 PingFang（fontFamilyFallback）。

## 设计规范（Design Rules）

1. **波形即指纹**：安全码渲染成折线波形（同一密钥 → 同一波形），当面比对。
2. **加密状态常驻但只占一行**：列表页/会话页顶部 hairline 状态行（绿点 + 等宽小字）。
3. **等宽字只给「机器信息」**：时间、时长、人数、密钥版本、安全码用 IBM Plex Mono；人话用比例字。
4. **呼吸感**：列表行上下各 18、分隔线不缩进（indent 0）、气泡行高 1.65、未读=绿点+数字。
5. **动效只做三处**：新消息 8px 上浮淡入 340ms；加密绿点 2.6s 呼吸；通话头像声呐环。
6. **暖度**：标题 32、头像外回声环（=安全码已核对）、悬浮药丸底栏、文案「说人话」。

## 配色 Token

| token | dark | light |
|---|---|---|
| scaffold/bg | `0A0E12` | `F5F7F8` |
| surface | `10151B` | `FFFFFF` |
| surfaceHigh/elevated | `151C24` | `E9EDF0` |
| outline | `1E2833` | `D5DBE0` |
| onSurface/text | `E8EEF3` | `0A0E12` |
| muted | `79899A` | `5C6B78` |
| primary | `3DDC97` | `00966A` |
| secondary | `7AE0FF` | `0284A8` |
| error/red | `FF6B6B` | `D14343` |
| 发出气泡底 | primary @10% | primary @10% |
| 发出气泡描边 | primary @26% | primary @26% |

气泡：`bubbleRadius 16`、`tailRadius 5`、发出=半透明底+描边（无阴影）、接收=surfaceHigh+outline 描边（无阴影）。

## Gating 策略

- 屏幕内用 `Theme.of(context).extension<SkinMeta>()?.kind == SkinKind.sonar` 判定。
- 尽量把**配色/气泡/字体**沉到 ThemeData，让现有屏幕自动生效；只有**结构差异**（方形头像、药丸底栏、加密行、波形、声呐环）才加 sonar 分支或独立 widget。

## 分阶段清单

### Phase 0 — 字体与资源（随 P1 合并）✅
- [x] 下载 IBM Plex Sans(Variable)/Mono TTF → `frontend/assets/fonts/`
- [x] `pubspec.yaml` 声明 `fonts:`（IBM Plex Sans 可变 / IBM Plex Mono 400+500）

### Phase 1 — 声呐皮肤上线 ✅（已在 web 预览验证亮/暗双模式）
- [x] `SkinKind.sonar`（app_skin.dart）+ `AppThemeSkin.sonar`（provider）
- [x] `AppSkin.sonarLightTheme()` / `sonarDarkTheme()`：tokens + `fontFamily 'IBM Plex Sans'` + PingFang 回退 + sonar `ChatBubbleMeta`
- [x] `ChatBubbleMeta` 增加可选 `sentBorderColor`；`chat_screen` 发出气泡渲染描边（其它皮肤 null 不变）
- [x] `main.dart` 接线：sonar → light/dark 双主题 + `ThemeMode.system`
- [x] `profile_screen` 皮肤选择器加入「声呐 · 暖版」+ i18n `theme_sonar`（en/zh/ja）
- [x] `flutter analyze` 0 error；`lib/dev/sonar_preview.dart` 预览工具验证配色/字体/气泡

> 验证方式说明：真机聊天界面在登录+后端之后，成本高；P2 起用 `lib/dev/sonar_preview.dart`
> 预览工具（web-server，绕开后端/插件）逐屏比对设计稿，最后在 iOS 模拟器跑一次真机走查。

### Phase 2 — 主链路结构（消息 + 单聊）✅（已在 web 预览验证）
- [x] `lib/ui/widgets/sonar/` 复用件：`SafetyWaveform`、`SkinAvatar`、`EncryptionHairline`、`SonarBottomNav`、`sonar_support`(isSonarSkin/sonarMono)
- [x] `conversations_tab`：内联 32px 标题 + 加密行(波形) + 全部/未读筛选 + 方形头像行 + 全宽分隔 + mono 时间/未读
- [x] `home_screen`：sonar 下悬浮药丸底栏（去 BackdropFilter）
- [x] `chat_screen`：会话头方形头像+回声环、顶部加密行(波形)；气泡由主题自动套用(16/5、发出 10%底+26%描边)

### Phase 3 — 好友 / 群组 / 我的 ✅（并行 Opus 子代理，各自 analyze 通过）
- [x] `profile_screen`（回声环头像 + 身份波形 + mono；补回删除账号入口、去掉重复齿轮）
- [x] `friends_screen`（方形头像 + tab + 已屏蔽）
- [x] `groups_screen`（加密行 + 方形 hub 图标 + mono 成员/未读）

### Phase 4 — 通话 / 来电 / 登录 ✅（并行 Opus 子代理，各自 analyze 通过）
- [x] `call_screen` 声呐环 + mono 计时 + 身份波形
- [x] `incoming_call_overlay` 来电卡片（波形 + 接听/拒绝）
- [x] `login_screen`（logo 回声环 + BAT TALK + 手机号/密码，复用全部现有 controllers/提交/口算题流程）
- 复用现有 `assets/icon/bat-talk.png`（白色声呐蝙蝠）

### Phase 5 — 验证与收尾 ✅
- [x] 全量 `flutter analyze`：0 error / 0 warning
- [x] 整包 `flutter run -d web-server -t lib/main.dart` 编译运行成功（全 5 屏构建级校验）
- [x] 可视验证：消息列表/底栏/波形（暗+亮）、单聊组件、**登录页（真实 controllers，白蝙蝠 logo + 回声环 + 手机号/密码）**
- [x] `superpowers:requesting-code-review`（Opus 只读审查）：多皮肤 gating 干净、其它 3 套皮肤逐字未动
- [x] **修复 Critical C1（安全）**：设计稿的「安全码已核对 / 波形即指纹 / 两边一样就没人在听」假设了本 App 不存在的安全码核对流程 → 会构成**虚假安全承诺**。已诚实化：删除所有「已核对/verified」断言，波形改述为**装饰性「身份波形」**（种子=公开身份），回声环降为纯装饰；保留真实成立的文案（端到端加密、只有你和 X 读得到、私钥不离开手机）。
- [x] **iOS 模拟器真机全量走查**（注册 sonartest01/02 两账号、切 sonar、日语 locale）：我的/好友/群组/消息/**单聊/通话/来电**全部逐屏验证，含两账号互拨看通话页 + 来电弹窗
- [x] 真机发现并修复 3 个 analyze 抓不到的 bug：① 消息/群组空态丢头部 ② ja 缺 friends_tab_list ③ 全新会话页缺加密行（提交 4895f00 / f3c65c1）

### 追加（真机走查后）
- **通话页字体加粗**：顶部加密行 w700+实心锁、姓名 w600、计时/控制标签 mono w500（`a104ea9`）。
- **SAS 安全校验 emoji**（`14612a9`）：从与对方的真实共享密钥派生 6 个 emoji
  （≈39bit，高于 Telegram 的 33bit），两端一致 → **对方身份密钥未被替换**，可当面核对。
  文案经安全审查修正：不声称「本次通话无中间人」（通话音频走 WebRTC DTLS-SRTP
  另一套密钥，SAS 校验的是身份密钥协商）。原始密钥不外泄，仅 sonar 皮肤触发派生。
- **日文假名缺字修复**（`fa4f551`）：sonar 正文改用系统默认字体。原方案用
  PingFang SC / Hiragino Sans GB 作 fallback（均为中文字体、无假名），导致
  「メッセージ」等假名变 `?`。IBM Plex Mono 仍保留给时间/数字。
- **头像不显示修复**（`981aa5a`）：自造的 `SkinAvatar` 漏了图片头像能力，导致 sonar 下
  个人/好友/私聊/群组头像全部丢失。已加 `avatarUrl` 参数并补齐全部调用点，统一走
  `AppConfig.resolveFileUrl`。真机验证通过。
- **真机（iPhone Xs / iOS 18.7.9）验收全部通过**：emoji 正常、头像正常、
  通话页 6 个 SAS 校验 emoji 显示正常。
- **emoji 豆腐块与本项目无关**：iPhone 17 / iOS 26.3 模拟器上所有 emoji 渲染成 `?`。
  已用 A/B 实验证明（切到改动前的 `005b7c2` 重建仍复现），且 **iPhone Xs 真机
  (iOS 18.7.9) 上 emoji 完全正常**。在该模拟器上不要为此改字体配置。

### 遗留说明
- `theme_skin_provider.dart` 验证期临时默认已还原为 `modernBusiness`。
- `pubspec.yaml` 的版本号变动是**改动前既有**的未提交修改（非本次引入），只有 `fonts:` 段是本次新增。
- 无真实身份公钥指纹的同步访问器；未来若要做真正的安全码核对，可用 `SignalProtocolService._computeFingerprint` 做种子，并**仅在用户真的比对后**才显示「已核对」。
