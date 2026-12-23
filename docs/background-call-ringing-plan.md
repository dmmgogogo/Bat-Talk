# 后台、锁屏、被杀时的来电响铃与接听：实施方案（2026-12-23）

范围：iOS 和安卓手机。应用在后台、锁屏、被系统杀掉时，来电持续响铃并能直接接听。不做：群通话、Mac 退出后的来电、厂商推送通道接入、常驻后台连接（列为二期，见 11 节第 3 项）、通话中切后台的保活（列为后补，见 8.4）。

本文定方案和任务拆分，代码按本文写，要偏离先改本文。它取代 [`calls-video-desktop-plan.md`](./calls-video-desktop-plan.md) 6.3 节「后台与锁屏现状不变」和文末「不做 CallKit、全屏来电」的决定；[`multi-device-implementation.md`](./multi-device-implementation.md) 第 7 节、[`e2ee-hardening-implementation.md`](./e2ee-hardening-implementation.md) 1.5 节的规则除本文 4.1 明确改动的两条外一条不改。

依据标注：`[文档]` 官方文档原文（附链接，2026-12-23 取到）；`[代码引用]` 本仓库或依赖源码，以函数名为准，不写行号；`[实查]` 本次亲手查到的状态（分支提交、包版本、页面里有没有某个词）；`[第三方]` 不是厂商原文的二手资料；`[推测]` 没有取到原文或没有实测；`[待实测]` 必须在 T0 或第 9 节得出结论后回写本文。

---

## 1. 结论

| # | 事项 | 结论 |
|---|---|---|
| 1 | iOS | **PushKit 加 CallKit**。VoIP 推送到达后原生代码立刻向系统上报来电，系统界面响铃；Dart 在后台连上长连接、收到补投的 offer、解密校验；用户在锁屏点接听后由现有 `CallService.answerCall` 建连接 |
| 2 | 安卓 | **只带数据的高优先级 FCM 消息**唤醒原生服务，原生发一条来电样式通知（系统铃声循环、全屏来电界面、接听和挂断按钮）。点接听才启动界面和 Dart，之后走和现在相同的路径。响铃期间不启动 Flutter，也不开前台服务 |
| 3 | 推送里放什么 | 只有 `call_id`、主叫用户号、剩余响铃秒数、版本号。没有名字、没有通话类型、没有任何密文。名字由原生层从本机的好友名镜像里取 |
| 4 | 安全边界的变化 | iOS 从「解得开才响铃」变成「**先响铃后解密**」。新的保证是：服务器（或拿到推送凭证的人）最多只能让手机响，**解密和全部校验通过、且用户点了接听之前，不开麦克风、不开摄像头、不建连接**。见 7.1 |
| 5 | 原生实现方式 | **自己写原生，不引入 flutter_callkit_incoming**。理由见第 6 节 |
| 6 | 响铃时长 | 服务器和客户端的 30 秒改为 **45 秒**。本机响铃在到期前 8 秒（安卓）或到期时（iOS）结束，留出冷启动和建连接的时间 |
| 7 | 谁能让对方后台响铃 | **只有好友**（服务器判断）。非好友仍是现在那条普通通知，不响铃。由用户确认，见 11 节 |
| 8 | 多设备 | 每台手机各收一条推送。一台接听后：安卓其余设备收到一条「结束」数据推送撤掉通知；iOS 其余设备此时已被唤醒并连着长连接，收 `call_handled_elsewhere` 后结束系统来电。iOS **不用第二条 VoIP 推送取消**（文档明确不让） |
| 9 | 中国区 CallKit | 没有取到 Apple 的官方条文，只有 2018 年的媒体报道和开发者论坛帖。应用目前走 TestFlight、不在中国区商店，**先不按地区禁用**；代码里留一个地区开关和一套「普通推送加 30 秒铃声」的备选路径，将来上中国区再打开。见 2.2、11 节 |
| 10 | 没有 Google 服务的安卓手机 | **本批解决不了**。客户端只接了 FCM，所谓「国产渠道」只存在于后端代码里。厂商通道要企业账号和应用上架，且应用被杀后不能执行代码。首版在设置里如实提示；是否做「后台保持连接」的常驻服务由用户决定，见 3.4、11 节 |
| 11 | 回滚 | 两个服务器配置开关（`call_voip_enabled`、`call_data_enabled`）。关掉后服务器无视新能力，退回现在的普通推送，不用发客户端版本 |
| 12 | 1.10.0 | 后端可以先上线，旧客户端收到的推送与现在完全相同（按设备上报的能力选推送，旧版没有上报）。客户端建议随 1.10.0 首版，**前提是 T0 两个探针通过**；T0a 不通过时 iOS 先上备选路径，CallKit 顺延。见第 10 节 |

主要取舍：

- **安卓响铃期间不启动 Flutter**。另一种做法是推送一到就在后台拉起引擎、连长连接、解密后再响，和 iOS 对称，也能做到「解得开才响」。不选它：没有界面时启动整个应用入口要改的地方多，进程在 `onMessageReceived` 返回后十几秒就可能被冻结，国产系统更激进。代价是安卓也变成先响铃后解密，以及本机点「挂断」只能让本机不响，不能通知主叫（见 5.2）。
- **安卓锁屏接听要先解锁**（指纹或密码），iOS 不用。安卓的通话界面就是应用主界面，盖在锁屏上显示的话，按返回就能看到聊天列表。iOS 锁屏接听用的是系统界面，应用界面不露出。
- **iOS 所有来电都走系统界面**，前台也一样。服务器不看在线就推送（连接在线不代表在前台），iOS 收到 VoIP 推送又必须上报，前台再弹一个应用内来电框就成了两套界面两套铃声。

---

## 2. iOS 依据

### 2.1 PushKit 与 CallKit 的硬性要求

- 用 iOS 13 及以上 SDK 构建的应用，收到 VoIP 推送必须上报 CallKit：「On iOS 13.0 and later, if you fail to report a call to CallKit, the system will terminate your app. Repeatedly failing to report calls may cause the system to stop delivering any more VoIP push notifications to your app.」`[文档：https://developer.apple.com/documentation/pushkit/pkpushregistrydelegate/pushregistry(_:didreceiveincomingpushwith:for:completion:) ]`
- 不能用 CallKit 就不能用 PushKit：「If you are unable to support CallKit in your app, you cannot use PushKit to handle push notifications. Instead, configure your app's push notification support with the User Notifications framework.」`[文档：https://developer.apple.com/documentation/pushkit/responding-to-voip-notifications-from-pushkit ]`
- 上报和连服务器可以并行：「While CallKit processes your request, establish a connection to your VoIP server in parallel; you can always notify CallKit later if you run into problems.」`[文档：同上]`
- 用户比连接先到：「If the recipient of a call answers before the app establishes a connection to your server, don't fulfill the CXAnswerCallAction object ... immediately. Instead, wait until you establish a connection and then fulfill the object.」等待期间系统界面显示正在接通。`[文档：同上]`
- **不能用推送取消来电**：「After sending the initial push notification, don't send additional push notifications to cancel the call or communicate new details to your app. Instead, communicate with the app directly over the network connection」。`[文档：同上]`
- 过期时间：「Set the value of the apns-expiration header field to 0, or to only a few seconds.」VoIP 载荷上限 5 KB。`[文档：同上；https://developer.apple.com/documentation/pushkit/supporting-pushkit-notifications-in-your-app ]`
- iOS 26.4 新增带 `metadata` 的回调，`mustReport` 为假时（应用在前台、已有通话、推送迟到很久）可以不上报。`[文档：https://developer.apple.com/documentation/pushkit/pkpushregistrydelegate/pushregistry(_:didreceiveincomingvoippushwith:metadata:withcompletionhandler:) ]` 已实现：为假时不上报，只发 `onIncoming` 让 Dart 确认长连接，来电验证过之后由 `show` 响铃；为真和更低的系统版本一律上报。文档只说优先用新回调，没写两个都实现时会不会都调用；两个走同一段代码，都调用也只响一次。
- Apple 另有一条给端到端加密应用的路径：普通推送、通知服务扩展里解密、再调 `reportNewIncomingVoIPPushPayload`，但要申请 `com.apple.developer.usernotifications.filtering` 权限，且文档写明「If your server knows that the outgoing content is a VoIP call, send a voIP push notification instead」。我们的服务器本来就知道这是来电（信令类型是明文），不走这条。`[文档：https://developer.apple.com/documentation/callkit/sending-end-to-end-encrypted-voip-calls ]`

### 2.2 中国区

- 2018 年 5 月多家媒体报道：工信部要求中国区商店的应用停用 CallKit，Apple 据此通知开发者。`[第三方：9to5mac 2018-05-19 等]`
- **Apple 文档里没有这一条**。CallKit、PushKit、LiveCommunicationKit 三个框架的文档首页和审核指南全文都搜不到 China 或 mainland。`[实查：developer.apple.com 对应页面的数据接口与 https://developer.apple.com/app-store/review/guidelines/ ]`
- 开发者论坛 thread 121088（2019 年起，问 iOS 13 之后中国用户怎么处理 VoIP 推送）至今没有 Apple 员工回答；回帖里的常见做法是按地区判断后禁用 CallKit。thread 772808（2025 年 1 月）同样没有官方回答。`[第三方：https://developer.apple.com/forums/thread/121088 、/thread/772808]`
- 2025 年 1 月有报道称微信在 iOS 上灰度测试系统来电界面，用的是 LiveCommunicationKit（iOS 17.4 起）。`[第三方：technode 2025-01-23、IT之家]` 这说明限制可能在松动，但不构成对一般开发者的依据。
- 结论 `[推测]`：限制的对象是「在中国区商店上架的应用」，由审核执行。TestFlight 内部测试不经审核，外部测试只过测试版审核，没有资料显示会查这一条。应用不在中国区商店上架期间，没有需要按地区禁用的依据。
- 做法：Swift 里放一个编译期常量 `callKitDisabledRegions`（默认空集合）。设备地区在集合里时：不创建 `PKPushRegistry`、不上传 VoIP token（已上传的清掉），服务器因此自动改发备选推送。将来要上中国区商店时把 `"CN"` 加进去。地区取 `Locale.current.region`，不看语言、不看定位。

