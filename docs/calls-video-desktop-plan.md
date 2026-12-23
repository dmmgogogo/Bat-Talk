# 一对一语音与视频通话：手机加 Mac 实施方案（2026-12-23）

范围：iOS、安卓、macOS 三端的一对一语音和视频通话。不做：群通话、网页端、画中画、屏幕共享、CallKit、安卓全屏来电、通话录制。

本文定方案、协议和任务拆分，代码按本文写；要偏离先改本文。它取代 [`desktop-and-distribution-plan.md`](./desktop-and-distribution-plan.md) 第 2.4 节「桌面不做通话」，并在 [`e2ee-hardening-implementation.md`](./e2ee-hardening-implementation.md) 1.5 节之上追加视频条款（1.5 的既有规则一条不改）。

依据标注：`[文档]` 官方文档或规范原文；`[代码引用]` 本仓库或插件源码；`[推测]` 没有取到原文或没有实测的判断；`[待实测]` 必须在第 9 节的验证里得出结论，再回写本文。

---

## 1. 结论

| # | 事项 | 结论 |
|---|---|---|
| 1 | 视频怎么协商 | **建立通话时一次协商完，之后永不重新协商。** 密文通话的 offer 固定带三段：音频、视频（收发方向，起初不挂摄像头）、一条控制用的数据通道。开关摄像头只做「换轨」加一条数据通道消息，不经过服务器。语音通话中开视频和直接拨视频是同一条路径 |
| 2 | 为什么不重新协商 | 三处现状都不允许：规格 1.5 写明同一 `call_id` 下不重新协商；主叫只接受一次 answer；服务器接听后只转发 ICE、校验码、挂断，通话中再发 offer 会被当成一通新来电 |
| 3 | 视频与加密 | **视频只存在于密文信令的通话里，拨视频一律发密文**，不看 `kSendEncryptedCall`。明文通话保持纯语音，SDP 与现在逐字节同构，对 1.9.0 零变化 |
| 4 | 服务器能否看到视频 | 不能。音频、视频、数据通道共用一条 DTLS 连接和同一个证书指纹，指纹在密文 offer、answer 里，并进校验 emoji。服务器只能看到流量大小 |
| 5 | 来电隐私 | 视频来电有两个接听方式：「视频接听」接通后打开本机摄像头，「语音接听」保持关闭，之后可以自己开。只有用户在本机亲手点了「视频接听」才会自动打开（条件见第 3 节「被叫」一段），对方、服务器、本账号的其他设备都不能触发 |
| 6 | Mac 通话界面 | **主窗口内的浮层**，可收成一条通话条，通话时照常聊天。不做独立窗口（理由见 5.1） |
| 7 | Mac 来电 | 应用在运行就响（窗口在前台、后台、隐藏、最小化都响）：铃声、系统通知、Dock 跳动、应用内来电框。**应用退出后不响**，电脑没有远程推送 |
| 8 | 后端 | 信令零改动。只改一句推送文案；TURN 限速是运维配置，需确认后再动 |
| 9 | flutter_webrtc | 0.12.11 具备所需接口，本批不升级。先做第 9.1 节的冒烟验证，出现 8.3 列出的阻断项才升级 |
| 10 | 1.10.0 | **建议不随 1.10.0 首版**，放进下一个商店包（下称 1.11.0）。1.10.0 只需通过一项兼容实测（见 10.2） |

主要取舍：

- 选「一次协商」而不是「通话中升级时重新协商」：后者要改后端路由、改规格 1.5、让主叫能接受第二个 answer，等于给服务器多开一个插手的时机。代价是每通密文通话的 SDP 变大（见 3.6），以及依赖「不挂轨的发送端之后再换轨」在三端都可用 `[T0a 已测：安卓模拟器用摄像头通过；iOS 模拟器和 Mac 用合成画面通过；真机和 Mac 真实摄像头待测，见 9.1.1]`。实测不通过时退回「拨打时定类型、接通后不能升级」，协议字段不变。
- 选「视频一律密文」而不是「跟着开关走」：新功能没有理由以可被服务器中间人的方式上线。代价见 4.1：对 1.9.0 拨视频会失败，而不是降级成语音。

---

## 2. 现状（读代码得出）

### 2.1 客户端

- `CallService`（`frontend/lib/services/call_service.dart`，1826 行）只做语音：`getUserMedia({'audio': true, 'video': false})`，`offerToReceiveVideo: false` `[代码引用：_prepareMedia 527 行、makeCall 356 行、answerCall 834 行]`。
- 每通电话一个 `CallSignaling`，格式（明文或密文）创建时定下，不混用 `[代码引用：call_signaling.dart]`。主动拨打用哪种由 `kSendEncryptedCall` 决定，目前为 `false` `[代码引用：e2ee/e2ee_flags.dart]`。
- 密文载荷用 `StrictJson` 按字段名取值，**多出的字段被忽略，不报错** `[代码引用：e2ee/e2ee_primitives.dart 155 行起，只有按名取值的方法]`。
- `parseDtlsFingerprint` 要求整份 SDP 的指纹去重后恰好一条 `[代码引用：call_signal_codec.dart 779 行]`。
- 密文长度上限 `_maxCiphertextLength = 0xFFFF`，注释写的是「只有音频的 SDP 只有几 KB」`[代码引用：call_signal_codec.dart 58 行]`。
- 接通后连接状态变成 disconnected 或 failed **都不挂断**，一直等它自己恢复；没有 ICE 重启 `[代码引用：call_service.dart 1349 行起]`。
- 桌面：`DesktopCaps.calls` 为 `!isDesktop`；连接带 `call=0`；不初始化 `CallService`；收到通话信令直接丢弃 `[代码引用：platform/desktop_caps.dart 26 行、websocket_service.dart 269、396、451 行、main.dart 626 行、auth_service.dart 509 行]`。
- 通话页 `CallScreen` 是推到根导航上的整页，铃声、计时、结束提示、发通话记录都写在页面里 `[代码引用：ui/screens/call/call_screen.dart]`。来电是根导航上的不可关闭对话框 `[代码引用：incoming_call_overlay.dart]`。
- 通话记录是一条类型 10 的加密消息，内容 `{"duration","reason","connected"}`，由主叫发 `[代码引用：call_screen.dart _sendCallRecordMessage]`。
- 「强制中继」是**编译期常量** `TURN_FORCE_RELAY`，默认关，不是用户设置项 `[代码引用：config/app_config.dart 162 行]`。任务描述里说的「现有设置」在代码里不存在。
- 没有找到通话记录预留的语音、视频类型：`wip/calls` 分支与当前提交相同，仓库里搜不到相关字段。本文在 3.5 自定字段名，CallsTab 任务若已另有命名，以它为准并改本文。

### 2.2 后端

- 通话信令纯转发，只看类型和 `metadata` 里的 `call_id`、`reason` `[代码引用：backend/services/websocket/hub_calls.go 文件头注释]`。
- 接听后只转发 `call_ice`、`call_sas`、`call_hangup` `[代码引用：hub_calls.go routeAnswered 397 行]`；任何 `call_offer` 都走 `handleCallOffer` 新建响铃记录 `[代码引用：249 行]`。未登记的 `call_*` 类型被丢弃并记警告 `[代码引用：client.go 161 行]`。
- 多设备：被叫全部支持通话的在线连接都收到 offer；第一台接听后其余收到 `call_handled_elsewhere`；带 `reason` 的拒接只算这一台自动回绝 `[代码引用：hub_calls.go，规格见 multi-device-implementation.md 第 7 节]`。
- 来电推送只发给手机设备行，文案写死「某某 的语音通话」`[代码引用：services/push/manager.go 159 行、hub_calls.go phoneDeviceIDs]`。
- `call_offer` 只查屏蔽和频率，**不查好友关系** `[代码引用：hub_calls.go handleCallOffer]`。客户端只有解得开密文 offer 才响铃。
- WebSocket 单条消息上限 512KB `[代码引用：services/websocket/types.go 105 行]`。
- TURN 凭证：`GET /api/v1/call/turn-credentials`，用户名 `过期时间戳:用户号`，口令是 HMAC-SHA1，默认有效 600 秒；配置项在 `[turn]` 段 `[代码引用：controllers/api/call_controller.go]`。

### 2.3 平台配置

- iOS `UIBackgroundModes` 只有 `remote-notification`，没有 `audio`、`voip`；没有 CallKit、PushKit `[代码引用：ios/Runner/Info.plist 54 行]`。
- 安卓清单里有 `CAMERA`、`RECORD_AUDIO`，没有通话用的前台服务类型，没有 `USE_FULL_SCREEN_INTENT` `[代码引用：android/app/src/main/AndroidManifest.xml]`。
- macOS：沙盒，权限里已有 `network.client`、`network.server`、`device.camera`、`device.audio-input` `[代码引用：macos/Runner/Release.entitlements]`。关窗口是隐藏不是退出 `[代码引用：MainFlutterWindow.swift windowShouldClose]`。
- 三端 Info.plist 的摄像头、麦克风说明都没提视频通话（见第 8 节）。
- Flutter 3.41.6；flutter_webrtc 0.12.11（原生库 WebRTC-SDK 125.6422.06，走 CocoaPods）`[代码引用：pubspec.lock、macos/Podfile.lock]`。

---

## 3. 协议

### 3.1 总则