### 2.3 禁用 CallKit 时的备选路径

普通提醒推送，改四处：

- 声音用应用包里的长铃声。上限 30 秒：「Sound files must be less than 30 seconds in length. If the sound file is longer than 30 seconds, the system plays the default sound instead.」`[文档：https://developer.apple.com/documentation/usernotifications/unnotificationsound ]`
- `interruption-level` 设为 `time-sensitive`，能穿过专注模式和通知摘要。`[文档：https://developer.apple.com/documentation/usernotifications/unnotificationinterruptionlevel/timesensitive ]` 需要给 App ID 开「Time Sensitive Notifications」能力并在权限文件里加对应键 `[推测：权限键名 com.apple.developer.usernotifications.time-sensitive，权限页没取到]`。
- `apns-expiration` 设为响铃到期时间，不再是现在的 24 小时 `[代码引用：APNsService.SendNotification]`。
- `apns-collapse-id` 设为 `call_id`。来电结束时再发一条同 id、无声音的「未接来电」或「已在其他设备接听」，替换掉前一条。`[文档：https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns ，apns-collapse-id 用于合并同一条通知]` 替换后铃声是否立刻停 `[待实测]`。

正文沿用现在的「某某 邀请你通话」；被叫关闭了通知预览时不带名字，写「有人邀请你通话」。

这条路径点开通知后要解锁进应用才能接，和现在一样，只是响得久、压得过专注模式。它只发给上报了 `call_push >= 1` 但没有 VoIP token 的 iOS 设备（地区开关禁用了 CallKit 的、被服务器开关关掉的）；旧版 iOS 没有上报能力，继续收现在那条推送，一个字节不变。

### 2.4 推送凭证

- 现在用的是 .p8 密钥加 token 鉴权 `[代码引用：NewAPNsService 用 token.AuthKeyFromFile]`。VoIP 推送只要求把 topic 改成包名加 `.voip`：「the apns-topic header field must use your app's bundle ID with .voip appended to the end. If you're using certificate-based authentication, you must also register the certificate for VoIP services.」只有证书鉴权才要另外的 VoIP 证书。`[文档：同 2.3 最后一条链接]`
- 依赖库已有这个类型 `[代码引用：sideshow/apns2 v0.23.0 notification.go 的 PushTypeVOIP]`。
- 所以**现有密钥可以直接发**，不用用户去后台申请新凭证 `[待实测：T0b 用现有密钥向 .voip topic 发一条]`。
- VoIP token 和普通推送 token 是两个不同的 token，环境（开发、正式）也分开。线上配置是正式环境，所以 iPhone 实测只能用 TestFlight 包（项目记忆已有这条）。

### 2.5 工程配置改动

| 文件 | 改动 |
|---|---|
| `ios/Runner/Info.plist` | `UIBackgroundModes` 加 `voip`、`audio`。`audio` 是锁屏接听后麦克风和扬声器继续工作所需 `[推测，T0b 验证去掉它是否还能通话]` |
| `ios/Runner/Runner.entitlements` | 加时间敏感通知的键。`aps-environment` 不动 |
| App ID（开发者后台） | 开「Time Sensitive Notifications」。Push Notifications 已有。PushKit 不需要单独的能力 |
| `ios/Runner.xcodeproj/project.pbxproj` | 登记新增的 Swift 文件和铃声文件。工程不是同步目录格式（`objectVersion = 54`），每个文件要加四处引用 |

审核：2.5.4「Multitasking apps may only use background services for their intended purposes: VoIP, audio playback...」`[文档：https://developer.apple.com/app-store/review/guidelines/ ]`，应用确实有网络通话，用途相符。

### 2.6 设备锁定时能不能读到密钥（关键项）

**能**，只要设备重启后解锁过一次。

- 手机端 Hive 不加密：`LocalStore.init` 在手机上直接返回，`openBox` 不带密钥 `[代码引用：local_store.dart]`。身份私钥在 `keysBox`，登录 token 在 `userBox`，都是应用文档目录下的普通文件 `[代码引用：key_service.dart、signal_protocol_service.dart、main.dart]`。
- 工程没有声明任何数据保护级别（权限文件只有 `aps-environment`，代码里搜不到 `NSFileProtection`）`[代码引用]`，所以是系统默认级别：「Complete until first user authentication. (Default) The file is inaccessible until the first time the user unlocks the device. After the first unlocking of the device, the file remains accessible until the device shuts down or reboots.」`[文档：https://developer.apple.com/documentation/uikit/encrypting-your-app-s-files ]`
- 唯一用钥匙串的是设备号，已经显式设成 `first_unlock_this_device` `[代码引用：device_identity.dart]`，锁屏时可读。
- **重启后还没解锁过**：文件读不到。此时若被 VoIP 推送拉起 `[推测：这种状态下推送是否送达没有核实]`，原生层照常上报（不上报会被系统终止），随即以失败结束，上次登录着的话再发一条本地通知「你有一通未接来电」（登录与否看一个没有保护级别的空标记文件）。Dart 入口在打开任何 box 之前先问原生 `isProtectedDataAvailable`，为假就等 `onProtectedDataAvailable` 事件，不去碰文件。这个方法回答的是「**重启后解锁过没有**」，不是 UIApplication 的同名属性：后者在每次锁屏时都为假（「The value of this property is false if data protection is enabled and the device is currently locked」`[文档：https://developer.apple.com/documentation/uikit/uiapplication/isprotecteddataavailable ]`），照搬的话锁屏来电永远等不到 Dart 启动。原生靠读写一个同为默认保护级别的探针文件来判断：真的读到或写成才算，其余情况看现在有没有锁屏 `[代码引用：CallKitBridge.swift 的 FirstUnlock]`。这一条是新风险：现在应用不会在后台被拉起，所以从没遇到过。
- **不要**为了「更安全」把保护级别改成 Complete：那样锁屏就读不到，接不了电话，后台收消息的补同步也会坏。

### 2.7 通话记录与隐私

- `CXProviderConfiguration.includesCallsInRecents` 默认为真，通话会写进系统电话应用的「最近通话」`[文档：https://developer.apple.com/documentation/callkit/cxproviderconfiguration/includescallsinrecents ]`。系统通话记录会不会随 iCloud 同步到用户其他设备 `[推测：会，没有取到 Apple 的说明]`。
- **设为 false**，不留系统记录，直接定，不问用户。应用内的通话记录不变。
- 上报给 CallKit 的 `CXHandle` 用通用类型，值填 `bt:<用户号>`，不填手机号或邮箱，避免系统去通讯录匹配。`[文档：https://developer.apple.com/documentation/callkit/making-and-receiving-voip-calls 说明系统会按 handle 找联系人]`
- `supportsVideo` 设为 false：服务器不知道类型，来电界面一律显示为语音来电；接听后是否开视频仍按现有规则（默认关摄像头，用户点了才开）。
- LiveCommunicationKit 文档提到系统可能把联系人信息用于手记建议，并可用 `SRResearchDataGeneration = NO` 退出研究数据采集 `[文档：https://developer.apple.com/documentation/livecommunicationkit ]`。我们用的是 CallKit；在 Info.plist 里把这个键设为 NO 没有坏处，一并加上。

### 2.8 与 flutter_webrtc 音频会话的配合

- CallKit 要求在接听动作里配置音频会话，在系统回调 `provider(_:didActivate:)` 之后才开始收发音频。`[文档：https://developer.apple.com/documentation/callkit/making-and-receiving-voip-calls ]`
- WebRTC 的 iOS 库提供手动模式：`RTCAudioSession.useManualAudio`、`isAudioEnabled`、`audioSessionDidActivate(_:)`、`audioSessionDidDeactivate(_:)` `[代码引用：ios/Pods/WebRTC-SDK 的 RTCAudioSession.h]`。
- 做法：系统通话开始（点接听、请求拨出）时把 `useManualAudio` 设为真、`isAudioEnabled` 设为假，平时不开，没有经过系统界面的通话照旧由 WebRTC 自己激活；同时把 WebRTC 的全局音频配置写成通话用的类别和模式（它第一次用到时照抄当时的会话，多半是播放类别），结束时整份还原。`didActivate` 里调 `audioSessionDidActivate` 并把 `isAudioEnabled` 设为真；`didDeactivate` 反过来。Dart 侧 `CallService._configureCallAudioSession` 和 `_deactivateAudioSession` 在 CallKit 启用时不再自己激活、停用会话，只设类别和路由。
- **主动拨出的通话也要走 CallKit**（`CXStartCallAction`），否则手动模式下没有人激活会话，拨出去没有声音。这是把 CallKit 接进来的连带成本，任务 I3 负责。
- 这一整条 `[待实测：T0b]`：锁屏接听后双向有声、扬声器切换正常、挂断后别的应用的音乐能恢复。

---

## 3. 安卓依据

### 3.1 唤醒

- 现在的来电推送同时带 `notification` 和 `data` `[代码引用：FCMService.SendNotification]`。应用在后台或被杀时，这种消息由系统直接显示，**不进应用代码**：「When your app is in the background, Android directs notification messages to the system tray.」只带数据的消息才会交给 `onMessageReceived`。`[文档：https://firebase.google.com/docs/cloud-messaging/android/receive ]` 所以来电必须改成只带数据。
- 高优先级能唤醒休眠中的设备；但「If FCM detects a pattern in which messages don't result in user-facing notifications, your messages may be deprioritized」。`[文档：https://firebase.google.com/docs/cloud-messaging/android/message-priority ]` 我们每条来电都会显示通知，符合要求。「结束」那条不显示新通知，量小，风险低 `[推测]`。
- `onMessageReceived` 里只有很短的执行时间，文档的例子以 10 秒为界。`[文档：同 receive 页]` 所以这里只做一件事：发通知。
- 被用户「强行停止」的应用收不到 FCM，直到用户再次打开 `[推测：安卓通用机制，没有取到原文]`。部分国产系统把「从最近任务划掉」当成强行停止 `[待实测：OPPO 上划掉后还能不能响]`。
- 设备重启后未解锁：应用不支持直接启动模式，收不到，不处理。

### 3.2 来电通知、全屏、锁屏

- 来电样式通知（`NotificationCompat.CallStyle.forIncomingCall`）在通知栏里排最前，自带接听、挂断按钮。`[文档：https://developer.android.com/develop/ui/views/notifications/call-style ]`
- 来电样式通知必须挂在前台服务上，或者带全屏意图，否则发通知时抛异常 `[推测：凭对系统源码 NotificationManagerService 的记忆，参考页没取到这句；A1a 的第一步就是在真机上验证]`。我们带全屏意图，不用前台服务。由人工探针 T0c 验证；不成立时退回普通高优先级通知（类别设为来电、两个按钮），其余设计不变。
- 铃声循环：通知标志 `FLAG_INSISTENT`，「the audio will be repeated until the notification is cancelled or the notification window is opened」。`[文档：https://developer.android.com/reference/android/app/Notification#FLAG_INSISTENT ]` 声音由系统播放，进程被冻结也不受影响 `[待实测：ColorOS]`。铃声用系统默认来电铃声，不打包音频文件。
- 全屏意图权限：安卓 14 起「apps that are allowed to use this permission are limited to those that provide calling and alarms only. The Google Play Store revokes default USE_FULL_SCREEN_INTENT permissions for any apps that don't fit this profile」，并提供 `NotificationManager.canUseFullScreenIntent` 和设置页 `ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT`。`[文档：https://developer.android.com/about/versions/14/behavior-changes-14 ]` 撤销是商店做的，官网安装包不经商店，默认应当是允许的 `[推测，以真机上 canUseFullScreenIntent 的返回值为准]`。没有这个权限时，通知仍会以横幅显示并响铃，只是锁屏时不自动亮出全屏界面。
- 全屏来电界面用一个**独立的原生小界面**（`IncomingCallActivity`，可在锁屏上显示、点亮屏幕），只有头像位、名字、接听、挂断。主界面 `MainActivity` 不加「锁屏上显示」。**接听只有一条路**：通知上的「接听」按钮和全屏界面上的接听按钮都落到 `IncomingCallActivity`（通知按钮带 `answer=1` 直接打开它），由它请求解除锁屏（`KeyguardManager.requestDismissKeyguard`），解锁成功后才打开 `MainActivity` 并关掉自己；用户取消解锁就回到响铃状态。
- 通知按钮必须直接打开界面，不能先发广播再由广播打开界面（安卓 12 起禁止通知跳板）`[推测：安卓 12 行为变更，未取原文]`。所以「接听」是指向 `IncomingCallActivity` 的界面意图，「挂断」是广播。

### 3.3 前台服务

响铃阶段不用前台服务，下面这些限制因此都碰不到，列出来是为了说明为什么这样选：

- 安卓 12 起后台不能启动前台服务，收到高优先级 FCM 是豁免之一，但优先级被降级时会抛异常。`[文档：https://developer.android.com/develop/background-work/services/fgs/restrictions-bg-start ]`
- 安卓 14 起必须声明类型。`phoneCall` 要求声明 `MANAGE_OWN_CALLS` 或者是默认拨号应用；`microphone`、`camera` 受「使用期间」限制，「you cannot create a microphone foreground service while your app is in the background」；`shortService` 约 3 分钟且不能再启动别的前台服务。`[文档：https://developer.android.com/develop/background-work/services/fgs/service-types ]`
- 例外：「The service starts by interacting with a notification」时，后台启动的服务可以用麦克风和摄像头。`[文档：同 restrictions-bg-start，while-in-use 豁免清单]`

我们的做法是点接听就把界面拉到前台，之后用麦克风和现在前台接听完全一样。通话中切后台的保活（一个 `microphone` 类型的前台服务，在界面可见时启动）是现有缺口，不属于响铃，列为后补 8.4。

### 3.4 Telecom、国产系统、没有推送时的兜底

- **自管理 Telecom（Core-Telecom）不做**。它要 `MANAGE_OWN_CALLS`，来电界面仍然要自己发来电样式通知，带来的是蓝牙耳机和手表接听、与蜂窝通话互斥、音频路由托管，并且接入后「Don't use the AudioManager#setCommunicationDevice ... APIs to manage audio routes when using Telecom」，要改现有的音频路由代码。`[文档：https://developer.android.com/develop/connectivity/telecom/voip-app/telecom ]` 收益和这次的目标无关。
- **国产系统的权限**：自启动、后台弹出界面、锁屏显示、电池不限制。这些大多没有公开接口可以查询，网上的办法是反射私有接口，不做。做法是一个「来电提醒检查」页（任务 U1，可后补）：
  - 能查的直接显示状态：通知是否开启、来电通知渠道是否被静音或降级、`canUseFullScreenIntent`、`PowerManager.isIgnoringBatteryOptimizations`。
  - 不能查的按 `Build.MANUFACTURER` 给出对应系统的文字指引（ColorOS、MIUI 或 HyperOS、HarmonyOS 或 EMUI、OriginOS、MagicOS 各一段），加一个「打开应用设置」按钮（`ACTION_APPLICATION_DETAILS_SETTINGS`）。
  - 一个「测试来电」按钮：请求服务器 5 秒后给本机发一条测试来电推送，用户锁屏等它响。这是唯一能真正验证各家系统设置的办法。
- **现有推送渠道在应用被杀时的真实能力**：

  | 渠道 | 客户端是否接入 | 被杀后能否执行代码 | 能否带数据 | 备注 |
  |---|---|---|---|---|
  | APNs 普通推送 | 是 | 否（系统显示） | 能，点开后才读到 | 现状 |
  | APNs VoIP | 否，本批接入 | 能，系统拉起应用 | 能，5 KB | 必须上报 CallKit |
  | FCM 通知消息 | 是 | 否（系统显示） | 点开后才读到 | 现状 |
  | FCM 数据消息 | 服务未处理这种形态，本批接入 | 能，约 10 秒 | 能 | 需要 Google 服务且连得上 |
  | 极光 | **否**。只有后端有发送代码，客户端 `getPushProvider` 写死返回 `fcm`，构建脚本里只有 Firebase `[代码引用：MainActivity.kt、android/app/build.gradle、JPushService]` | — | — | 后端这段代码目前没有任何设备会走到 |
  | 厂商通道（华为、小米、OPPO、vivo、荣耀） | 否 | 否。通知类消息由系统显示；透传消息要求应用进程在 `[第三方：阿里云、腾讯云的厂商通道集成文档]` | — | 见下 |

- **厂商通道为什么本批不接**：OPPO 正式推送权限要求企业开发者且应用已在其商店上架；vivo 未上架应用只能给测试设备发消息 `[第三方：腾讯云 https://cloud.tencent.com/document/product/269/132303 、/132305]`。各家对「即时通讯、音视频通话」类消息另有分类申请（华为的自分类权益、vivo 的系统消息、OPPO 的私信类），不申请就按营销类限量限频 `[第三方：阿里云 https://help.aliyun.com/document_detail/2860774.html ]`。这些都要用户以企业主体去各家后台申请，且应用是官网分发、未上架。即使全部办下来，也只能得到「系统显示一条带铃声的通知」，做不到被杀后执行代码和全屏接听。
- **没有 Google 服务的手机现在的真实状况**：应用切到后台约 7 秒后长连接断开，之后**消息和来电都没有任何提醒**，不只是来电。
- **常驻前台服务保持长连接**（二期候选，本批不做）：一个常驻通知加一个前台服务，让进程和长连接活着，来电经长连接到达后调用本批写好的原生来电通知。代价：通知栏常驻一条、耗电增加、国产系统仍可能杀掉（需要用户手动开自启动和电池不限制）、前台服务类型要选 `specialUse`（官网分发不经商店审核）。本批的原生来电通知接口按「Dart 也能调用」设计（4.3），二期可以直接复用。

---

## 4. 协议与服务器改动

### 4.1 改动的两条既有规则

1. 响铃期 30 秒改 45 秒（`callRingTimeout`、客户端 `AppConfig.callRingTimeout`）。旧版客户端做主叫时自己 30 秒挂断，行为不变。
2. 响铃期内设备**新连上**时补投 offer 的条件，从「这台设备还没回应过」改为「这条连接还没投过，且这台设备没有回绝过」`[代码引用：Hub.callDeviceConnected 里的 !s.confirmed 条件]`。原因：设备在前台回过 `call_ringing` 之后进程被杀，再被推送拉起时是全新进程，不补投它就永远拿不到 offer。客户端已按 `call_id` 去重，同一进程收到重复的只回一次振铃。例外：1.9.0 不去重，响铃中再收到会回忙线，所以旧版设备回过振铃后不再补投。

### 4.2 设备能力上报

`devices` 表加两列（迁移 024，不停机）：

| 列 | 类型 | 含义 |
|---|---|---|
| `voip_token` | `VARCHAR(200) NOT NULL DEFAULT ''` | iOS 的 PushKit token。非空表示这台设备用 VoIP 推送接来电 |
| `call_push` | `TINYINT NOT NULL DEFAULT 0` | 来电推送协议版本，两端的新版都上报 1。安卓：能处理只带数据的来电消息。iOS：应用包里有长铃声、认得替换通知 |

- `PUT /push-token` 和设备注册接口加可选字段 `voip_token`、`call_push`，缺省时不改已有值。结构体字段的 JSON 标签用 `-`：`/devices/list` 直接返回这个结构体，不能把 token 带出去 `[代码引用：auth.Device 的注释]`。
- `voip_token` 是 64 到 200 位十六进制，空串表示清空，其余返回参数错误。
- 退出登录、停用设备、移除设备时两列一起清空（跟随现有清 `push_token` 的全部路径）。改密码、重置身份、注销账号会让其他设备的登录失效，在同一事务里清掉那些设备的 `push_token` 和这两列。
- 同一个 `voip_token` 只归最后上报的设备：写入时在同一事务里清掉其他行的推送凭据，迁移 024 为此加了索引。苹果答复 410 或 `BadDeviceToken` 时清掉这个 `voip_token`。
- 客户端只在「已登录、身份钥就绪、不是只读、不需要先设密码」时上报这两项；任何一项不满足就上报空值。iOS 的 `pushRegistry(_:didInvalidatePushTokenFor:)` 也上报空值。

### 4.3 来电推送

服务器对被叫的每个在用手机设备行，按下表选一种（不看是否在线，和现在一样）：