1. 明文通话不变：只有音频，不带视频段和数据通道，不带任何新字段。
2. 密文通话（收到密文 offer，或自己用密文拨打）一律按 3.2 建连接。
3. **拨视频时这一通的 `encrypted` 固定为真**：在 `makeCall` 里给 `CallSignaling.outgoing(encrypted: …)` 传真，与 `kSendEncryptedCall` 无关。**不能去改 `_sendEncryptedCall`**，它同时决定是否拒绝明文来电 `[代码引用：call_service.dart _handleIncomingCall 里的 if (_sendEncryptedCall) 分支]`；拨过视频之后，明文语音来电必须照常能接。`kSendEncryptedCall` 继续只决定拨语音时用哪种。
4. 一通电话只有一次 offer、一次 answer。不新增信令类型，不改 `CallSignalType`、`_seqAllowed`、附加认证数据。

### 3.2 连接与 SDP

密文通话的连接配置在现有三项之外加两项：

```
bundlePolicy: 'max-bundle'
rtcpMuxPolicy: 'require'
```

主叫在 `createOffer` 之前依次：

1. 挂上麦克风音轨（同现在）。
2. `addTransceiver(kind: video, direction: SendRecv)`，**不带轨**。
3. `createDataChannel('bt-ctl', ordered: true)`。

被叫 `setRemoteDescription` 后：给对方建出来的视频收发器把方向设为 `SendRecv`（不挂轨，否则 answer 里是只收，之后换轨也发不出去 `[T0a 已测，安卓模拟器、iOS 模拟器、Mac 一致，见 9.1.1：不设时 answer 为 a=recvonly，被叫换轨后主叫解码 0 帧；设了之后为 a=sendrecv，双向都出画面]`），监听 `onDataChannel`，只接受标签为 `bt-ctl` 的第一条，其余关闭。

新增检查（纯函数 `requireSingleBundle(sdp)`，放在 `call_signal_codec.dart`，密文通话的本端和对端 SDP 都要过）：

- 有且只有一行 `a=group:BUNDLE`，且列出了全部 `a=mid`。
- 被拒绝的媒体段（端口为 0）不要求在 BUNDLE 里。
- 不满足时抛 `E2eeDtlsFingerprintException`，按现有「安全检查未通过」处理。

依据：

- 所有媒体通道必须用 SRTP，数据通道必须用 DTLS，每个媒体通道都必须提供 DTLS-SRTP `[文档：RFC 8827 第 6.5 节，https://www.rfc-editor.org/rfc/rfc8827.html]`。
- 信令服务器可以替换指纹做中间人，除非双方另行核对 `[文档：RFC 8827 第 9.1 节]`。本项目的应对是规格 1.5：指纹在密文里，并进校验 emoji。
- `max-bundle` 只为一条通道收集候选，全部媒体走同一条传输 `[文档：W3C WebRTC，RTCBundlePolicy，https://www.w3.org/TR/webrtc/]`。
- 因此视频轨和数据通道与音频共用同一次 DTLS 握手和同一个证书，**现有指纹校验和校验 emoji 原样覆盖视频，不需要新的密码学** `[T0a 已测，安卓模拟器、iOS 模拟器、Mac 一致，见 9.1.1：同一份 SDP 里各段指纹去重后只有一条，a=group:BUNDLE 只有一行并覆盖全部 mid。主叫和被叫各有自己的证书，两份 SDP 的指纹互不相同是正常的]`。

### 3.3 密文载荷新增字段

| 信令 | 字段 | 取值 | 含义 |
|---|---|---|---|
| `call_offer` 明文载荷 | `media` | `"video"`；语音不写这个字段 | 主叫的拨打意图，只用于被叫界面和通话记录 |
| `call_answer` 明文载荷 | `video` | `true`；不支持时不写 | 被叫支持 3.4 的控制通道 |

- 两个字段都在密文里，受现有认证保护。缺省分别按「语音」「不支持」。
- 语音 offer 不写 `media`，现有固定测试向量保持逐字节不变。
- 接收端忽略不认识的字段（2.1 已核对），所以不带视频能力的密文版本（如 1.10.0）收到这样的 offer 会当成语音来电，回的 answer 里没有 `video`。
- **主叫只有在收到 `video: true` 之后才允许把摄像头轨挂到发送端。** 否则关掉预览，提示「对方的版本不支持视频，已转为语音通话」，通话继续。

`metadata`（明文、服务器可见）不加通话类型。只加一个提示用的标记：新版客户端回 `call_ringing` 时带 `"video": 1`。主叫拨的是视频时：

- **只统计带发送方的振铃。** 被叫没有设备在线时，服务器会自己发一条没有发送方、没有标记的振铃（等推送唤醒手机）`[代码引用：hub_calls.go startRinging 末尾]`，这一条不算数，否则最常见的情况会误报。
- 收到过带发送方的振铃、且其中没有一条带标记：等待界面显示「对方的版本可能不支持视频通话」。之后任何一台设备的振铃带了标记，提示消失。现在 `_handleRinging` 只处理第一条振铃 `[代码引用]`，要改成后到的也能更新这个提示（状态仍只切换一次）。
- 它不参与任何判断。服务器抹掉它只会多显示一句提示。

### 3.4 控制通道

数据通道 `bt-ctl`，可靠、有序，内容是 UTF-8 JSON 文本，单条不超过 256 字节。

```
{"t":"cam","on":true,"n":1}
```

- `t`：消息类型，目前只有 `cam`。不认识的类型忽略。
- `on`：发送方自己的摄像头是否在发送。
- `n`：发送方自增序号，从 1 开始。接收方只接受比已见最大值更大的。

规则：

- 消息只描述发送方自己，**不存在让对方开摄像头的消息**。
- 开摄像头：先 `replaceTrack(摄像头轨)`，成功后发 `on:true`。关摄像头：先发 `on:false`，再 `replaceTrack(null)`，再停止采集（摄像头指示灯熄灭）。
- 显示对方画面的条件：最近一条 `cam` 为 `on:true`。收到 `on:false` 立刻换回头像，不等画面断流。
- 每秒最多处理 10 条，超出丢弃；超长、不是 JSON、字段类型不对的丢弃。
- 计时从**媒体连通**算起，不是从「接通」算起：`_onCallConnected` 在 answer 发出或收到时就触发，早于 ICE 连通，走中继时可能差好几秒 `[代码引用：call_service.dart answerCall、_handleCallAnswer]`。媒体连通后 5 秒通道还没打开：摄像头按钮置灰并提示「视频暂不可用」，语音不受影响。通道之后打开了就恢复可用，不是一次定终身。
- `replaceTrack` 不需要重新协商，传空值即停止发送 `[文档：W3C WebRTC，RTCRtpSender.replaceTrack：「…with another track provided (or with a null track), without renegotiation」]`。插件把空轨传给原生的 `setTrack:nil` `[代码引用：flutter_webrtc-0.12.11 macos/Classes/FlutterWebRTCPlugin.m rtpSenderReplaceTrack]`。

### 3.5 通话记录

- 视频通话的记录内容加 `"media":"video"`；语音不加字段，保持现状。
- 「视频通话」的判定：主叫拨的是视频，或通话中任一方开过摄像头。
- 旧版只读 `connected`、`duration`、`reason` 三项，其余忽略，会显示成「语音通话」加时长，不报错 `[代码引用：main 分支 chat_screen.dart _buildCallContent]`。
- 新版气泡显示「视频通话」，点击按原类型回拨。

### 3.6 SDP 大小

带视频段和数据通道的 SDP 比纯音频大，实测 3.3 到 6KB，远小于 65535 字节的密文上限和 512KB 的消息上限，用不着 `setCodecPreferences`。`[T0a 已测，字节数：]`

| 环境 | offer | answer（SendRecv） | 收集完本机候选后（主叫 / 被叫） |
|---|---|---|---|
| 安卓模拟器，三段 | 3745 | 3518 | 4371 / 3934 |
| Mac，三段（声音不带轨） | 4135 | 3854 | 5186 / 4737（被叫视频为只收时） |
| iOS 模拟器，四段（多一个声音段，原因见 9.1.1） | 4925 | 4795 | 5288 / 5159 |

以上没有中继候选，真实通话会再多几行。A1 用真实样本加一条长度测试，并把 58 行的注释改掉。超过 40KB 时用 `setCodecPreferences` 只留 H264 和 VP8 `[代码引用：插件方法表里有 setCodecPreferences]`。

### 3.7 状态机

`CallState` 六个状态不变。新增一份只在通话存续期间有效的视频状态，由 `CallService` 以 `ValueListenable<CallVideoState>` 暴露：

| 字段 | 取值 | 变化时机 |
|---|---|---|
| `intent` | 语音、视频 | 拨打时定；被叫取自 offer 的 `media` |
| `available` | 未知、可用、暂不可用、不可用 | 明文通话恒为不可用。密文通话：主叫收到 answer 时，没有 `video` 即不可用（不再变）；有 `video` 以及被叫一侧，要等控制通道打开才是可用，媒体连通 5 秒还没打开为暂不可用，打开后变可用 |
| `localCamera` | 关、开启中、开 | 用户操作；进后台、关窗口、权限被拒时回到关 |
| `remoteCamera` | 关、开 | 只由对方的 `cam` 消息改变 |
| `cameraFacing` | 前、后（手机） | 用户翻转 |

主叫拨视频的顺序：

1. 首次使用先弹应用内说明（6.1），再请求摄像头权限。被拒或没有摄像头：`intent` 改回语音，照常拨打，提示原因。
2. 开始本地采集，只用于本机预览，**不挂到发送端**。
3. 建连接、发密文 offer（`media: "video"`）。
4. 收到 answer：`video` 为真且控制通道打开后，挂轨并发 `cam on`。否则按 3.3 降为语音。

被叫：响铃界面显示「视频来电」；可以「视频接听」「语音接听」或「拒绝」。两种接听都走现有 `answerCall()`，协商完全相同，都不碰摄像头。

「视频接听」另外在 `CallService.openCameraOnConnect` 登记这一通。下面全部满足，通话界面才打开一次摄像头：

1. 用户在本机来电框上点了「视频接听」，登记时来电正在响、编号对得上、内容已解密并标明是视频。
2. 已接通，控制通道在加密连接里打开（`available`）。
3. 从点击到看完说明没有切到后台（Mac 是关窗口，接通前也算），视频没有变成暂不可用，摄像头还关着。

不满足就作废，之后要用户自己点。第一次使用照样先弹说明（6.1）再请求系统权限；不同意就以语音继续，没有权限时还会提示原因；对方的来电没有视频段时提示已转为语音。看说明时通话结束，说明跟着关掉。等权限时挂断、切后台，迟到的摄像头当场停掉。其他接听入口默认不登记，也就不开摄像头。

通话中任一方：`available` 为可用时可以随时开关摄像头，不分语音还是视频来电。

---

## 4. 兼容与安全

### 4.1 与旧版互通

| 场景 | 表现 | 依据 |
|---|---|---|
| 新版拨语音给 1.9.0（开关未打开） | 与现在完全相同：明文，SDP 不含视频段 | 3.1 第 1 条 |
| 1.9.0 拨给新版（含 Mac） | 明文来电，按现有规则接受，纯语音 | `[代码引用：call_service.dart _handleIncomingCall]` |
| **新版拨视频给 1.9.0** | 1.9.0 不解析内容就响铃；用户点接听时解析失败，只在本机结束，不回任何信令；主叫 30 秒后显示无人接听。**不崩溃，不会无限响铃** | `[代码引用：main 分支 call_service.dart 296 到 409 行；当前 _startRingTimer 1655 行；后端 expireRinging]` |
| 新版拨视频给有密文但没视频的版本（如 1.10.0） | 当成语音来电，接通后主叫提示「对方的版本不支持视频，已转为语音通话」 | 3.3。**1.10.0 能否正常应答含视频段的 offer `[待实测]`，见 10.2** |
| 1.9.0 收到带 `media` 的通话记录 | 显示成语音通话 | 3.5 |
| 1.9.0 的手机与新版 Mac 同账号 | 来电两台都响；手机先自动回绝时 Mac 继续响 | `[代码引用：hub_calls.go finishIfAllDeclined 把在线连接算在内]` |

对 1.9.0 拨视频的体验差（对方点了接听却报错）。主叫侧用 3.3 的振铃标记提前提示。这是「视频一律密文」的代价，列在第 11 节请用户确认。

### 4.2 服务器能做什么、不能做什么

| 服务器的动作 | 结果 |
|---|---|
| 替换、篡改 offer 或 answer 的 SDP（含指纹、视频段） | 密文认证失败，不接通 |
| 把视频通话的 offer 改成语音，或反过来 | `media` 在密文里，改不了 |
| 抹掉 answer 里的 `video` | 在密文里，改不了 |
| 通话中插入新的 offer | 客户端当成同一个人的重复来电或忙线处理，不影响当前通话 `[代码引用：call_service.dart 重复来电与忙线分支]` |
| 伪造「对方开了摄像头」「请你开摄像头」 | 控制消息走 DTLS 内的数据通道，服务器碰不到；协议里也没有后一种消息 |
| 抹掉振铃标记 | 多显示一句提示 |
| 丢弃信令、挂断通话、观察流量大小和时长 | 能做到。设备因改密码、被移除、账号删除被踢下线时，服务器就用伪造的 `call_hangup` 替它通知对方，没有新增能力。流量明显变大时可以猜出开了视频 |

仍然成立的限制（与规格 1.5 相同）：校验 emoji 需要双方口头核对才有意义；明文语音通话在开关打开前仍可被服务器中间人，通话页继续标注「信令未加密」，**明文通话里没有摄像头按钮**。

### 4.3 新增的攻击面

- 开视频等于把视频解码器暴露给对端数据。0.12.11 的原生库是 2024 年的分支，之后的安全修复没有包含 `[推测：没有逐条核对公告]`。能打进来电的人：服务器不查好友关系（2.2），客户端要求本机已有对方的公钥记录并且解得开。A5a 要核对「没有公钥记录的陌生人」是否会被自动拉取公钥后响铃，写进测试。
- 未接听前不创建连接，对方的媒体数据到不了本机 `[代码引用：answerCall 才调用 _prepareMedia]`。这一点不能因为做视频而改变（不做「响铃时预览对方画面」）。

---

## 5. Mac

### 5.1 通话界面：主窗口内的浮层

Telegram 桌面版的一对一通话是独立窗口：`Calls::Panel` 自己持有一个窗口，标题是对方名字，有最小尺寸和全屏切换 `[代码引用：telegramdesktop/tdesktop，Telegram/SourceFiles/calls/calls_panel.cpp，window()->setTitle、setMinimumSize、showFullScreen；calls_instance.cpp 里 _currentCallPanel = std::make_unique<Panel>]`。

本项目不照搬，用主窗口内的浮层：

- Flutter 的独立窗口要另起一个引擎，通话服务是单例，状态和原生连接都不共享。flutter_webrtc 的多引擎问题到 1.6.2 之后才修（`sharedSingleton` 被第二个引擎顶掉、按引擎解析插件实例）`[文档：flutter_webrtc CHANGELOG 1.6.2+hotfix.4、1.6.3]`，0.12.11 上风险高。
- 浮层能满足「通话时继续聊天」。独立窗口多出来的好处只有「切到别的应用时小窗置顶」，属于画中画，本次不做。

布局：

- **展开**：盖住右侧详情栏（左侧会话列表仍可见可点）。视频通话接通后始终有两个画面：默认对方铺满、自己在右下角小窗；开着摄像头的显示画面，关着的显示头像。点小窗互换，拖动停靠四角，收起再展开不变，下一通恢复默认。小窗始终让开按钮排（收起时也是），互换后 300 毫秒内按钮不接受点击，避免连点误触。双方都没开过摄像头的语音通话没有小窗，显示头像和波形；中途任一方开了摄像头就进入双画面。底部一排按钮：静音、摄像头、设备、全屏、收起、挂断。校验 emoji 和「信令未加密」标注沿用现有组件。
- **收起**：详情栏顶部一条通话条（对方名字、时长、静音、挂断），点它展开。收起时摄像头不自动关，条上显示摄像头图标。
- 点左侧别的会话：浮层自动收起，右侧正常打开聊天。
- **全屏**：浮层铺满整个窗口内容区。系统级全屏交给窗口的绿色按钮，不加原生代码。
- 手机端仍是整页，双画面的规则相同。

### 5.2 来电

应用在运行时（窗口前台、后台、隐藏、最小化）：

1. 应用内铃声（现有 `RingtoneService`，桌面已验证能播放 `[代码引用：desktop-and-distribution-plan.md 2.5 表 just_audio 一行]`）。
2. 应用内来电框（沿用现有对话框，标明语音或视频，视频来电有两个接听方式）。
3. 窗口不在前台时再加：系统通知（标题是对方名字，正文「语音来电」或「视频来电」，标识用 `call-<call_id>`），Dock 图标跳动。点通知显示主窗口。**通知上不放接听按钮**，接听必须在应用内。
4. 来电结束（对方挂断、其他设备接听或拒接、超时）：停铃、关来电框、撤回这条通知。

窗口是否在前台沿用 `DesktopNotifier` 的判断（生命周期是否为 resumed）`[代码引用：services/desktop_notifier.dart]`，不为它新增原生到 Dart 的通道。`desktop_bridge.dart` 约定不能另设方法处理器；原生到 Dart 只有一条现成的路：`NativeBridge.sendMenuCommand` → `main.dart` 的处理器 → `DesktopBridge.menuCommands` `[代码引用：NativeBridge.swift 103 行、main.dart 85 行、desktop_bridge.dart 93 行]`，5.5 的退出复用它。

如实说明：

- **应用退出（Cmd+Q）后不响。** 电脑不登记远程推送 `[代码引用：DesktopCaps.remotePush]`，服务器只给手机发来电推送。关窗口不是退出，仍然会响。
- 电脑休眠时连接断开，不响。唤醒后若还在 30 秒响铃期内，服务器会补投 `[代码引用：hub_calls.go callDeviceConnected]`。
- 窗口长时间隐藏后系统可能降低应用的调度优先级，来电是否仍能在两秒内响 `[待实测]`。现有的新消息通知走同一条连接，没有这方面的问题记录。

Mac 与手机同时响、一端接听或拒接后其余停止：服务器已经实现，Mac 只要带 `call=1` 连接即可，不用改后端。Mac 没有麦克风权限时点接听，回带 `device_error` 的拒接，只代表这一台，手机继续响 `[代码引用：call_service.dart _handleSetupError]`。

### 5.3 设备