| 条件 | 发什么 |
|---|---|
| 主叫不是被叫的好友（`social.IsFriend`），或 `call_id` 不是 32 位十六进制 | 现在那条普通通知，不响铃。正文在被叫关闭通知预览时不带名字（现在无条件带名字 `[代码引用：callNotificationText]`） |
| iOS，`voip_token` 非空，开关 `call_voip_enabled` 为真 | VoIP 推送 |
| 安卓，`call_push >= 1`，开关 `call_data_enabled` 为真 | 只带数据的 FCM 消息 |
| iOS，`call_push >= 1`，不满足上一行 | 2.3 的备选推送 |
| 其余（两端的旧版） | 现在那条推送，载荷与现在逐字节相同 |

载荷：

```
APNs VoIP
  头：apns-push-type: voip    apns-topic: <包名>.voip    apns-priority: 10
      apns-expiration: <响铃到期的 Unix 秒>
  体：{"aps":{}, "t":"call", "v":1, "call_id":"<32 位十六进制>", "from":<主叫用户号>, "to":"<被叫用户号>", "ttl":<剩余响铃秒数>}

FCM 来电
  message.android = {"priority":"HIGH", "ttl":"<剩余秒数>s"}      不带 message.notification
  message.data    = {"type":"call", "v":"1", "call_id":"…", "from_user_id":"…", "to":"<被叫用户号>", "ttl":"…"}

FCM 结束
  message.android = {"priority":"HIGH", "ttl":"30s"}
  message.data    = {"type":"call_end", "call_id":"…", "to":"<被叫用户号>", "reason":"answered|rejected|timeout|cancelled"}
```

- `ttl` 是发送那一刻响铃记录还剩多少秒。**不传绝对时间**：手机时钟差几十秒是常事，用绝对时间做硬判断会让这些手机全部不响。设备以「收到的时刻加 `ttl`」作为本机到期时间，下文记作 `exp`，用它做本机的硬超时；`ttl` 不在 1 到 120 之间的推送视为不合规。迟到的推送靠 APNs 的过期时间和 FCM 的存活时间在送达前丢弃。
- `to` 是被叫用户号，**字符串**（`from` 仍是数字），来电、结束和 iOS 备选推送里都有，发给旧版的普通推送没有。原生拿它和本机当前登录的用户号比对：对不上或者没有登录就不响，安卓不发通知，iOS 仍要上报、上报后立刻结束。原因：token 属于手机，换账号后旧账号那行可能还没清掉。推送里没有 `to` 时也按对不上处理，服务器从第一版起就带。
- iOS 的 VoIP 推送发送失败、设备又有 `push_token` 时，改发表里它下面的那种（`call_push >= 1` 是备选推送，否则是普通推送）。
- 「结束」推送在响铃记录结束的每个出口发一次：被接听、手动拒接、超时、主叫挂断、主叫重拨替换、账号删除、全部设备自动回绝、主叫设备被移除（最后两种的原因是 `cancelled`）。发给来电推送时记下的那批 token，不看当时的设备行：响铃期间设备行可能被清掉，手机却还在响。安卓收数据推送，走备选推送的 iOS 收 2.3 的替换通知；接听或拒接的那台除外。走 VoIP 的 iOS 设备不发任何东西。
- 同一被叫的推送按顺序一条接一条发，「结束」不会抢在「来电」前面。单条推送的超时在 10 秒以内。
- 查库和推送都在 `calls.mu` 之外做，沿用 `sendCallPush` 的写法 `[代码引用：hub_calls.go 文件头的加锁说明]`。

### 4.4 配置项（`[push]` 段，都有默认值，不加也能启动）

| 键 | 默认 | 作用 |
|---|---|---|
| `call_voip_enabled` | `true` | 关掉后无视 `voip_token` |
| `call_data_enabled` | `true` | 关掉后无视 `call_push` |
| `call_friends_only` | `true` | 关掉后非好友也发响铃推送 |

---

## 5. 客户端设计

### 5.1 一层原生接口，两端各自实现

新增方法通道 `secure_chat/call_alert`，Dart 侧封装为 `SystemCallAlert`：

| 方向 | 方法 | 说明 |
|---|---|---|
| Dart → 原生 | `capabilities()` | 返回 `{system: bool, reason}`。iOS：CallKit 是否启用。安卓：恒为真 |
| | `setReady({ready: bool, userId: string?})` | `ready`：4.2 的四个条件是否都满足。`userId`：当前登录的用户号，不能接时为空。原生都存下来，`ready` 为假，或来电推送的 `to` 与 `userId` 不同时，安卓忽略来电推送，iOS 上报后立刻结束。推送没有 `to`、或原生还不知道 `userId` 时不比。原生兼容旧的单个布尔 |
| | `setFriendNames({用户号: 名字})` | 好友名镜像，原生存在自己的偏好存储里。好友列表变化时全量覆盖，退出登录时清空 |
| | `setNamePreview(bool)` | 系统来电界面能不能显示名字，跟随账号的通知预览设置（`/auth/profile` 的 `notification_preview`），原生记住，没设过算能。为假时一律显示「Bat Talk 来电」，和推送一致；iOS 来电时应用就在前台的除外，那时没有应用内来电框可看 |
| | `show(callId, fromUserId, expMs)` | 让系统界面为这通来电响铃，按 `callId` 幂等。返回布尔：系统来电是否真的显示出来（勿扰、停用、参数不合规、另一通正在接听或通话中、用户刚挂断过这一通都是假）。应用在后台但进程活着、来电经长连接到达时用。iOS 上正在响的若是另一通只有推送说过、没验证的来电，让位给这一通 |
| | `end(callId, reason)` | 结束系统来电界面。`reason`：`answered_elsewhere`、`remote_ended`、`failed`、`unanswered`、`declined` |
| | `connected(callId)` / `startOutgoing(callId, toUserId)` | iOS 专用，见 I3。`startOutgoing` 等系统答复后返回布尔：是否交给了系统，为假时 Dart 自己管音频。安卓空实现。iOS 上**每一通**电话接通时都要调 `connected`，包括应用内接听的和旧格式通话号的：原生据此决定音频由系统还是由 WebRTC 激活，漏调会没有声音 |
| | `setMuted(bool)` | iOS 专用，报告应用内**现在**是否静音，让系统界面跟上。两种时候要调：应用内改了静音；处理完 `onSetMuted`（**即使状态没变也要调**，原生靠它完成系统界面上的动作）。值和系统界面相同时什么都不做，由它引起的系统动作也不会再发 `onSetMuted`，不会成环。安卓空实现 |
| | `takePending()` | 取得 Dart 还没处理的事：原生正在响的来电（`callId`、`fromUserId`、`expMs`）和用户已经在系统界面上点的操作。**通道注册后、每次 `ensureStarted` 都调一次**：冷启动时原生上报在前、Dart 注册通道在后，那时发的事件会丢 |
| | `ackPending(callId)` | Dart 处理了这一通的接听或挂断后回执，原生才清掉。接听在交给协调器后就回执，**不要等接通**：iOS 上到系统时限（`CXAction.timeoutDate`，没有给出时按 10 秒）还没有回执会当作 Dart 没起来，以失败结束，并留一条挂断让 Dart 不再接通。收到 `onAnswer`、`onDecline` 事件处理完也要回执 |
| | `setBusy(bool)` | 应用内正有电话。iOS 用来补强占线判断（没有经过系统界面的通话原生不知道）：为真时别的来电推送上报后立刻结束；不影响 `show` |
| | `voipToken()` | iOS 专用，取当前的 PushKit token，没有返回空串。首个 token 可能早于 Dart 注册通道，注册后要主动取一次 |
| 原生 → Dart | `onIncoming(callId, fromUserId, expMs)` | 原生因推送开始响铃。系统没有显示（勿扰等）时不发，由 `show` 引起的不发 |
| | `onAnswer(callId, fromUserId)` / `onDecline(callId)` | 用户在系统界面上的操作。通话中、拨出中从系统界面挂断也是 `onDecline` |
| | `onAudioActive(bool)` | iOS 专用，系统激活或收回音频会话 |
| | `onSetMuted(bool)` | iOS 专用，用户在系统界面上按了静音。Dart 把麦克风设成这个状态后调 `setMuted(实际状态)`；一直不调，系统界面上的动作会超时 |
| | `onVoipToken(token)` | iOS 专用，PushKit token 更新或失效（空串）。走这条新通道，不经 `main.dart` 里 `secure_chat/push` 的统一处理器 |

参数格式以 `system_call_alert.dart` 的注释为准：单个参数直接传值，多个参数传以参数名为键的 Map。`takePending` 返回 `{incoming: [{callId, fromUserId, expMs}], actions: [{type, callId, fromUserId}]}`，`type` 是 `answer` 或 `decline`，没有时返回空：

- Dart 第一次调 `takePending` 之后，原生才发 `onIncoming`、`onAnswer`、`onDecline`；之前的都留给 `takePending`。
- 正在响的来电、没有回执的接听和挂断，到期前每次都返回，同一件事 Dart 会收到多次。不能取一次就清掉：Dart 等结果会超时，用户的操作就丢了。
- iOS 的到期：接听等到系统时限为止；已接听或拨出的通话从系统界面挂断的，保留 120 秒；其余到 `expMs`。
- iOS 上挂断了一通 Dart 还不知道的来电时，`incoming` 和 `actions` 里都有它。

`call_id` 是 16 字节的十六进制 `[规格 1.5]`，iOS 把这 32 个字符加上连字符当作 CallKit 的 UUID，不需要映射表。例外：上报后立刻结束的、结束后又重新响的，用新的随机 UUID。

### 5.2 协调器

新增 `CallAlertCoordinator`（纯 Dart，依赖可注入），订阅 `CallService.stateStream`、`noticeStream` 和 `SystemCallAlert` 的事件。**`CallService` 的来电校验逻辑一行不改**，协调器只决定「谁来呈现」和「什么时候替用户调 `answerIncoming`」。

呈现规则：