- Mac 没有「听筒、外放」之分，隐藏扬声器按钮，换成设备菜单：麦克风、扬声器、摄像头各一组。
- 枚举和选择：`enumerateDevices` 在 macOS 返回视频输入、音频输入、音频输出三类；`selectAudioInput`、`selectAudioOutput` 调音频模块的 `setInputDevice`、`setOutputDevice`；设备插拔有 `onDeviceChange` 事件 `[代码引用：flutter_webrtc-0.12.11 macos/Classes/FlutterRTCMediaStream.m getSources、selectAudioInput、selectAudioOutput；FlutterWebRTCPlugin.m setDevicesUpdatedHandler]`。
- 换摄像头：用所选 `deviceId` 重新采集一条轨，`replaceTrack` 后停掉旧轨 `[推测]`。插件的 `switchCamera` 在 macOS 源码里没找到实现，不用它。
- `enableSpeakerphone`、`ensureAudioSession` 只在 iOS 编译 `[代码引用：FlutterWebRTCPlugin.m 1012 行的条件编译]`。`CallService` 在 macOS 上跳过 `_configureCallAudioSession` 和 `_applyAudioRoute`。
- 通话中拔掉正在用的耳机：收到设备变化事件后刷新菜单；系统是否自动切到默认设备 `[待实测]`，不行就在事件里主动选默认设备。
- 回声消除：0.12.11 在 macOS 上没有用系统的语音处理，这项能力 1.5.0 才加 `[文档：CHANGELOG 1.5.0]`；它靠 WebRTC 自带的软件回声消除 `[推测]`。用内置扬声器加内置麦克风通话是否有回声 `[待实测]`，是升级插件的头号触发条件。

### 5.4 权限、沙盒、通用二进制

- 权限申请：插件在 macOS 上通过 `AVCaptureDevice requestAccessForMediaType` 申请 `[代码引用：FlutterRTCMediaStream.m 596 行起]`。被拒时提示去「系统设置 → 隐私与安全性」打开，并提供跳转。
- 沙盒：所需四项权限已有（2.3）。插件 README 要求的网络两项都在。
- 通用二进制：本机没有装 Pods，无法在本次核对。构建后执行：

```bash
find build/macos/Build/Products/Release -name WebRTC -type f | head -1 | xargs lipo -archs
```

  应同时输出 `x86_64` 和 `arm64`。`[T0a 已测：借 release/lib/lipo_compat.sh 编 Release，最终 .app 里的主程序、WebRTC.framework、flutter_webrtc.framework 都是 x86_64 加 arm64；没有在 Intel Mac 上运行过]`

### 5.5 休眠、换网、关窗口、退出

| 情况 | 处理 |
|---|---|
| 通话中关窗口 | 窗口隐藏，通话继续。**摄像头自动关闭**并通知对方；发一条系统通知「通话仍在进行」，点它回到窗口 |
| 通话中 Cmd+Q | 先挂断再退出。做法：Dart 在通话开始、结束时调 `setCallActive`；原生在 `applicationShouldTerminate` 里发现通话进行中，就经 `sendMenuCommand("quit_requested")` 通知 Dart 并回答稍后退出，Dart 挂断后调 `confirmQuit`；原生另设 2 秒兜底，到时直接退出。挂断信令没发出去时，服务器 60 秒后自己清记录 `[代码引用：hub_calls.go callResumeTimeout]`，对方靠 5.5 的断线规则结束 |
| 通话中这台设备被踢下线（改密码、被移除、账号删除） | 服务器断开它，并替它给对方发 `call_hangup`（`reason: "offline"`，发送者是被踢的一方），立即结束。发起改密码的那台会重连，不挂断；普通断线、切后台不走这里 |
| 通话中合盖休眠 | 连接中断。唤醒后按下一行处理 |
| 换网络（Wi-Fi 换有线、换热点） | 没有 ICE 重启（它需要重新协商，本次不做）。地址没变可以自己恢复，变了多半恢复不了 `[推测]` |
| 接通后连接 failed，或 disconnected 持续 30 秒 | **建议新增：结束通话，提示「网络中断，通话已结束」。** 现在是有意不挂断、一直等 `[代码引用：call_service.dart 1349 行起的注释]`。这条同时改变手机语音的行为，所以放在第 11 节由用户定；没同意就不做，Mac 休眠后的通话要用户手动挂断 |
| 通话期间防止闲置休眠 | 通话开始时申请一个活动声明，结束时释放 `[推测：计划用 ProcessInfo.beginActivity，文档正文没取到，C2 实现前先读 https://developer.apple.com/documentation/foundation/processinfo ]` |

---

## 6. 手机端与隐私

### 6.1 摄像头

- 首次开摄像头前（拨视频或通话中点摄像头）弹一次应用内说明：「开启后对方能看到你的画面。画面端到端加密，服务器看不到。随时可以关闭。」确认后才触发系统权限框。之后不再弹，因为每次开启都来自用户自己的点击。
- 来电用「语音接听」时摄像头保持关闭；用「视频接听」时接通后打开，条件见第 3 节「被叫」一段。
- 应用进后台、锁屏、（Mac）关窗口：自动关摄像头并通知对方，回来后**不自动恢复**，显示「摄像头已关闭」。iOS 在后台本来就会中断采集 `[推测：Apple 文档 AVCaptureSession.InterruptionReason.videoDeviceNotAvailableInBackground，正文没取到]`，主动关是为了让对方界面和指示灯状态一致。
- 摄像头开着时，自己的画面始终可见（小窗，或互换后铺满），不能被完全遮住（符合「使用摄像头要有清楚的指示」`[文档：App Store 审核指南 2.5.14]`）。
- 关摄像头必须真的停止采集。插件在销毁轨时调用采集器的停止回调 `[代码引用：FlutterWebRTCPlugin.m videoCapturerStopHandlers]`；指示灯是否熄灭 `[待实测]`。

### 6.2 各项配置

| 项 | 做法 | 依据 |
|---|---|---|
| 前后摄像头 | `Helper.switchCamera(track)` | `[代码引用：flutter_webrtc lib/src/helper.dart]` |
| 扬声器 | 不变，接通后默认外放；视频下不提供听筒以外的新路由 | `[代码引用：call_service.dart _isSpeakerOn = true]` |
| 采集参数 | 640×480，24 帧，前置。写成纯数字：`{'width': 640, 'height': 480, 'frameRate': 24, 'facingMode': 'user'}`。`mandatory` 的 `minWidth` 写法（数字或字符串）在安卓上也生效，真机测完再定用哪种；**`{ideal: n}` 在安卓上不生效，会变成默认的 1280×720、30 帧** | `[文档：CHANGELOG 1.8.0「fix(android): apply {ideal: n}…」]`；`[代码引用：GetUserMediaImpl.java getConstrainInt 查 ideal 时查错了对象]`；`[T0a 已测，安卓模拟器：纯数字和 mandatory 采集 640×480，ideal 采集 1280×720；请求 24 帧，模拟摄像头实际只有 8 到 12 帧]`。真机帧率、iOS 和 Mac 的真实采集 `[待实测]` |
| 码率上限 | 发送端 `setParameters`，视频 `maxBitrate` 800000。接通后重新 `getSenders()` 取参数，改完再设 | `[文档：W3C WebRTC maxBitrate]`；`[T0a 已测，安卓模拟器、iOS 模拟器、Mac 都生效，数据见 9.1.1]` |
| 旋转 | 应用支持横屏 `[代码引用：ios/Runner/Info.plist 85 行]`。画面方向由原生库随帧携带 `[推测]`；界面用 `RTCVideoView` 的 cover 模式，横竖屏都能用即可，不单独做横屏布局 | `[待实测]` |
| 屏幕常亮 | 摄像头开着或在看对方画面时保持亮屏。优先加 `wakelock_plus`；与 Flutter 3.41.6 装不上时，改为在各端现有原生通道加 `setKeepAwake` | 版本兼容 `[待实测]` |
| 安卓权限 | 插件在 `getUserMedia` 时自己申请 `CAMERA`、`RECORD_AUDIO` | `[代码引用：android/…/GetUserMediaImpl.java 166、419 行]` |
| 安卓渲染 | 0.12.11 还在用旧的纹理接口，0.12.12 才迁到新接口并修过「回前台不出画面」 | `[文档：CHANGELOG 0.12.12、0.12.12+hotfix.1]`；`[T0a 已测，安卓模拟器 Android 16：两个画面都能显示，切后台 12 秒再回来画面恢复并继续更新]`；真机 `[待实测]` |
| 画中画 | 不做 | — |

### 6.3 后台与锁屏（现状不变，如实写）

- iOS 没有 `audio` 后台模式，应用切到后台后通话不保证继续。安卓没有前台服务，同样。这是现有语音通话就有的限制，**本次不改**：加后台模式或前台服务会改变商店审核面（iOS 审核指南 2.5.4 允许 VoIP 用后台服务 `[文档]`；安卓 14 起前台服务必须声明类型，摄像头、麦克风类型不能在后台启动 `[文档：https://developer.android.com/develop/background-work/services/fgs/service-types ]`）。建议作为后续独立事项。
- 锁屏时来电：手机只收到一条普通推送，要解锁进入应用才能接。不做锁屏直接接听，所以不存在「锁屏状态下被接通并打开摄像头」的问题。
- **CallKit**：iOS 13 起，用 PushKit 收网络电话推送就必须用 CallKit 呈现来电，否则不能使用 PushKit `[文档：Apple「Responding to VoIP Notifications from PushKit」：「PushKit requires you to use CallKit when handling VoIP calls」「If you are unable to support CallKit in your app, you cannot use PushKit」]`。另外 2018 年有报道称中国区商店要求应用停用 CallKit `[推测：来源是 Apple 开发者论坛 thread 103083 和当时的媒体报道，现在是否仍执行没有核实]`。不做 CallKit 的结论不依赖这一条：做它就要引入 PushKit、`voip` 后台模式和一整套系统来电界面，超出本次范围。所以维持现状：普通推送，点开应用后经长连接响铃。
- **安卓全屏来电**：安卓 14 起，只有以通话或闹钟为核心功能的应用默认拥有 `USE_FULL_SCREEN_INTENT`，其余要用户到设置里手动打开 `[文档：https://developer.android.com/about/versions/14/behavior-changes-14 「Secure full-screen Intent notifications」]`。本次不做。

### 6.4 强制中继

`TURN_FORCE_RELAY` 是打包参数（2.1）。打开后视频全部经 TURN，成本按第 7 节全额计算，延迟增加；关闭时双方直连会互相暴露公网地址，语音现在就是这样。本次不改，也不新增用户设置。另外默认的 STUN 是公共服务 `[代码引用：call_controller.go 68 行默认值]`，线上配置是否已换成自己的，需要到线上配置里确认。

---

## 7. 服务器成本与容量

### 7.1 流量

只有走 TURN 中继的通话才消耗服务器流量；直连的通话服务器只有信令。

记 `Va`、`Vb` 为两端视频码率，`A` 为单向音频码率（都是 kbps），`h` 为封包开销比例：

```
每分钟出站流量（MB）＝（Va + Vb + 2 × A）×（1 + h）× 60 ÷ 8 ÷ 1000
入站流量与出站相同（中继把收到的原样发出去）
```

取 `A = 32`、`h = 0.06` `[推测：经验值]`：

| 场景 | 每分钟出站 | 每小时出站 | 占用带宽（单向） |
|---|---|---|---|
| 语音 | 0.5 MB | 30 MB | 约 0.07 Mbps |
| 一方开视频（800 kbps） | 6.9 MB | 0.41 GB | 约 0.9 Mbps |
| 双方开视频 | 13.2 MB | 0.79 GB | 约 1.8 Mbps |

双方视频约是语音的 26 倍。100 Mbps 带宽大约能同时中继 55 通双向视频。

上表按「一通电话占一个中继分配」算（一方用中继地址，另一方直接发到这个地址）。双方都只用中继地址时（两端都是强制中继的包），每个包要经过两个分配，服务器的处理量翻倍；计费的出站流量是否翻倍，取决于两个分配是否在同一台机器上 `[推测]`。

实际中继比例可以从现有诊断数据算：客户端已上报选中的候选对类型 `[代码引用：call_service.dart _logSelectedCandidatePair；查询模板 backend/docs/call_diag_queries.sql]`。放量前先看这个数。

### 7.2 码率建议

- 视频发送上限 800 kbps（640×480，24 帧）。原生库会按网络情况自动往下调。
- 不提供高清档。之后要加，按上面公式重算。

### 7.3 TURN 部署与凭证（只看仓库）

- 仓库里的依据只有部署脚本和凭证接口：coturn，端口 3478 和 5349，中继端口 49152 到 65535，`use-auth-secret` `[代码引用：shell/创建turn.sh]`。**部署在哪台机器，从仓库看不出来**；`app.example.conf` 和本地 `app.conf` 都没有 `[turn]` 段，线上配置与仓库不一致。
- 脚本生成的配置没有任何限速或配额，也没有禁止中继到内网地址。
- 凭证机制不需要为视频改：每个用户按需领取短期凭证。但有一个必须实测的点：coturn 的随机数默认 600 秒过期，过期后返回 438，客户端要重新认证 `[文档：coturn examples/etc/turnserver.conf，stale-nonce 的注释：「It defaults to 600 secs (10 min)… After that delay, the client will get 438 error and will have to re-authenticate itself」]`；部署脚本里写了 `stale-nonce` `[代码引用：shell/创建turn.sh]`；而凭证的有效期也是 600 秒。通话超过 10 分钟后用已过期的凭证重新认证能否通过，文档没有说 `[待实测，必做：中继通话持续 15 分钟以上，见 9.3 第 13 项]`。不通过时把 `turn::ttl_seconds` 调到 14400（与服务器保留通话记录的 4 小时一致），只改配置。这个问题语音通话现在就有，不是视频带来的。

建议的 coturn 配置（**动服务器前要用户确认**）：

```
max-bps=200000
user-quota=6
total-quota=300
denied-peer-ip=10.0.0.0-10.255.255.255
denied-peer-ip=172.16.0.0-172.31.255.255
denied-peer-ip=192.168.0.0-192.168.255.255
denied-peer-ip=169.254.0.0-169.254.255.255
```

`max-bps` 是每个会话每个方向的字节每秒上限，200000 约 1.6 Mbps，给 800 kbps 视频留一倍余量；`user-quota`、`total-quota` 是每用户和全局的分配数上限 `[文档：coturn examples/etc/turnserver.conf 对 max-bps、user-quota、total-quota 的注释]`。`denied-peer-ip` 的写法 `[推测，上线前对照同一份文件核对]`。

### 7.4 后端改动

| 改动 | 必要性 |
|---|---|
| 来电推送正文「某某 的语音通话」改成「某某 邀请你通话」 | 需要。服务器不知道也不应该知道通话类型 |
| 隐私政策页补一句视频通话说明 | 需要（第 8 节） |
| 信令、路由、数据库 | 不改 |
| 诊断上报 | 不加通话类型字段 |

---

## 8. 权限文案与审核

### 8.1 文案

| 文件 | 键 | 现在 | 改成 |
|---|---|---|---|
| `ios/Runner/Info.plist` | `NSCameraUsageDescription` | Bat Talk 需要使用相机来拍摄照片发送给好友，以及换手机时扫描迁移二维码 | Bat Talk 需要使用相机来进行视频通话、拍摄照片发送给好友，以及扫描二维码 |
| `ios/Runner/Info.plist` | `NSMicrophoneUsageDescription` | Bat Talk 需要使用麦克风来录制语音消息和进行语音通话 | Bat Talk 需要使用麦克风来录制语音消息，以及进行语音和视频通话 |
| `macos/Runner/Info.plist` | `NSCameraUsageDescription` | Bat Talk uses the camera to scan QR codes when you authorize a device, verify a contact or import a migration code. | Bat Talk uses the camera for video calls and to scan QR codes when you authorize a device or verify a contact. |
| `macos/Runner/Info.plist` | `NSMicrophoneUsageDescription` | Bat Talk uses the microphone to record voice messages. | Bat Talk uses the microphone to record voice messages and for voice and video calls. |

两个文件各自保持原来的语言。安卓不需要新增权限声明。

### 8.2 审核影响

- 用途说明要完整、清楚地描述数据用途 `[文档：App Store 审核指南 5.1.1「Ensure your purpose strings clearly and completely describe your use of the data」]`。改完上表即满足。
- 改 Info.plist 是原生改动，**不能用 Shorebird 补丁发**，必须走商店包 `[代码引用：docs/shorebird-hot-update.md，补丁脚本会检查 ios、android、pubspec 的改动]`。
- 送审备注：说明新增一对一视频通话，给两个测试账号，写明「在聊天页右上角菜单点视频通话」。
- 隐私政策页（`backend/views/privacy.tpl`）补充：视频通话画面端到端加密，不经服务器保存。
- 不加后台模式、不加 CallKit、不加新的权限项，审核面只多了「摄像头用于视频通话」这一句。
- macOS 走开发者签名加公证，不经过商店审核；系统权限框显示的就是上表的英文文案。
- **已存在的风险**：0.12.11 的 iOS 代码里有一处通过字符串调用私有方法 `buttonPressed:` `[代码引用：flutter_webrtc-0.12.11 ios/Classes/FlutterRTCDesktopCapturer.m 71 行]`。上游在 1.6.0 的更新说明里写明商店审核曾因此拒绝过包，并已改掉 `[文档：CHANGELOG 1.6.0 #2121]`。1.9.0 带着它传过 TestFlight。若送审被拒，这是升级插件的触发条件之一。

### 8.3 是否升级 flutter_webrtc

现状：钉在 0.12.11（2025 年 2 月），最新是 1.8.0（2026 年 12 月）。1.8.0 起上游只通过 Swift Package Manager 更新 iOS、macOS 的原生库，CocoaPods 停在 150.7871.09 `[文档：CHANGELOG 1.8.0 开头的说明]`。

本批不升级的理由：

- 所需接口 0.12.11 都有（第 5、6 节的各条代码引用）。
- 升级跨多个原生大版本，iOS 的音频模块在 1.0.0 换了实现 `[文档：CHANGELOG 1.0.0「Update to m137 with audio engine」]`，会动到已经调好的语音通话和铃声切换。
- 升级本身也只能随商店包发，可以单独排一个版本。

出现以下任一条就升级（目标版本取当时仍支持 CocoaPods 的最新版）：