| 平台与状态 | 谁响铃、谁显示 |
|---|---|
| iOS，CallKit 启用 | 一律系统。应用内来电框和应用内铃声都不出 |
| iOS，CallKit 禁用 | 前台：应用内（现状）。后台：只有备选推送 |
| 安卓，界面在前台（`resumed`） | 应用内（现状，铃声震动由 `wip/ring` 负责） |
| 安卓，其余 | 系统通知 |
| 安卓，应用内响铃途中切到后台 | 调 `show` 转给系统通知，应用内铃声停；切回前台时 `end(callId, …)` 撤掉通知，应用内继续 |
| 桌面 | 不变 |

协调器不碰界面。接听后「把通话页推出来」通过一个注入的回调 `presentAnsweredCall(callId, remoteUserId)` 完成，由 `IncomingCallManager` 实现（任务 D4），内部用现有的 `pushCallScreen` `[代码引用：start_call.dart]`，并沿用它的 `_openingCallScreen` 标记。

收到 `onIncoming`、`onAnswer`、`takePending` 的结果时，第一件事都是 `WebSocketService().ensureAlive()`：进程还活着但长连接早已被系统掐断是最常见的情况，iOS 被推送唤醒时又没有「回到前台」事件来触发重连。这个方法不依赖界面 `[代码引用：WebSocketService.ensureAlive]`。第二件事是看 `CallService` **此刻**是不是已经在为同一个 `call_id` 响铃（应用在前台时收到 offer、随后切到后台的情况），是就直接进入「已就绪」，不要只等状态变化。

状态机（每个 `call_id` 一份，至多保留 4 份，超出丢最旧的）：

```
原生 onIncoming ──► 等 offer ──(CallService 进入 incoming 且 call_id、主叫都相符)──► 已就绪
     │                 │                                                          │
     │                 ├─(8 秒内没等到，从长连接确认连上算起)─► end(remote_ended)
     │                 ├─(noticeStream 报这通被拒绝)────────► end(failed)
     │                 └─(到 exp)───────────────────────► end(unanswered)
     │
用户 onAnswer：
     已就绪 ─► presentAnsweredCall ─► CallService.answerIncoming(callId)
     等 offer ─► 记下「已点接听」，就绪后立刻 answerIncoming；10 秒仍未就绪 ─► end(failed)，提示「未能接通」
用户 onDecline：
     已就绪 ─► CallService.rejectIncoming(callId)（发出手动拒接，其余设备停响）
     等 offer ─► 记下「已点挂断」，就绪后立刻 rejectIncoming；没等到就算了
CallService 这通进入 ended（任何原因）─► end(callId, 对应原因)
```

- 「相符」指 offer 的 `call_id` 等于推送里的，且 offer 的发送方等于推送里的主叫用户号。不相符的 offer 走正常的应用内流程，不继承「已点接听」。
- iOS 在后台接听时没有转场动画可等，`presentAnsweredCall` 先调 `answerIncoming` 再推页面；安卓和现在一样，页面就位后再接听。
- **应用内的未接来电记录只由 `CallService` 对验证过的来电写，和现在一样。** 只收到推送、没等到 offer 的来电不写任何应用内记录：那是没验证过的数据。安卓原生层可以留一条「有一通未接来电」的系统通知，不进聊天记录。
- 安卓的 `onDecline` 在应用没启动时到不了 Dart：原生只撤掉本机通知，主叫继续等到超时或别的设备接。这是「响铃期间不启动 Flutter」的代价。
- `CallService.answerCall` 里的全部检查（身份可写、对方公钥指纹没变、时间偏差、DTLS 指纹）照常生效，失败时 `_handleSetupError` 把状态带到 `ended`，协调器随之结束系统界面。

### 5.3 不依赖界面的启动路径

现状：连长连接和 `CallService.initialize` 在启动页最短 800 毫秒、联网核对身份钥之后的 `addPostFrameCallback` 里 `[代码引用：main.dart 启动流程、_initializeNetworkServices]`。后台被拉起时没有帧，这个回调不保证执行 `[推测，T0a 验证]`。

新增 `CallWake.ensureStarted()`，可重复调用、只生效一次：

1. 读 `userBox` 的 token 和用户号；没有就 `setReady(false)` 返回。
2. `SignalProtocolService.initialize`；`isIdentityKeyReady` 为假、`passwordSetupPending` 为真、`identityReadOnly` 为真，任一成立就 `setReady(false)` 返回。这里只用本机结果（`IdentityKeyGate().localResult()`），不等联网核对；联网核对照旧在界面路径上进行。
3. `WebSocketService().connect()`、`CallService().initialize()`、`IncomingCallManager().initialize(navigatorKey)`、启动协调器。

调用时机：原生发来 `onIncoming` 或 `onAnswer` 时；启动时发现 `takePending()` 非空时（有待办的接听操作就跳过启动页的最短展示时长）；以及原来的 `_initializeNetworkServices`（改为调它，保证只有一套初始化）。初始化只做一次，但**每次调用都会 `ensureAlive` 并重新 `takePending`**。

`CallWake` 可能先于联网的身份钥核对连上长连接。核对随后判定未就绪（回询问页、只读）时：`setReady(false)`、清空能力上报、协调器把正在响的系统来电以失败结束；长连接的处理沿用现有离开主页时的逻辑，不另写一套。

iOS 重启后未解锁的保护（2.6）：`main()` 在 `Hive.initFlutter()` 之前先调通道 `secure_chat/push` 的 `isProtectedDataAvailable`，为假就等原生的 `onProtectedDataAvailable` 事件。方法名沿用，含义是「重启后解锁过没有」，锁屏但解锁过时为真（2.6）。事件没有参数，只在 Dart 问过且得到假之后才发。安卓恒返回真。

### 5.4 与 `wip/ring` 的衔接

- `wip/ring` 目前与本分支同一提交，还没有任何改动 `[实查：两者都是 a2b4a11]`。假设它独占 `lib/services/ringtone_service.dart`，可能还会改 `incoming_call_overlay.dart` 里播放铃声的那几行。
- 本批**不改** `ringtone_service.dart`。约定一条规则：**系统已经在为这通来电响铃时，应用内不响铃、不震动、不弹来电框**。判断入口只有一个：`CallAlertCoordinator.presentationFor(callId)` 返回 `inApp` 或 `system`。
- 本批对 `incoming_call_overlay.dart` 的改动限于三处：`_onCallState` 里一处判断（`system` 时不调 `_showIncomingCallDialog`）、`updateFriendCache` 里一行（把名字同步给原生）、新增一个 `openAnsweredCall` 方法（把接听按钮里推通话页的那段提出来共用，不碰铃声）。这一项（任务 D4）排在 `wip/ring` 合入之后做；`wip/ring` 若先改了那几行，D4 在它的结果上加判断。
- `wip/ring` 如果加了铃声音频文件，2.3 的 iOS 备选推送铃声直接用它转成 CAF（`afconvert`，30 秒以内）；没有的话任务 I4 用 `RingtoneService` 现有的合成参数生成一个。

---

## 6. 要不要用 flutter_callkit_incoming

| | flutter_callkit_incoming 3.1.6 | 自己写原生 |
|---|---|---|
| 维护 | 活跃，2026-09 仍在发版，支持 Swift 包 `[实查：pub.dev 接口]` | 自己负责，约 350 行 Swift、450 行 Kotlin |
| iOS 的 PushKit 入口 | **仍要自己在 AppDelegate 里写** `PKPushRegistry` 和委托，再调插件的 `sharedInstance?.showCallkitIncoming(..., fromPushKit: true)` `[代码引用：插件 README 的 PushKit 一节]`。`sharedInstance` 在插件注册后才有；本工程用隐式引擎，后台被拉起时插件是否已注册没有保证，为空就等于没上报，应用被系统终止 | 原生对象在 `didFinishLaunching` 里创建，不依赖引擎 |
| 安卓权限 | 清单自动合入 `MANAGE_OWN_CALLS`、`DISABLE_KEYGUARD`、`ACCESS_NOTIFICATION_POLICY`、`FOREGROUND_SERVICE_PHONE_CALL`、`FOREGROUND_SERVICE_CAMERA`、`FOREGROUND_SERVICE_MICROPHONE`、`WAKE_LOCK` 等，并带 `phoneCall|microphone|camera` 类型的前台服务 `[代码引用：插件 android/src/main/AndroidManifest.xml]` | 只加 `USE_FULL_SCREEN_INTENT`、`VIBRATE` |
| 隐私控制 | 通话记录、handle 类型等要看它暴露了哪些参数 | 2.7 的每一项都在自己手里 |
| 合规 | 地区开关要自己另写 | 同样要写，但和上报逻辑在一处 |
| 与现有 `IncomingCallManager` | 插件自带一套来电界面和事件流，要和现有的状态机对接两次 | 协调器直接接现有的流 |

**推荐自己写**。决定因素是第二行：最危险的那段（收到推送立刻上报）无论如何都得自己写原生，插件省下的只是 CallKit 的样板代码，换来的是一串用不上的权限和一个时序上的不确定。工程里已经有自己的原生通道和推送代码（`AppDelegate.swift`、`MainActivity.kt`、`MyFirebaseMessagingService.kt`），风格一致。

---

## 7. 安全、骚扰、多设备

### 7.1 服务器被入侵时能做什么

| 能做 | 不能做 |
|---|---|
| 让任何一台手机响铃（伪造或重放来电推送） | 让手机接通：接听后协调器等的是一份能用主叫公钥解开、时间和承诺都合规的 offer，等不到就以失败结束 |
| 显示成任意一个好友在来电（推送里的主叫用户号是它填的，名字从本机取） | 显示它自己编的名字：镜像里查不到的用户号一律显示「Bat Talk 来电」 |
| 丢弃推送、让响铃不停或提前停 | 打开麦克风、摄像头：`getUserMedia` 只在 `answerCall` 里、校验通过之后调用 |
| 知道谁在什么时候给谁打电话（现状就能） | 知道是语音还是视频；推送里没有类型，也没有任何密文 |

必须有反例测试的检查（去掉检查，测试必须失败）：

1. 用户点了接听但 offer 没到：不调 `getUserMedia`、不建连接。
2. 到达的 offer 的发送方与推送里的主叫不同：不自动接听。
3. 到达的 offer 被 `_openEncryptedOffer` 拒绝（解不开、公钥有未确认变更、时间偏差）：系统界面结束，不接通。
4. `setReady(false)` 时：安卓不发通知，iOS 上报后立刻结束。
5. `ttl` 不合规、`call_id` 格式不对：安卓不响；iOS 必须上报，上报后立刻结束。

主叫不在好友名镜像里**照常响铃**，名字显示「Bat Talk 来电」。镜像会过期（后台期间新加的好友、升级后还没打开过应用），拿它拦来电会掐掉真好友；是不是好友由服务器在发推送前判断（4.3），服务器被入侵时这一条本来也拦不住。

### 7.2 骚扰

- 现状：`call_offer` 只查屏蔽和频率，不查好友 `[代码引用：Hub.handleCallOffer]`。本批不改长连接上的 offer 投递（前台时陌生人来电的表现不变，客户端本来就只在解得开时才响），只限制**响铃推送**：非好友不发。
- 频率沿用现有上限：同一主叫对同一被叫每分钟 6 次，合计每分钟 20 次 `[代码引用：callOffersPerCallee、callOffersPerCaller]`。
- 原生层同一时间只为一通来电响铃；响铃中再来第二通推送，安卓忽略，iOS 上报后立刻结束（Dart 侧照常回 `call_busy`）。
- 推送伪造：APNs 和 FCM 的发送都需要服务器凭证，第三方伪造不了；凭证泄露等同于服务器被入侵，结论同 7.1。

### 7.3 多设备各种结局

| 情形 | 安卓（未启动 Dart） | iOS（已被唤醒，连着长连接） |
|---|---|---|
| 别的设备接听 | 收 `call_end(answered)`，撤通知，不记未接 | 收 `call_handled_elsewhere`，以「已在别处接听」结束 |
| 别的设备手动拒接 | `call_end(rejected)`，撤通知，不记未接 | 同上，原因为拒接 |
| 主叫挂断 | `call_end(cancelled)`，撤通知，改发「未接来电」 | 收 `call_hangup`，以对方结束收尾；offer 已验证过的由 `CallService` 照常记未接 |
| 超时 | 本机通知在 `exp` 前 8 秒自动消失；`call_end(timeout)` 到了就改发「未接来电」 | 协调器到 `exp` 结束；未接记录同上 |
| 「结束」推送没送到 | 靠通知自带的超时（`setTimeoutAfter`） | 不依赖推送 |
| 本机正在通话 | 不论前台还是后台，原生都不发通知，只发 `onIncoming`（Dart 用 `setBusy(bool)` 告诉原生正在通话或呼出），Dart 回 `call_busy` | 上报后立刻结束，Dart 回 `call_busy` |
| 被屏蔽 | 服务器不推送（现状） | 同左 |
| 身份只读的设备 | `setReady(false)`，不响 | 不上传 VoIP token；残留推送上报后立刻结束 |
| 勿扰或专注模式 | 由通知渠道和系统设置决定 | 上报会返回错误，协调器当作「本机不响」，不回绝，让其他设备继续 |

iOS「上报后立刻结束」会不会在屏幕上闪一下 `[待实测]`。iOS 26.4 起前台和通话中已经不上报（2.1）。

---

## 8. 两端流程与任务拆分

### 8.1 iOS 时序（CallKit 启用）

```
t=0      主叫发 offer ─► 服务器建响铃记录（45 秒），给被叫每台 iPhone 发 VoIP 推送
t≈1–3s   系统拉起或唤醒应用 ─► CallKitBridge 在回调里立刻 reportNewIncomingCall
           名字：好友名镜像；没有就显示「Bat Talk 来电」
           ready 为假 / 文件读不到 / 已在响另一通 / 推送不合规 ─► 上报后立刻 reportCall(endedAt:reason:)
         系统界面开始响铃
同时     Dart：冷启动的经 takePending、已在运行的经 onIncoming 得知
           ─► CallWake.ensureStarted（含 ensureAlive）─► 连长连接 ─► 服务器补投 offer
           ─► CallService 解密校验 ─► 进入 incoming，回 call_ringing
           协调器：这通「已就绪」
用户点接听（锁屏也可以）
         CXAnswerCallAction ─► onAnswer ─► presentAnsweredCall ─► answerIncoming
           ─► 建连接、发 answer ─► 通知原生 fulfill
           10 秒没就绪 ─► action.fail()，系统界面显示失败
         系统激活音频会话 ─► didActivate ─► 打开 WebRTC 音频
t=exp    还没人接 ─► 协调器 end(unanswered)
```

冷启动预算：推送到达到「已就绪」，目标 3 秒以内（引擎和 Hive 约 1 到 2 秒，长连接和补投 1 秒以内）`[待实测：iPhone SE 3]`。用户在这之前点接听由 10 秒等待兜住。

### 8.2 安卓时序

```
t=0      同上，服务器发只带数据的 FCM
t≈1–5s   MyFirebaseMessagingService.onMessageReceived(type=call)
           界面在前台 ─► 只通知 Dart 确认长连接，原生不发通知
           否则 ─► CallAlertManager.showIncoming
                    来电样式通知：系统铃声循环、震动、全屏意图 ─► IncomingCallActivity
                    setTimeoutAfter(exp − 8 秒 − 现在)
用户点接听（通知按钮或全屏界面，都落到 IncomingCallActivity）
         请求解除锁屏 ─► 取消：继续响铃
                      ─► 成功：把通知换成无声的「正在接通」，打开 MainActivity（带 call_id、主叫）
              进程已在：onAnswer 事件
              冷启动：Dart 启动时 takePending 取到，跳过启动页最短时长
           ─► CallWake.ensureStarted ─► 连长连接 ─► 补投 offer ─► 校验 ─► incoming
           ─► 协调器 presentAnsweredCall ─► 通话页就位后 answerIncoming
           界面上先显示「正在接通 某某…」可取消；10 秒没就绪提示「通话已结束」
用户点挂断
         只撤掉本机通知（见 5.2）
```

冷启动预算：点接听到通话页，目标 5 秒以内，`exp` 前留的 8 秒就是为它 `[待实测：OPPO]`。

### 8.3 任务表

每项一个子代理，约 20 轮；每份派单不超过 4 条修改；表里的文件由该项独占，标「顺序」的共用文件，前一项测试通过再派下一项。写代码用 opus；标「复杂」的由 fable 审查，其余 opus。后端任务先读项目规范：控制器 `.claude/skills/beego-api/02-controller-pattern.md`、请求体 `05-dto-usage.md`、查询 `.claude/skills/mysql/01-orm-basic.md`、模型 `.claude/skills/beego-models/00-README.md`。客户端文件路径省略 `frontend/`。

**探针（决定方案是否成立）**

| 编号 | 内容 | 独占文件 | 依赖 |
|---|---|---|---|
| T0-tool | 一个命令行小工具：用配置里的密钥路径、密钥号、团队号（从环境变量或参数读，不打印）向指定 token 发一条 VoIP 或普通推送，可选沙盒或正式环境 | `backend/cmd/voippush/main.go`（新） | 无 |
| T0a | 人工：装上 I1b 之后的 TestFlight 包，应用划掉后发 VoIP 推送，看日志回答：① Dart 的 `main` 有没有跑；② 隐式引擎的回调 `didInitializeImplicitFlutterEngine` 有没有来；③ `addPostFrameCallback` 会不会触发；④ 后台能否连上长连接 | 本文 | I1b |
| T0b | 人工：I3 之后，锁屏接听一通真实来电，回答 2.8 的三项、去掉 `audio` 后台模式是否还能通话，并测出接听动作最多能挂起多久（5.2 假定可以等 10 秒，系统的超时更短就按实测值改） | 本文 | I3、D3 |
| T0c | 人工：A3 之后的第一个调试包装到 OPPO，用 T0-tool 之外的办法也行（`adb shell am broadcast` 触发调试入口）发一条来电通知，回答：① 不挂前台服务、只带全屏意图的来电样式通知是否抛异常；② 在设置里关掉全屏意图权限后是否抛异常；③ 进程被冻结后铃声是否继续循环 | 本文 | A3 |

T0a 的第 ①② 项若为否：改为在 `AppDelegate` 里显式创建并持有引擎、由 `SceneDelegate` 把界面挂上去（Flutter 的预热引擎写法），作为新增任务 I0 插在 I1b 之后，其余任务不变。T0b 不通过：iOS 退回 2.3 的备选路径上线，CallKit 顺延。T0c 第 ①② 项抛异常：按 3.2 退回普通高优先级通知，改动限于 `CallAlertManager.kt`。

**后端**

| 编号 | 内容 | 独占文件 | 依赖 | 审查 |
|---|---|---|---|---|
| B1 | 迁移 024；`Device` 加两个字段（JSON 标签 `-`）；`UpdateInstallPushToken`、`UpdateDevicePushToken` 及全部清 token 的路径带上新列；模型测试 | `backend/database/migrations/024_devices_call_push.sql`（新）、`backend/models/auth/user.go`、`backend/models/auth/device_session.go`、`backend/models/auth/device_push_token_test.go` | 无 | 普通 |
| B2 | 接口：请求体加 `voip_token`、`call_push`；控制器透传；接口测试 | `backend/dto/device.go`、`backend/controllers/api/device_controller.go` 及其测试 | B1 | 普通 |
| B3 | 底层发送：`APNsService.SendVoIP`、`SendCallFallback`（长铃声、时间敏感、折叠号、到期）；`FCMService.SendData`（只带数据、存活时间）；各自测试。先看 `apns2/payload` 有没有 `InterruptionLevel`，没有就自己构造载荷 | `backend/services/push/apns.go`、`fcm.go`、`types.go`、`apns_log_test.go`、`push_send_test.go`（新） | 无 | 普通 |
| B4 | **新增** `Manager.SendCallPush(callee, caller, callerName, callID, ttl, isFriend)`，按 4.3 的表逐设备选择；新增 `SendCallEnded`；读 4.4 的三个开关；备选推送和非好友推送的正文尊重通知预览设置。**旧的 `SendCallNotification` 原样保留**：它的调用点在 B5a 独占的文件里，现在改签名会让整个后端编译不过 | `backend/services/push/manager.go`、`call_notification_test.go`、`backend/services/init.go`、`backend/conf/app.example.conf` | B1、B3 | 复杂 |
| B5a | `hub_calls.go` 之一：响铃 45 秒；`callDeviceConnected` 的补投条件（4.1 第 2 条）；`sendCallPush` 改调 `SendCallPush`，传 `call_id`、剩余秒数、好友关系（查库在锁外）；切换后删掉 `manager.go` 里已无人调用的 `SendCallNotification`（B4 已完成，该文件此时空闲） | `backend/services/websocket/hub_calls.go`、`hub_calls_test.go`、`backend/services/push/manager.go`（仅删除旧方法） | B4 | 复杂 |
| B5b | 之二（顺序）：响铃记录的每个结束出口调 `SendCallEnded`（4.3），锁外执行；测试覆盖六个出口和「接听的那台不发」 | 同 B5a | B5a | 复杂 |