1. Mac 内置扬声器加麦克风有明显回声（5.3）。
2. 安卓视频黑屏，或回前台后不出画面（6.2）。
3. 销毁视频渲染器时崩溃（上游 1.6.2+hotfix.4 修过一例 `[文档]`）。
4. 商店因私有方法拒审（8.2）。
5. Mac 包缺一种架构（5.4）。
6. 「不挂轨的发送端之后换轨」在任一端不生效，且退回方案也不可接受。

**T0a 之后的状态**：第 5 条不触发。第 2 条在安卓模拟器上不触发，真机待测。第 6 条在安卓模拟器（摄像头）、iOS 模拟器和 Mac（合成画面）上不触发，真机待测。第 3 条：三端各销毁一次用过的渲染器，再新建并销毁 5 个空的，没有崩溃，次数少，只能算没碰到。第 1、4 条没有测。Mac 在麦克风权限未决定时切换声音设备会卡住界面（9.1.1 第 5 条），授权后复测再定，目前不构成升级依据。

不论是否触发，建议在视频对全部用户开放后的下一个版本安排升级，原因见 4.3。

---

## 9. 测试与实测

### 9.1 T0 冒烟验证（开工前，决定方案是否成立）

**T0a：探针页。**

写一个只在调试包里有的探针页：同一进程里建两条连接互相对接，不经过服务器。在 Mac、iPhone 真机、安卓真机各跑一次，页面上直接打印结果。要回答：

1. 视频收发器不带轨协商成功，之后 `replaceTrack(轨)` 对端能出画面，`replaceTrack(null)` 后停止，反复三次。
2. `bt-ctl` 数据通道能打开，双向收发。
3. offer、answer 三段的指纹相同；`a=group:BUNDLE` 覆盖全部段；SDP 的字节数。
4. 停止摄像头轨后指示灯熄灭（Mac、iPhone）。
5. Mac：三类设备能枚举、能切换；系统权限框弹出时显示的文案。
6. 采集参数实际生效的分辨率和帧率；`maxBitrate` 生效（看统计里的发送码率）。
7. 安卓：画面能显示，切后台再回来还能显示。

探针页是同进程对接，不经过服务器，测不到真实的被叫路径。所以另做一项 **T0b：1.10.0 被叫兼容**。

- 载体：在一个不合入的临时分支上给 `makeCall` 加一个调试开关（`--dart-define=CALL_PROBE_VIDEO_OFFER=true`，默认关）。打开时这一通用密文拨出，并按 3.2 加上不带轨的视频收发器和 `bt-ctl` 数据通道，offer 载荷带 `media: "video"`。其余不动。
- 做法：带开关的包装在手机甲，**未改动的当前分支包**（即将发布的 1.10.0）装在手机乙，甲拨乙，走真实服务器。
- 通过标准：乙正常响铃；接听后双向有声音；甲收到的 answer 里没有 `video`；乙没有任何报错提示；挂断正常。
- 要盯的失败形态：
  - 密文超过 65535 字节：甲在加密时就报错（「信令内容太长」），或乙解析外层时当成无效来电**静默丢弃**，甲只看到 30 秒无人接听 `[代码引用：call_signal_codec.dart _encryptSignal、_SignalEnvelope.parse；call_service.dart _openEncryptedOffer 的兜底 catch]`。看乙的日志里有没有「来电无效，丢弃」。
  - 乙的 answer 里各段指纹不止一条，被 `parseDtlsFingerprint` 拒绝，表现为乙点接听后提示安全检查未通过。
  - 乙应答了视频段并开始接收：没有危害（甲不发），但记下来。

结论回写本文所有 `[待实测]` 处。第 1 项不通过：改为「拨打时定类型」，主叫拨视频时直接带轨协商，被叫接听时选择是否带轨，接通后不能再开关摄像头以外的升级；3.3 的字段不变。

#### 9.1.1 T0a 结果（2026-12-23）

环境：flutter_webrtc 0.12.11；安卓模拟器 API 36 arm64，前后摄像头都是模拟画面；iOS 模拟器 26.4；Mac（macOS 27.2，arm64，调试包，测试专用 Bundle ID，摄像头和麦克风权限都是「未决定」（状态值 0），运行中触发过麦克风权限请求，没有人点）。iOS 模拟器和 Mac 用原生代码生成 640×480 的合成画面，直接喂给 `RTCVideoSource`，这段原生代码不提交。**没有用真机，也没有用 Mac 的真实摄像头。**

判据：挂轨后对端 `framesDecoded` 至少再涨 20 帧；换成空轨 1.5 秒后，再隔 2 秒帧数不变。每轮都重新采集、停止采集。

| 9.1 的项 | 安卓模拟器 | iOS 模拟器 | Mac |
|---|---|---|---|
| 1 不带轨协商，换轨、换空轨三轮，两个方向 | 通过（6 轮全过） | 通过（合成画面） | 通过（合成画面） |
| 1 对照：被叫不设 SendRecv | 主叫到被叫通，被叫到主叫 0 帧 | 同左 | 同左 |
| 2 `bt-ctl` 双向各 3 条 | 通过 | 通过 | 通过 |
| 3 指纹、BUNDLE | 通过 | 通过 | 通过 |
| 4 指示灯 | 不适用 | 没有摄像头 | 未测，等授权 |
| 5 设备 | 摄像头 2、麦克风 1、扬声器 1 | 麦克风 1、扬声器 1 | 摄像头 2、麦克风 5、扬声器 5；切换见下面第 5 条；权限框文案未测 |
| 6 不限码率 | 129 kbps（画面简单） | 1675 kbps | 477 kbps |
| 6 上限 50000 | 45 kbps，降到 480×360 | 303 kbps，帧率降到 1（编码器压不到这么低 `[推测]`） | 24 kbps |
| 6 上限 800000 | 174 kbps（画面简单，没碰到上限） | 789 kbps | 802 kbps |
| 7 显示与切后台 | 通过，切后台几秒后画面停止更新，回来自动恢复 | 解码正常，没有测切后台 | 解码正常，没有测隐藏窗口 |

实现时必须照做的几点：

1. **`onTrack` 的 `streams` 是空的**（视频收发器没有关联流，三端一致），而 `RTCVideoRenderer` 只收流。要 `createLocalMediaStream` 建一个流，把 `event.track` 加进去，再交给渲染器。
2. **安卓上不要长期保存 `addTransceiver` 返回的收发器对象。** 之后再取收发器列表时它会被释放，再调用报「RtpTransceiver has been disposed」。要用时重新 `getTransceivers()` 取。它的 `sender` 可以一直用，插件每次按编号重新查找。
3. 安卓的 `replaceTrack` 只接受本地采集的轨，传远端的轨会报错 `[代码引用：MethodCallHandlerImpl.java rtpSenderSetTrack]`。本方案不受影响。
4. **Mac 必须先拿到麦克风权限，再协商（设置 offer、answer）。** 声音段是 `sendrecv` 而麦克风权限未决定时，即使没挂麦克风轨，WebRTC 也会去打开录音设备；这次表现为连接的后续调用卡住 90 秒以上 `[已测；进程采样显示卡在 AudioDeviceMac::StartRecording。是否由权限未决定引起是推测，授权后要复测]`。现有 `_prepareMedia` 在协商之前就取麦克风，顺序是对的，改动时不要打乱 `[代码引用：call_service.dart 527 行起]`。
5. **Mac 切换声音设备要在授权后复测。** `selectAudioOutput`、`selectAudioInput` 在主线程上同步等音频设备 `[进程采样]`，设备不返回界面就不响应。权限未决定时的观察：切到内置扬声器约 70 毫秒；切到「Microsoft Teams Audio」用了 120 秒，下一个虚拟设备到停止探针时还没返回；选麦克风也卡了 90 秒以上。卡住的设备都带输入通道，系统日志里同时有麦克风权限请求，所以多半和第 4 条是同一个原因 `[推测]`。授权后仍然卡，再考虑改 5.3 的做法。
6. 声音收发器设为 `Inactive` 时，插件的 `createOffer` 会自动多加一个只收的声音段。正式流程声音总是 `sendrecv`，不会遇到；iOS 模拟器和 Mac 的探针为了避开第 4 条才这样设，所以是四段。

还要人工做的（授权后重跑，会用真实摄像头和麦克风）：

```bash
cd frontend && flutter run -d macos -t lib/dev/webrtc_probe_main.dart --dart-define=PROBE_MEDIA=true
```

跑之前先把 `macos/Runner/Configs/AppInfo.xcconfig` 的 Bundle ID 临时改成测试专用的（不提交），否则权限会记到正式应用头上。

iPhone 真机把 `-d macos` 换成设备编号，同样要带 `PROBE_MEDIA=true`；安卓真机不用带。编 iOS 模拟器包时要像 Mac Release 一样套 `with_lipo_compat`，否则 Flutter 报缺架构。

### 9.2 自动化测试与反例

每项检查都要有反例：去掉这项检查，测试必须失败。

**协议（纯函数）**

- 语音 offer 的密文与现有固定向量逐字节一致（没有混入 `media`）。
- 带 `media: "video"` 的 offer 能解出类型；缺省解为语音；取值不是字符串时按格式错误拒绝。
- answer 的 `video` 缺省为假；不是布尔值时拒绝。
- `requireSingleBundle`：没有 BUNDLE 行、BUNDLE 漏掉一个 `mid`、有两行 BUNDLE，各一条反例；端口为 0 的段不在 BUNDLE 里应通过。
- 三段指纹不一致的 SDP 被 `parseDtlsFingerprint` 拒绝（已有逻辑，补一条视频样本）。
- 真实的三端视频 SDP 样本加密后不超过上限。