**iOS 原生**

| 编号 | 内容 | 独占文件 | 依赖 | 审查 |
|---|---|---|---|---|
| I1a | `CallKitBridge`：`PKPushRegistry`、`CXProvider`（2.7 的配置）、收到推送立刻上报、推送校验与「上报后立刻结束」的各分支、`exp` 硬超时、好友名镜像与 `ready` 标志（`UserDefaults`）、地区开关；登记进工程文件并 `flutter build ios --no-codesign` 通过 | `ios/Runner/CallKitBridge.swift`（新）、`ios/Runner.xcodeproj/project.pbxproj` | 无 | 复杂 |
| I1b | 接进应用：`didFinishLaunching` 里创建 `CallKitBridge`；引擎回调里挂 `secure_chat/call_alert` 通道（先只实现 `voipToken`、`onVoipToken`、`takePending`）；`secure_chat/push` 加 `isProtectedDataAvailable` 方法和 `onProtectedDataAvailable` 事件；Info.plist 与权限文件按 2.5 改 | `ios/Runner/AppDelegate.swift`、`ios/Runner/Info.plist`、`ios/Runner/Runner.entitlements` | I1a | 复杂 |
| I2 | 通道其余方法的原生一侧（顺序）：`show`、`end`、`setReady`、`setFriendNames`、`capabilities`，以及 `onIncoming` 事件；接听和挂断动作转成事件，接听动作挂起到 Dart 回 `connected` 或超时 | `ios/Runner/CallKitBridge.swift` | I1b、T0a | 复杂 |
| I3 | 音频与拨出（顺序）：手动音频模式、`didActivate`/`didDeactivate`、`onAudioActive` 事件；`startOutgoing` 用 `CXStartCallAction`，通话结束时上报 | 同 I2 | I2 | 复杂 |
| I4 | 备选推送用的铃声（29 秒以内的 CAF）加进应用包 | `ios/Runner/call_ring.caf`（新）、`ios/Runner.xcodeproj/project.pbxproj`（顺序，接 I1a） | I1a | 免 |

**安卓原生**

| 编号 | 内容 | 独占文件 | 依赖 | 审查 |
|---|---|---|---|---|
| A1a | `CallAlertManager`：来电通知渠道（编号带版本，系统铃声、震动）、来电样式通知的构建与撤销、`FLAG_INSISTENT`、超时、「正在接通」与「未接来电」两种替换、推送校验、好友名镜像与 `ready` 标志（`SharedPreferences`）、「界面是否在前台」标志（由 A3 的 `MainActivity` 在 `onResume`、`onPause` 里写，A2 读）；`CallActionReceiver` 处理挂断。通知的构建写成一个函数，T0c 不通过时只换这一个函数 | `android/app/src/main/kotlin/com/iamxmm/battalk/CallAlertManager.kt`（新）、`CallActionReceiver.kt`（新） | 无 | 复杂 |
| A1b | 全屏来电界面：可在锁屏显示、点亮屏幕，名字加两个按钮，收到撤销广播时自己关闭；带 `answer=1` 打开或点了接听时请求解除锁屏，成功后打开 `MainActivity` 并关掉自己（3.2） | `IncomingCallActivity.kt`（新）、`res/layout/activity_incoming_call.xml`（新）、`res/values/styles.xml`、`res/values-night/styles.xml` | A1a | 普通 |
| A2 | `onMessageReceived` 分流：`type=call`、`type=call_end` 交给 `CallAlertManager`；界面在前台时只转给 Dart；其余类型行为不变 | `MyFirebaseMessagingService.kt` | A1a | 普通 |
| A3 | `MainActivity`：`secure_chat/call_alert` 通道全部方法；接听意图（冷启动与 `onNewIntent`）、`takePending`；在 `onResume`、`onPause` 里写前台标志；一个只在调试构建里生效的入口，用来不经推送直接触发来电通知（T0c 用）；`requestPushPermission` 返回真实结果（现在恒为真 `[代码引用：push_token_service.dart 的注释]`）。清单：两项权限、新界面和广播接收器的声明 | `MainActivity.kt`、`AndroidManifest.xml` | A1b | 复杂 |

**Dart**

| 编号 | 内容 | 独占文件 | 依赖 | 审查 |
|---|---|---|---|---|
| D1 | `SystemCallAlert`：通道封装（自己注册处理器，不经 `main.dart`）、事件流含 `onVoipToken`、桌面和测试用的空实现 | `lib/services/system_call_alert.dart`（新）、`test/system_call_alert_test.dart`（新） | 无 | 普通 |
| D2 | `CallAlertCoordinator`：5.2 的呈现规则和状态机，`presentAnsweredCall` 与长连接确认都是注入的依赖，全部用假时钟测试；7.1 的反例 1、2、3；「收到 `onIncoming` 时 `CallService` 已在响同一通」的用例 | `lib/services/call_alert_coordinator.dart`（新）、`test/call_alert_coordinator_test.dart`（新） | D1 | 复杂 |
| D3 | `CallWake.ensureStarted`（5.3）；协调器的 `presentAnsweredCall` 做成 `CallWake` 上一个可设置的回调，默认只调 `answerIncoming`（D4 在 `IncomingCallManager.initialize` 里把它换成 `openAnsweredCall`，D3 不依赖 D4）；`main.dart` 改为调它、冷启动有待办操作时跳过启动页最短时长、`Hive.initFlutter` 之前的文件保护检查（含统一处理器里的 `onProtectedDataAvailable`）；`AppConfig.callRingTimeout` 改 45 | `lib/services/call_wake.dart`（新）、`lib/main.dart`、`lib/config/app_config.dart`、`test/call_wake_test.dart`（新） | D2 | 复杂 |
| D4 | 来电框接协调器：5.4 的两处，加一个 `openAnsweredCall(callId, remoteUserId)` 方法（复用接听按钮里现有的推页面逻辑和 `_openingCallScreen` 标记；iOS 且应用不在前台时先接听再推页面），并在 `initialize` 里把它设给 `CallWake` 的回调；现有来电相关测试补「系统呈现时不弹框」 | `lib/ui/screens/call/incoming_call_overlay.dart`、`test/incoming_call_elsewhere_test.dart` | D3、`wip/ring` 合入 | 普通 |
| D5 | 能力上报：`PushTokenService` 从 `SystemCallAlert` 取 VoIP token 及其刷新流（不动 `main.dart`）；`AuthService` 和 `DeviceService` 按 4.2 上报与清空，状态变化时调 `setReady` | `lib/services/push_token_service.dart`、`lib/services/auth_service.dart`、`lib/services/device_service.dart`、对应测试 | D1、B2 | 复杂 |
| D6 | `CallService` 的 iOS 音频会话让位（2.8）和拨出时调 `startOutgoing`、接通时调 `connected` | `lib/services/call_service.dart`、`test/call_service_callkit_test.dart`（新） | D1、I3 | 复杂 |
| D7 | 文案（三语）：正在接通、未能接通、未接来电、已在其他设备接听、没有 Google 服务的提示、检查页全部文字 | `lib/ui/i18n/app_text.dart` | 无 | 免 |

**可后补**

| 编号 | 内容 | 独占文件 | 依赖 |
|---|---|---|---|
| U1 | 「来电提醒检查」页（3.4）和服务器的测试来电接口 | 设置页新文件、`backend/controllers/api/call_controller.go` | A3、B4、D7 |
| U2 | 文档：在 `calls-video-desktop-plan.md` 6.3 节和文末标注已被本文取代；`multi-device-implementation.md` 7.3 标注补投条件已改 | 那两份文档 | 全部完成后 |

并行波次：

```
第一波（并行）：T0-tool、B1、B3、I1a、A1a、D1、D7
                      B1 之后接 B2；I1a 之后接 I1b、I4
人工：T0a（需要一个 TestFlight 包，只含 I1a、I1b）
第二波（并行）：B4 → B5a → B5b
               I2 → I3
               A1b、A2 → A3
               D2 → D3
               D5（等 B2）
第三波：D6（等 I3）、D4（等 wip/ring）
人工：T0c（A3 之后即可做，不用等别的）、T0b，然后第 9.3 节全部实测
后补：U1、U2
```

子代理停下后，主会话先自己跑一遍编译和测试再派下一项：后端 `go build ./... && go test ./services/... ./models/...`（数据库测试要设 `TEST_MYSQL_DSN`、`TEST_REDIS_ADDR`，不设会静默跳过，见项目记忆）；客户端 `flutter analyze` 加该项自己的测试；改了原生的再跑 `flutter build apk --debug` 或 `flutter build ios --no-codesign`。

### 8.4 明确后补、本批不做

- 安卓通话中切后台的保活（`microphone` 类型前台服务，界面可见时启动）。
- 安卓本机点挂断时通知主叫。
- 没有 Google 服务的安卓：常驻连接（3.4）。
- U1 检查页。

---

## 9. 测试

### 9.1 自动化

| 位置 | 断言 |
|---|---|
| B4 | 4.3 的表每一行各一例；两个开关关掉后退回旧推送；VoIP 载荷里没有名字、没有 `alert`；FCM 来电消息没有 `notification` 字段 |
| B5a | 设备回过振铃后换一条新连接，offer 再投一次；已回绝的设备不再投；45 秒到期 |
| B5b | 六个结束出口各发一次「结束」推送，接听的那台不发；推送调用不在 `calls.mu` 内（用现有的测试缝替换后断言） |
| D2 | 状态机每条边；呈现规则表每一行；安卓响铃途中前后台切换 |
| D3 | 未登录、身份钥未就绪、待设密码、只读四种情况各自 `setReady(false)` 且不连长连接；重复调用只初始化一次 |
| D5 | 四个条件任一不满足时上报空值；退出登录清空 |