**控制通道（纯函数）**

- 序号不递增的 `cam` 被忽略；超长、非 JSON、`on` 不是布尔、未知 `t` 都被忽略且不抛异常。
- 一秒内第 11 条被丢弃。
- 收到任何消息都不会改变 `localCamera`。

**CallService（假连接）**

- 拨视频时即使 `sendEncryptedCall` 为假也发密文。反例：改成跟随开关，测试失败。
- 明文通话：不建视频收发器、不建数据通道，`available` 为不可用，`setCameraEnabled(true)` 无效。
- answer 没有 `video`：摄像头轨没有被挂上（断言 `replaceTrack` 从未以非空参数调用），本地采集已停止，出现对应提示。
- answer 有 `video` 但控制通道没打开：媒体连通 5 秒后 `available` 变为暂不可用；之后通道打开，变为可用。媒体还没连通时不计时。
- 拨过一通视频（密文）之后，收到明文语音来电仍然响铃并能接通。反例：把强制密文写成修改 `_sendEncryptedCall`，测试失败。
- 主叫拨视频：只收到服务器自己发的振铃时不显示版本提示；收到带发送方、不带标记的振铃时显示；随后收到带标记的振铃时提示消失。
- 被叫「语音接听」后 `localCamera` 为关，没有调用过摄像头采集；「视频接听」的放行条件逐条有反例。
- 进后台时摄像头关闭并发出 `on:false`，回前台不自动打开。
- 摄像头权限被拒：拨视频降为语音照常拨出，`media` 不写。
- 通话结束：摄像头轨停止、渲染器释放、数据通道关闭、视频状态清空；紧接着的下一通不带上一通的状态。
- （第 11 节第 6 项同意后）接通后 failed 持续 30 秒结束通话；恢复则不结束。
- macOS 上不调用 `setSpeakerphoneOn` 和音频会话配置。
- 没有公钥记录的陌生人发来的密文来电不响铃（4.3）。

**界面**

- 语音通话的通话页在明文通话里没有摄像头按钮，密文通话里有。
- 对方摄像头关时显示头像，不显示最后一帧。
- Mac 浮层：收起、展开、点别的会话自动收起、通话结束后消失；浮层存在时聊天输入可用。
- 来电框显示正确的类型；来电结束时通知被撤回（断言调用了撤回方法）。
- 旧格式通话记录（没有 `media`）显示为语音；带 `media: "video"` 显示为视频。

**后端**

- 推送正文不再含「语音」。

### 9.3 真机与 Mac 实测清单

模拟器做不了的事：

| 环境 | 做不了 |
|---|---|
| iOS 模拟器 | 没有摄像头，视频采集全部测不了；来电推送要 TestFlight 包（Xcode 直接装的包推送令牌无效）；后台中断采集、听筒与外放切换、蓝牙耳机 |
| 安卓模拟器 | 有虚拟摄像头，能测流程；性能、发热、真实前后摄像头切换、各厂商后台限制测不了 |
| 任何模拟器 | 真实网络下的 TURN 中继、弱网、换网 |
| Mac | 都是真机；另需一台 Intel 机器或用 Rosetta 验证另一种架构 |

清单（设备：iPhone 真机 TestFlight 包、安卓真机、Mac，至少两个账号；其中一台手机另装 1.9.0）：

1. Mac 拨手机、手机拨 Mac：语音，双向能听清，校验 emoji 一致（开关关闭时语音是明文，不显示 emoji，属预期）。
2. 三端两两视频：拨打、接听、主叫画面出现、被叫开摄像头后主叫看到、双方关开各三次、翻转摄像头、挂断。视频通话两端显示相同的校验 emoji。
3. 语音密文通话中开视频（需要临时把开关打开的测试包）。
4. Mac 与手机同账号同时响：Mac 接听后手机停；手机接听后 Mac 停并撤回通知；Mac 拒接后手机停；都不接时 30 秒后都停。
5. Mac 窗口隐藏、最小化、在别的应用后面、隐藏 30 分钟后，各来电一次：有铃声、通知、Dock 跳动；点通知回到窗口。
6. Mac 退出后来电：Mac 不响，手机响。
7. Mac 通话中：换麦克风、换扬声器、换摄像头、拔耳机、关窗口（摄像头熄灭、通话继续、有通知）、Cmd+Q（对方立即结束）、合盖 10 秒再打开、Wi-Fi 换热点。
8. Mac 内置扬声器加内置麦克风通话 3 分钟，对方听不到自己的回声。
9. Mac 第一次通话的权限框文案；拒绝后的提示和跳转。
10. 手机视频中：切后台（对方看到头像）、回前台（摄像头仍关）、锁屏、来普通电话、横屏、插拔耳机。
11. 新版拨视频给 1.9.0：1.9.0 不崩溃；主叫看到版本提示并在 30 秒内结束。新版拨语音给 1.9.0、1.9.0 拨新版：与现在一样。
12. 1.9.0 上查看带视频标记的通话记录：显示为语音通话。
13. **必做**（7.3）：用 `TURN_FORCE_RELAY=true` 的测试包打 15 分钟以上的视频，跨过第 10 分钟不中断；看一次统计里的码率不超过 800 kbps 太多。
14. 弱网（手机开低速热点）：画面降质但语音可懂。
15. `lipo` 检查 Mac 包两种架构（5.4）。
16. 通话中发文字、图片（Mac 浮层收起；手机返回聊天页不在本次范围）。

---

## 10. 任务拆分与上线

### 10.1 任务表

每项由一个子代理完成，约 20 轮以内；每份派单不超过 4 条修改。表里的文件（含测试文件）由该项独占，同一文件不同时分给两项；标「顺序」的几项共用同一个文件，必须一项做完、测试通过后再派下一项。写代码用 opus；标「复杂」的由 fable 审查，其余 opus 审查。每项做完跑 `flutter analyze` 和自己的测试。

文件路径省略 `frontend/` 前缀，后端除外。

**验证**

| 编号 | 内容 | 独占文件 | 依赖 |
|---|---|---|---|
| T0a | 探针页（9.1 前七项），用 `flutter run -t lib/dev/webrtc_probe_main.dart` 启动，不进正式入口 | `lib/dev/webrtc_probe_main.dart`（新） | 无 |
| T0b | 1.10.0 被叫兼容的调试开关（9.1），**在临时分支上做，不合入** | 临时分支上的 `lib/services/call_service.dart` | 无 |
| T0c | 人工：三端跑 T0a、两台手机跑 T0b，结论回写本文 | 本文 | T0a、T0b |

**协议与核心**

| 编号 | 内容 | 独占文件 | 依赖 | 审查 |
|---|---|---|---|---|
| A1 | 载荷字段 `media`、`video`；`requireSingleBundle`；长度注释与真实样本测试 | `lib/services/e2ee/call_signal_codec.dart`、`test/e2ee/` 下它的测试和向量 | T0c | 复杂 |
| A2 | 控制消息编解码、限速、`CallVideoState` 和变化规则（纯 Dart） | `lib/services/call_control.dart`（新）、`test/call_control_test.dart`（新） | 无 | 普通 |
| A3a | `CallMediaController` 之一：连接配置、视频收发器、数据通道的建立和接收、换轨、码率上限。依赖可注入 | `lib/services/call_media.dart`（新）、`test/call_media_test.dart`（新） | A2、T0c | 普通 |
| A3b | `CallMediaController` 之二：摄像头启停与翻转、渲染器、Mac 设备枚举与选择、设备变化事件（顺序） | 同 A3a | A3a | 普通 |
| A4 | `CallSignaling` 透传 `media`、`video` | `lib/services/call_signaling.dart`、`test/call_encryption_test.dart` | A1 | 复杂 |
| A5a | `CallService` 拨打路径：`makeCall(video:)`；这一通强制密文（3.1 第 3 条）；密文通话建连接时调 A3a；offer 带 `media`；摄像头被拒时降为语音 | `lib/services/call_service.dart`、`test/call_service_video_test.dart`（新） | A3b、A4 | 复杂 |
| A5b | 接听与应答路径：被叫按 3.2 设收发器方向、接数据通道；主叫收到 answer 后按 `video` 挂轨或降级；媒体连通后的 5 秒规则；结束时清理（顺序） | 同 A5a | A5a | 复杂 |
| A5c | 振铃标记与版本提示（3.3）；新增的 `CallNotice`；核对并测试「没有公钥记录的陌生人来电不响铃」（顺序） | 同 A5a | A5b | 复杂 |
| A5d | 通话中控制：`setCameraEnabled`、`switchCamera`、设备选择的转发；进后台关摄像头（顺序） | 同 A5a | A5c | 复杂 |
| A5e | macOS 跳过音频会话与外放设置；第 11 节第 6 项同意后再做「断线 30 秒结束」（顺序） | 同 A5a | A5d | 复杂 |

**界面**

| 编号 | 内容 | 独占文件 | 依赖 | 审查 |
|---|---|---|---|---|
| B0 | 三语文案：视频通话、视频来电、各提示、摄像头说明、设备菜单、通话条；删掉 `desktop_call_unsupported` | `lib/ui/i18n/app_text.dart` | 无 | 普通 |
| B1 | 把铃声、计时、结束提示、发通话记录从页面拆到 `CallSessionController`，页面改用它。行为不变 | `lib/ui/screens/call/call_screen.dart`、`lib/ui/screens/call/call_session_controller.dart`（新）、`test/call_session_controller_test.dart`（新）、`test/call_screen_frames_test.dart` | 无 | 普通 |
| B2a | 视频视图组件：对方大画面、本地小窗、对方关摄像头时的头像、按钮排。只收状态和回调，不碰服务 | `lib/ui/screens/call/call_video_view.dart`（新）、`test/call_video_view_test.dart`（新） | A2、B0 | 普通 |
| B2b | 通话页接入视频视图；首次开摄像头的说明弹窗；通话记录带 `media`（顺序，接 B1） | 同 B1 | A5d、B1、B2a | 普通 |
| B2c | 屏幕常亮（6.2） | `pubspec.yaml`、`pubspec.lock`、`lib/services/keep_awake.dart`（新） | 无 | 普通 |
| B3 | 来电框显示类型；统一入口 `startCall(context, userId, video:)`；「接听后怎么呈现」的分发（手机推页面，Mac 交给浮层） | `lib/ui/screens/call/incoming_call_overlay.dart`、`lib/ui/screens/call/start_call.dart`（新）、`test/start_call_test.dart`（新） | A5a、B0 | 普通 |
| B4 | 聊天页：顶栏菜单和附件面板加「视频通话」，都改走 `startCall`；通话气泡显示类型、按类型回拨；去掉桌面不支持的提示 | `lib/ui/screens/chat/chat_screen.dart`、`test/chat_call_entry_test.dart`（新） | B3 | 普通 |

**Mac**

| 编号 | 内容 | 独占文件 | 依赖 | 审查 |
|---|---|---|---|---|
| C1 | 桌面放开通话：`DesktopCaps.calls` 改为真；桌面启动和登录后初始化通话服务。现有断言「桌面带 call=0、不初始化通话」的测试一并改，先用 `rg -n "call=0|DesktopCaps.calls" test` 找出来 | `lib/platform/desktop_caps.dart`、`lib/main.dart`、`lib/services/auth_service.dart`、上一步找到的测试文件 | A5e | 普通 |
| C2 | Mac 原生：撤回指定通知、Dock 跳动、`setCallActive`（活动声明加退出拦截）、`confirmQuit`（5.5）；Dart 侧对应方法；Info.plist 两条文案 | `macos/Runner/NativeBridge.swift`、`macos/Runner/AppDelegate.swift`、`macos/Runner/Info.plist`、`lib/services/desktop_bridge.dart`、`test/desktop_bridge_test.dart` | 无 | 普通 |
| C3a | 设备菜单 | `lib/ui/screens/call/call_device_menu.dart`（新）、`test/call_device_menu_test.dart`（新） | A5d、B0 | 普通 |
| C3b | 来电的系统通知与撤回、Dock 跳动；通话中关窗口时关摄像头并发通知；收到退出请求时挂断并确认 | `lib/services/desktop_call_notifier.dart`（新）、`test/desktop_call_notifier_test.dart`（新） | A5d、C2 | 普通 |
| C3c | 浮层与通话条，挂到桌面外壳 | `lib/ui/desktop/desktop_call_overlay.dart`（新）、`lib/ui/desktop/desktop_shell.dart`、`test/desktop_call_overlay_test.dart`（新）、`test/desktop_shell_test.dart` | B2b、B3、C1、C3a | 普通 |

**配置、后端、文档**

| 编号 | 内容 | 独占文件 | 依赖 | 审查 |
|---|---|---|---|---|
| D1 | iOS 两条文案 | `ios/Runner/Info.plist` | 无 | 免 |
| D2 | 后端：推送正文、隐私政策页、对应测试 | `backend/services/push/manager.go` 及其测试、`backend/views/privacy.tpl` | 无 | 普通 |
| D3 | 文档：在规格 1.5 末尾加「视频」小节指向本文；桌面方案 2.4 标注已被取代 | `docs/e2ee-hardening-implementation.md`、`docs/desktop-and-distribution-plan.md` | 全部完成后 | 免 |

注意：

- `websocket_service.dart` 的桌面守卫（269、396、451 行）读的是 `DesktopCaps.calls`，C1 把它改成真以后自动放开，**没有任务需要改这个文件**。振铃标记经现有的 `sendCallSignal(metadata:)` 参数传入。
- `call_service.dart` 只由 A5a 到 A5e 先后独占。A3 把新的媒体逻辑都放在新文件里，就是为了让这五项只做接线。子代理停下后，主会话先自己跑一遍编译和测试再派下一项。
- `main.dart` 已经把 `onMenuCommand` 转给 `DesktopBridge.menuCommands`，C2、C3b 用新的命令名即可，不用改 `main.dart` 的处理器：它不按名字过滤，收到什么转什么 `[代码引用：main.dart 85 到 88 行]`。
- CallsTab（另一任务）的回拨入口调用 `start_call.dart` 的 `startCall`，记录类型读 3.5 的 `media`。B3 完成后把函数签名同步给那边；那边若已定了别的字段名，先改本文 3.5 再做 B2b。

并行关系：

```
第一波（并行）：T0a、T0b、A2、B0、B1、B2c、C2、D1、D2
人工：T0c
第二波（并行）：A1、A3a → A3b、B2a
第三波（顺序）：A4 → A5a → A5b → A5c → A5d → A5e
        A5a 完成后可并行：B3 → B4
        A5d 完成后可并行：B2b、C3a、C3b
第四波：C1 → C3c
收尾：D3、9.3 实测
```

### 10.2 对 1.10.0 的影响

建议：**视频和 Mac 通话不随 1.10.0 首版**。

- 1.10.0 已经同时带着加密加固、多设备、桌面版和底部导航改版，通话路径本身也刚改过（密文信令、多设备来电）。再加视频，出问题时分不清是哪一层。
- 第 9.1 节的验证要先做完才知道方案成不成立。
- Info.plist 文案要改，必须是商店包，可以和下一个商店包一起发。

1.10.0 要做的只有一件事：发版前跑 T0b（1.10.0 做被叫，收到带视频段和数据通道的密文 offer 能接成语音）。**如果不通过，要在 1.10.0 里修**，否则它上线后会成为视频功能的旧版包袱。T0a、T0b、T0c 因此应在 1.10.0 发版前完成；它们不往 1.10.0 里合入任何代码。

1.10.0 里的 Mac 继续带 `call=0`，不响铃。

如果坚持随首版：第 10.1 节全部任务加 9.3 全部实测都要在发版前完成，其余不变。

### 10.3 上线顺序

1. T0a、T0b、T0c 完成，结论回写本文；1.10.0 兼容项通过。
2. 1.10.0 按原计划发版。
3. 后端 D2 上线（与客户端无先后依赖，旧客户端只是看到新文案）。
4. TURN 限速配置（7.3），用户确认后由运维流程执行；先看中继比例。
5. 客户端 1.11.0：先 TestFlight 和安卓内测包、Mac 内测包，走完 9.3。
6. 商店送审（备注见 8.2），安卓下载站和 Mac 自动更新同步放出。
7. 观察一周诊断数据里的失败率和中继流量。
8. 安排 flutter_webrtc 升级。

> **2026-12-23**：`kSendEncryptedCall` 与 `kSendV3` 从 1.10.0 起就打开，不等之后的版本；语音通话也走密文，可以中途开视频；明文来电一律拒绝并提示对方升级。1.9.0 不再支持，本文 4.1 和 9.3 里与 1.9.0 互通的内容作废。

部署、送审、改服务器配置都要先得到用户确认。

---

## 11. 需要用户决定的事

> **2026-12-23 采用的决定**：1、3、4、6 按推荐执行。第 2 项改为**随 1.10.0 首版一起发**（用户要求手机和 Mac 都支持语音和视频，且上线不急），所以不需要 T0b，1.9.0 仍按 4.1 的兼容表现处理；第 10.2、10.3 节里「放 1.11.0」的说法作废。第 5 项（改 TURN 服务器配置）仍需用户确认后再动。

| # | 问题 | 推荐 | 另一个选项及后果 |
|---|---|---|---|
| 1 | 视频通话是否一律用密文信令 | **是** | 跟随开关：对 1.9.0 拨视频能降级成语音，但在开关打开之前，被入侵的服务器可以中间人看到视频，与「服务器看不到通话内容」的要求冲突 |
| 2 | 是否随 1.10.0 首版 | **否，放 1.11.0** | 随首版：发版时间取决于 T0c 和全部真机实测 |
| 3 | 本批是否升级 flutter_webrtc | **否，T0c 出现 8.3 的触发条件才升** | 现在就升：能拿到两年的安全修复和 Mac 系统级回声消除，但要重测全部语音通话 |
| 4 | Mac 通话界面 | **主窗口内浮层** | 独立窗口：更像 Telegram，但要多引擎，0.12.11 上风险高 |
| 5 | 是否给 TURN 加限速和内网地址禁用 | **加**（放量前） | 不加：功能不受影响，但没有流量上限，也可能被用来探测服务器内网 |
| 6 | 接通后断线持续 30 秒是否自动结束通话（5.5） | **是** | 保持现状（一直等）：手机语音行为不变，但 Mac 合盖、换网后会留下一通没有声音、要手动挂断的通话 |

已按「能简单就简单」直接定下、不再询问的：不做 CallKit、全屏来电、画中画、后台通话、用户可调的强制中继、高清档、通知上的接听按钮。