反例（去掉对应检查，测试必须失败）：7.1 列的五条，前三条在 D2，第四、五条在原生层，用 9.3 的真机步骤覆盖（原生没有单元测试设施，不为此新建）。

### 9.2 兼容

- 新后端加旧客户端（1.9.0、没有本批代码的 1.10.0 构建）：两列为默认值，走旧推送，行为与现在逐字节相同（B4 的测试固定旧载荷）。
- 新客户端加旧后端：多传的两个字段被忽略，收不到新推送，表现和现在一样。
- 新旧客户端互拨：旧版主叫 30 秒自己挂断；新版主叫等 45 秒。

### 9.3 真机实测清单

设备：OPPO CPH2709（Android 15）、iPhone SE 3。主叫用第三台设备或 Mac。

准备：

- iPhone 必须用 **TestFlight 包**（线上是正式环境的推送，Xcode 直接装的包拿到的是开发环境 token，必然失败）。构建前确认：App ID `com.battalk.app` 已开 Push Notifications（已有）和 Time Sensitive Notifications（新开）；描述文件重新生成或由 Xcode 自动签名刷新；权限文件带上新键。VoIP 推送不需要额外的 App ID 能力或证书。
- OPPO：先确认这台有 Google 服务并且设备行里 `push_provider` 是 `fcm`、`push_token` 非空（用应用内调试日志看上报，不连线上库）。CPH 开头是海外型号 `[推测]`。
- 后端先部署到线上（要先得到用户确认），或者两端指向本地后端：本地后端发不了真实推送时用 T0-tool 手工发。

每项记录：是否响铃、从拨出到响铃的秒数、从点接听到双向有声的秒数。

| # | 场景 | OPPO | iPhone |
|---|---|---|---|
| 1 | 应用在前台 | 应用内来电框（现状） | 系统来电横幅，应用内不弹框、不重复响 |
| 2 | 切到后台 10 秒后（长连接已断） | 通知横幅加铃声，点接听进通话 | 系统来电界面 |
| 3 | 锁屏、屏幕熄灭 | 亮屏出全屏来电界面；点接听要求解锁，解锁后接通 | 锁屏滑动接听，不解锁即可通话 |
| 4 | 从最近任务划掉后 | 记录能否响（3.1 待实测项） | 能响能接 |
| 5 | 锁屏放置 30 分钟后 | 能响 | 能响 |
| 6 | 响铃中主叫挂断 | 2 秒内停响，出现「未接来电」 | 停响，应用内有未接记录 |
| 7 | 没人接 | 约 37 秒停响；主叫 45 秒看到无人接听 | 45 秒停响 |
| 8 | 两台手机同账号，一台接听 | 另一台停响，不记未接 | 同左，提示已在其他设备接听 |
| 9 | 锁屏时点挂断 | 本机停响；主叫继续等（已知限制） | 主叫立刻看到被拒接 |
| 10 | 非好友来电（后台） | 只有一条普通通知，不响铃 | 同左 |
| 11 | 被屏蔽者来电 | 无任何提示 | 同左 |
| 12 | 退出登录后再被拨打 | 不响 | 不响 |
| 13 | 用 T0-tool 发一条伪造的来电推送（好友的用户号，随机 `call_id`），点接听 | 进应用，约 10 秒后提示通话已结束，**系统的麦克风指示灯全程不亮** | 系统界面显示正在接通后失败，**麦克风指示灯不亮** |
| 14 | 同上，但主叫用户号不在本机好友里 | 响铃，名字显示「Bat Talk 来电」；点接听后同第 13 项 | 同左 |
| 14b | 同第 13 项，但 `ttl` 填 0 或 `call_id` 填非十六进制 | 不响 | 上报后立刻结束，记录是否闪屏 |
| 15 | 勿扰或专注模式 | 按系统设置 | 不响，其他设备照常响 |
| 16 | 视频来电，锁屏接听 | 接通后摄像头是关的 | 同左 |
| 17 | 接通后挂断 | 通知消失，无残留 | 系统通话结束；电话应用的最近通话里没有这条；其他应用的音乐能恢复 |
| 18 | 重启手机后不解锁 | 不响（预期） | 记录是否有来电；解锁后应用数据完好（2.6） |
| 19 | 备选路径（把 `call_voip_enabled` 关掉再拨） | — | 一条时间敏感通知，长铃声；主叫挂断后被替换成未接来电 |
| 20 | 全屏意图权限关掉（设置里手动关） | 锁屏只有通知和铃声，仍能接 | — |
| 21 | 蓝牙耳机连接时来电 | 铃声走向记录下来 | 耳机可接听 |
| 22 | 拨出一通（验证 CallKit 接入没有弄坏主叫） | 不变 | 有声，系统显示通话中 |

---

### 9.4 写到这里仍然没有落实的依据

| 事项 | 现状 | 在哪里落实 |
|---|---|---|
| 中国区对 CallKit 的限制是否仍在执行、是否涉及 TestFlight | 只有 2018 年的报道和无官方回复的论坛帖 | 落实不了，按 11 节第 2 项由用户决定 |
| iOS 在后台被 VoIP 推送拉起时 Dart 是否运行、帧回调是否触发 | 推测 | T0a |
| CallKit 与 flutter_webrtc 音频会话的配合，`audio` 后台模式是否必需，接听动作可挂起多久 | 推测 | T0b |
| 来电样式通知不挂前台服务是否可行，铃声在进程冻结后是否继续 | 推测 | T0c |
| 现有 .p8 密钥能否发 `.voip` topic | 文档支持，未实发 | T0a 的第一条推送 |
| 时间敏感通知的权限键名；同折叠号替换后铃声是否立刻停 | 推测 | 9.3 第 19 项 |
| 强行停止、划掉最近任务后 FCM 是否还送达 | 推测 | 9.3 第 4 项 |
| 厂商通道的开通条件 | 来自云厂商的集成文档，不是厂商原文 | 不影响本批；二期若要接再查原文 |

---

## 10. 上线与对 1.10.0 的影响

顺序：

1. T0-tool、I1a、I1b 完成，出一个只含这两项的 TestFlight 包，做 T0a。结论回写本文。
2. 后端 B1 到 B5b 上线（迁移 024 是加列，不停机）。旧客户端收到的推送不变，唯一能感知的变化是响铃记录从 30 秒变成 45 秒（旧版主叫仍在 30 秒自己挂断）。可以早于客户端任意时间。**部署和执行迁移都要先得到用户确认。**
3. 客户端其余任务完成，T0b，走完 9.3。
4. 随客户端发版。

迁移 024 必须先于新后端执行，顺序反了设备接口和推送会报错。

**回滚只用开关**：`[push]` 段的 `call_voip_enabled`、`call_data_enabled` 改成 `false` 并重启，退回普通推送。不要退回旧的后端程序：旧程序不认识新加的两列，退出登录、改密码、换账号都不会清它们，再换回新程序时，已经退出的手机会重新响铃。确实退回过旧程序的，再上线新程序之前先执行：

```sql
UPDATE devices SET voip_token = '', call_push = 0;
```

客户端下次启动会重新上报。这条是写线上库，执行前要得到用户确认。

必须随首版的（否则上线后会成为包袱）：

- 后端的全部改动。尤其是能力上报的两列和按能力选推送：有了它，以后任何版本的客户端都能单独开关。
- 响铃 45 秒：这是两端都要认的数字。

建议随 1.10.0 首版、但可以顺延到 1.10.x 的：

- 安卓整条路径。它不改现有前台流程，只多了一种推送的处理和一个原生界面。
- iOS 的 CallKit 路径，**条件是 T0a、T0b 都通过**。它改了音频会话的归属，连主动拨出都受影响，没在真机上走完第 22 项不要发。
- iOS 备选推送（长铃声、时间敏感）成本很低，无论 CallKit 是否赶上都随首版。

可后补：8.4 列的全部。

1.10.0 首版若不含本批客户端代码：后端照常先上；该版本表现与现在相同（后台只有一条普通通知）。

---

## 11. 需要用户决定或去做的事

决定（都给了推荐，回复「按推荐」即可）：

| # | 问题 | 推荐 | 另一个选项及后果 |
|---|---|---|---|
| 1 | 只有好友能让对方后台响铃吗 | **是** | 否：任何知道用户号的人都能让你的手机响 45 秒，每分钟最多 6 次；屏蔽是唯一的止损办法 |
| 2 | iOS 是否对地区为中国大陆的设备禁用 CallKit | **现在不禁用**，上中国区商店前再打开开关 | 现在就禁用：合规上最稳，但地区设为中国大陆的 iPhone（估计是多数用户）只能得到「30 秒铃声的通知」，不能锁屏接听 |
| 3 | 没有 Google 服务的安卓手机 | **本批不做**，设置里如实提示；之后单独立项做「后台保持连接」开关 | 现在就做常驻连接：多一个常驻通知、耗电、国产系统仍需用户手动放行，工作量约为本批安卓部分的一倍。接厂商通道：要企业主体去五家后台申请并上架，本方案不建议 |
| 4 | 响铃 45 秒 | **是** | 60 秒：容错更大，但没人接时主叫多等 15 秒；30 秒：推送慢加冷启动时经常来不及 |
| 5 | 安卓锁屏接听要先解锁 | **是** | 不用解锁：要把主界面设成可在锁屏上显示，并在离开通话页时强制回到锁屏，做不严就会漏出聊天内容 |
| 6 | 是否随 1.10.0 首版 | **是，按第 10 节的条件** | 顺延：1.10.0 的后台来电体验与现在相同 |

要用户亲自做的：

1. 在 Apple 开发者后台给 App ID 开「Time Sensitive Notifications」（约一分钟）。
2. 运行 T0-tool 发探针推送（密钥在用户手里，子代理不读）。
3. 出 TestFlight 包两次（T0a 一次，完整版一次），并在两台真机上走 9.3。
4. 确认后端部署和迁移 024。

已按「能简单就简单」直接定下、不再询问的：自己写原生不引入插件；不接 Telecom；响铃阶段不用前台服务；系统通话记录不写入；来电界面不显示语音还是视频；安卓铃声用系统默认；iOS 所有来电走系统界面。
