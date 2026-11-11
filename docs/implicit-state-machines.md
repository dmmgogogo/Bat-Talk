# 隐式状态机盘点

- 盘点日期：2026-11-10，基于提交 `b1b9be3`。只读盘点，没有改任何代码。
- 「隐式状态机」指：逻辑上在几个状态之间按规则转移，但代码里没有显式的状态枚举和集中的转移函数，而是靠多个 bool、可空字段、字符串比较、计数器、Redis 键拼出来。
- 单列门槛（满足任一条）：状态不少于 3 个；或有 2 个以上标志位且存在不该出现的组合；或同一状态字段在 2 处以上被写。
- 路径写法：后端相对 `backend/`，前端相对 `frontend/lib/`。

## 证据分档

| 标记 | 含义 |
|---|---|
| 【实测】 | 本地跑过探针。目前只有 E1 里「解析函数接受口算题令牌」这一步 |
| 【主会话核对】 | 主会话逐行读过对应代码，路径是读代码推出来的，**没有执行** |
| 【子代理·已抽查】 | 子代理报告，主会话核对过其中的关键行 |
| 【子代理·未复核】 | 子代理报告，主会话没有复核，动手前要先重读 |

## 一、安全问题（不用等重构，可以单独先修）

> **修复进度（2026-11-11）**：S1、S2、S3、S5 及 S4 服务端部分已修复，2026-11-11 部署上线（线上实测口算题令牌读资料返回 2201、建 WebSocket 连接返回 401）；S4 客户端部分需发新版 App 才生效。
> S4 的客户端守卫已加（要发新版 App 才生效）。后端的验证方式：单元和集成测试、逐处变异确认、改前与改后两个版本的本地实测对照。

### S1 口算题令牌可以当成「用户 0」的登录令牌（对应 E1）｜已修复，2026-11-11 已部署

- 修法：`ParseToken` 拒绝 `user_id <= 0`；口算题令牌改用从 `jwtSecret` 派生的专用密钥签发和校验。
- 改前版本本地实测：不登录取到口算题令牌，WS 握手返回 101，服务端日志记为「新连接: user=0」。改后同样的握手返回 401。
- 部署提示：部署前 5 分钟内取过题、还没提交的用户，需要重新取一次题。

- 口算题令牌、登录令牌、刷新令牌都用 HS256 和同一把密钥签发，声明里没有种类字段：`utils/math_challenge.go:62-78`、`utils/jwt_util.go:59-96`。
- `ParseToken`（`utils/jwt_util.go:104-122`）接受口算题令牌，`user_id` 解析为 0。【实测】探针输出 `RESULT=ACCEPTED user_id=0`，对照的正常令牌解析为 42。
- `ValidateTokenFully`（`controllers/api/token_validator.go:45-49`）查不到用户 0 的 `token_version` 时「保守放行」。【主会话核对】
- WS 握手不拦用户 0：`controllers/api/websocket_controller.go:55-78`。【主会话核对】
- `POST /api/v1/auth/math-challenge` 免登录，只按手机号限流（`controllers/api/auth_controller.go:85`），换个号就是新桶。
- 后果（读代码推出，未执行）：未登录的人可以建一条长连接（只在握手时验令牌，5 分钟过期不影响已建立的连接），然后向任意用户发来电推送和来电信令（`services/websocket/hub.go:364-384`）、发消息触发「新消息」推送并塞离线队列（`hub.go:321-336`）、发 `call_hangup` 挂断别人正在进行的通话（见 S4）。
- HTTP 侧大部分接口有 `userID == 0` 拦截，子代理统计有 4 个设备接口没有：`controllers/api/device_controller.go:51、113、139、168`。【子代理·未复核】
- 修法方向：拒绝 `user_id <= 0`；口算题令牌换派生密钥或加受众字段；`token_version` 查不到行时拒绝。**兼容约束**：线上已有的 30 天和 180 天令牌都没有种类字段，不能改成「强制要求 typ」。

### S2 被屏蔽的人可以自己把屏蔽抹掉（对应 D1）｜已修复，2026-11-11 已部署

- 修法：发请求、接受、拒绝、删除这四处更新对方那一行时，都不再改写对方的屏蔽行；对方已屏蔽我时不能再发好友请求。
- 取消屏蔽只对「当前是屏蔽」生效，并从对方那一行还原屏蔽前的关系；拿不准（对方也屏蔽着我、或对方已删除）时还原成已删除。
  **代价**：互相屏蔽的好友都取消屏蔽后，需要重新加一次好友。
- 接受、拒绝、删除改成了事务，并且只改仍是待确认的行，并发的重复操作不会互相覆盖。

- `DeleteFriend`（`models/social/friendship.go:229-254`）和 `RejectFriendRequest`（`:197-226`）没有任何前置状态校验，并且把**对方那一行**也一起覆盖成 `deleted` / `rejected`。
- 路径：B 屏蔽 A → A 调删除好友或拒绝请求（`friend_id=B`）→ B→A 那一行从 `blocked` 变成 `deleted` → `IsBlocked(B, A)` 为假 → A 又能给 B 发消息。
- 控制器层没有补校验：`controllers/api/friend_controller.go:206-282`。【主会话核对】

### S3 屏蔽不拦通话；发消息不要求是好友（对应 D1、B1）｜通话部分已修复，2026-11-11 已部署

- 修法：接收方已屏蔽发起方时，`call_offer` 不转发、不暂存、不推送，发起方收到忙线。
- **没改**：「发消息不要求是好友」保持原样，等你确认是不是有意设计。
- **没改**：其余通话信令（挂断、忙线、拒接）仍不看屏蔽，见 S4。

- 通话信令处理 `hub.go:364-447` 没有 `IsBlocked` 检查，前端来电处理 `services/call_service.dart:234-277` 也没有。被屏蔽的人仍能让对方响铃并收到来电推送。
- 发消息只查「对方有没有屏蔽我」（`controllers/api/message_controller.go:55`、`hub.go:288`），不查是不是好友。`IsFriend` 只在查询接口里用（`friend_controller.go:565`）。是否有意如此请确认。【主会话核对】

### S4 通话信令不校验对端和 call_id（对应 B1）｜已修复，服务端 2026-11-11 已部署、客户端待发版

- 服务端（2026-11-11 已部署）：暂存来电现在只能由它的发起方取消。
- 客户端（待发新版 App）：`call_service.dart` 加了信令守卫，除来电 offer 外的通话信令必须来自当前通话的对端、
  且 `call_id` 不冲突才处理；没有发送方的只放行服务端会发的忙线和振铃；来电必须有发送方；
  忙线和拒接只在呼出阶段有效，接通后再到的不会结束通话。
- 顺带修了 B1 的问题 1（拨出后立刻挂断的幽灵通话）：准备期间已挂断就不再发 offer，并释放这期间新建的连接和麦克风。
  接听一侧（`answerCall`）没有动。
- **没验证**：两台设备的真实通话在本机验不了，只有纯函数的单元测试和静态检查；`_handleWsMessage` 里调用守卫的那几行没有测试覆盖。
- **残留**：服务端自己发的忙线不带 `call_id`，上一通残留的忙线仍可能打断一通还在响铃中的新呼叫（已接通的不受影响）。
  要彻底解决需要服务端在忙线和振铃里带上 `call_id`。

- `_handleRemoteHangup`（`services/call_service.dart:483-495`）、`_handleBusy`（`:505-519`）、`_handleRejected`（`:521-529`）收到就结束当前通话，不看是谁发的；`call_id` 只发不比（`:212`、`:244`）。
- 后端对通话信令纯转发（`services/websocket/client.go:123-128`）。任何登录用户（加上 S1 则是任何人）给你发一条 `call_hangup`，你正在进行的通话就会被挂断。【主会话核对】

### S5 「拒绝好友请求」可被用来向任意用户发推送（对应 D1）｜已修复，2026-11-11 已部署

- 修法：拒绝要求「对方发给我、且仍是待确认」；发请求、接受、拒绝只在真的发生状态变化时才通知对方，重复调用不再重复通知；对方已屏蔽我时不通知对方。

- `friend_controller.go:206-248`：不校验是否存在待处理请求，直接给 `friend_id` 发「好友拒绝」的 WS 通知和推送。【主会话核对】

## 二、清单

共 63 项：高 14、中 23、低 25、已接受设计 1。另有 12 组残留（第三节）。

### A 连接与同步

#### A1 前端 WS 连接生命周期｜风险：中｜【主会话核对】
- 位置：`services/websocket_service.dart:113-127`（`_channel`、`_streamSub`、`_pingTimer`、`_reconnectTimer`、`_isConnected`、`_shouldReconnect`、`_connecting`、`_connectGen`、`_hasConnectedBefore`、`_reconnectAttempts`、`_lastPongAt`）。
- 实际状态：未连接、续期中、握手中、已连接、等待重连、已主动断开。
- 问题：`_shouldReconnect` 在 `disconnect()` 置假（`:293`），只在连接成功时恢复（`:268`），为假时不排重连（`:443`）。登出或 401 被动登出后再登录，第一次握手失败就不会自动重连，要等回前台（`ui/screens/home/home_screen.dart:169`）或进聊天页（`ui/screens/chat/chat_screen.dart:178`）。
- 问题：未连接时 `_send` 静默丢弃（`:365-369`），挂断信令可能发不出去。
- 这个文件已修过 6 次，现在靠代次号 `_connectGen` 自愈，能工作但读起来很费力。

#### A2 后端连接表与 Client 生命周期｜风险：中｜【主会话核对】
- 位置：`services/websocket/hub.go:23`（连接表）、`services/websocket/client.go:31`（`closed`）。
- 实际状态：待注册、在表里且活着、已关闭但还在表里、已移除。
- 四条移除路径做的事不一样：正常注销 `hub.go:209-225`；踢最旧设备 `:228-249`（直接删条目，不走注销）；改密码踢下线 `:659-671`；超时清理 `:747-771`。
- 「已关闭但还在表里」期间 `IsUserOnline` 仍为真（`:746` 注释自述）。这个文件已修过 7 次。

#### A3 当前活跃会话标记（全局）｜风险：高｜【子代理·已抽查】
- 位置：`WebSocketService` 上的 `activeContactId`、`activeConversationId`、`activeGroupId`。写：`ui/screens/chat/chat_screen.dart:124-130、147-150`，`ui/screens/groups/group_chat_screen.dart:87-92、498-500`。读：`ui/screens/home/home_screen.dart:330、440、452`。
- 问题：进入时无条件写、离开时无条件置空，不比较是不是自己设的值。新会话发第一条消息后换页（`chat_screen.dart:661`），新页先设标记、旧页销毁时又清空；点推送叠页后返回同理。之后人停在聊天页里，新消息却照样计未读并播提示音。

#### A4 回前台补拉节流｜风险：中｜【子代理·未复核】
- 位置：`chat_screen.dart:100-101、175-186`，`home_screen.dart:227-228、161-176`，逻辑抄了两份；群聊页没有生命周期监听。
- 问题：两处都先等 `connect()`，握手没有超时，挂住期间之后的回前台全部跳过。

#### A5 离线消息队列｜风险：中｜【子代理·未复核】
- 位置：`services/websocket/offline_queue.go:43-50、61、94`（Redis 列表，键 7 天过期）。
- 问题：弹出是「先读全部、再删键」两步，中间入队的会被一起删；没有长度上限，每次入队都续期；设过期时间的错误被忽略。

#### A6 好友在线状态合并｜风险：低｜【子代理·未复核】
- 位置：`providers/friend_provider.dart:53-97`。规则已集中在 `FriendPresenceMerger`，乱序有序号保护。残留：快照没有服务端时刻，最长错 5 分钟（`:115` 定时对齐兜底）。

#### A7 私聊消息同步｜风险：中｜【主会话核对】
- 位置：`providers/message_provider.dart:146-149`（`_syncing`、`_reloadPending`）、`:187-230`。
- 问题：增量同步只拉一批 50 条、不续拉（`:202-207`），群聊已经改成循环续拉（`providers/group_provider.dart:324-341`）。离线期间单个会话超过 50 条时，要等下一次触发才补齐。
- 问题：游标取「列表里第一条 id 小于 1e12 的」（`:194-201`），群聊已改成取最大 id。用 id 的量级区分「WS 临时消息」和「服务端消息」，是一个编码在数值范围里的隐式状态。

#### A8 群消息同步｜风险：低｜【主会话核对】
- 位置：`providers/group_provider.dart:167、297-369`。负 id 表示本地占位通知。已按批续拉、按最大 id 取游标。

### B 通话

#### B1 通话服务状态｜风险：高｜【主会话核对】
- 位置：`services/call_service.dart:71-87、279`。`CallState` 是枚举，但旁边还有 `_peerConnection`、`_localStream`、`_remoteUserId`、`_pendingOffer`、`_wasConnected`、`_isOutgoing`、两个计时器。
- 问题 1（幽灵通话）：`makeCall`（`:156-229`）和 `answerCall`（`:282-342`）在每个 await 之后都不复核状态。拨出后、取 TURN 凭证期间点挂断：`:204` 仍用入参发出 offer，本端状态已是空闲但连接对象和麦克风留着；对方接听后停在「通话中」，没人应答。
- 问题 2：入站信令不校验来源和 `call_id`，见 S4。
- 问题 3：响铃超时（`:873-876`）先调 `hangup()` 再调 `_endCall(timeout)`，第二次被 `:885-892` 忽略，所以超时永远显示成「挂断」。
- 问题 4：接通后传输失败不结束通话（`:628-631`、`:647-650`）。对方杀进程时，本端一直停在「通话中」。
- 问题 5：发出 answer 后立刻置为已接通（`:334`），不等 ICE 连通。
- 问题 6：`_endCall` 用 4 个字段判断「有没有通话」（`:885-888`），说明状态枚举和资源本来就可能不一致。

#### B2 后端暂存来电｜风险：中｜【主会话核对】
- 位置：`services/websocket/hub.go:38-39、406-443、450-515`（按被叫 id 存一个来电加一个 30 秒计时器）。
- 问题：一个被叫只有一个槽，第二个来电顶掉第一个（`:411-414`），第一个主叫收不到任何通知。
- 问题：挂断时取消暂存来电不比对主叫（`:440-442`、`:476-485`），别人的挂断也能取消。

#### B3 通话页本地状态副本｜风险：高｜【子代理·已抽查】
- 位置：`ui/screens/call/call_screen.dart:42-53`。
- 问题：扬声器图标从一开始就是反的：页面初值关（`:44`），服务在拨出和接听时置开（`call_service.dart:167、287`），之后两边各自取反（`:430-431`）。
- 问题：取到音频流之前点静音，界面显示已静音，麦克风其实开着（`call_service.dart:374-377、189-190`）。【子代理·未复核】
- 问题：通话中按返回，页面没有拦截，通话继续但没有任何界面；此时再给别人打电话，新页显示「准备中」，点挂断挂掉的是原来那通（`call_service.dart:157-160`）。【子代理·未复核】

#### B4 来电弹窗｜风险：中｜【子代理·未复核】
- 位置：`ui/screens/call/incoming_call_overlay.dart:27、173、73-142`。两个标志分在两个类里，接听后还有三层延迟回调。接听后对方取消时通话页照样打开。

#### B5 铃声播放器｜风险：低｜【子代理·未复核】
- `services/ringtone_service.dart:21-32`。连续两次播放会丢掉第一个播放器的引用。

#### B6 通话诊断上传器｜风险：低｜【子代理·未复核】
- `services/call_diagnostics_service.dart:32-35、182-192`。遇到 404 永久停用后，下一条记录又重建定时器。

### C 消息与聊天页

#### C1 私聊消息已读状态｜风险：中｜【主会话核对】
- 位置：`models/message/message.go:52`（`read_at`）。实际只有未读、已读两态。
- 设计上的四态（待发、已发、已送达、已读）只剩空壳，见残留 R1。
- 两条「标已读」路径副作用不同：`MarkConversationRead`（`controllers/api/message_controller.go:523-621`）会通知发送方；`PUT /messages/status`（`:480-515`）不通知。`:483` 的 SQL 里 `read_at` 被赋值两次。

#### C2 文字与贴纸发送状态｜风险：高｜【子代理·已抽查】
- 位置：`chat_screen.dart:91、330-373`，`group_chat_screen.dart:69、516-552`。只有 `_isSending`，没有「发送失败」状态，也没有重发。
- 问题：私聊发送成功后清空整个输入框（`chat_screen.dart:363`），等待期间新打的字被吃掉；群聊相反，先清空、失败时把旧文本写回（`group_chat_screen.dart:518、549`），盖掉新打的字。
- 问题：`chat_screen.dart:373` 的 `setState` 不判页面是否还在。

#### C3 录音（面板加服务）｜风险：高｜【子代理·已抽查】
- 位置：`ui/screens/chat/widgets/voice_recorder_button.dart:40-43、60、66-100`，`services/audio_service.dart:38、67-111、157`。
- 问题：点麦克风后、录音真正启动前（几十到几百毫秒）点取消或离开页面：服务的标志还是假，取消直接返回；随后录音真的开始，面板在 await 之后不判是否已销毁就订阅时长（`:78-83`），第 60 秒自动发出一条语音。
- 问题：点发送后立刻点取消，两个回调都会触发。

#### C4 输入区模式与上传标志｜风险：中｜【子代理·未复核】
- 位置：`chat_screen.dart:92-96`，`group_chat_screen.dart:70-75`。录音面板和表情面板可以同时出现；图片、文件、语音三路上传共用一个 `_isUploading`。

#### C5 语音播放（服务加气泡）｜风险：中｜【子代理·未复核】
- 位置：`services/audio_service.dart:43、229、300-310`，`ui/screens/chat/widgets/voice_message_bubble.dart:42-58`。加载中再点另一条，前一条气泡一直显示播放中。

#### C6 加密图片加载｜风险：中｜【子代理·未复核】
- 位置：`ui/screens/chat/widgets/encrypted_image.dart:43-48、61-76、162、199`。旧请求不取消也没有代次号；群聊列表项没有 key，连发图片时新图可能显示破图。

#### C7 私聊置顶消息条｜风险：高｜【子代理·未复核】
- 位置：`chat_screen.dart:102-103、1035-1079`（内存一份，本地存储一份明文副本）。
- 问题：对方「为所有人删除」时如果聊天页关着，置顶条仍显示被删内容。

#### C8 群未读数（三份来源）｜风险：高｜【子代理·未复核】
- 位置：`home_screen.dart:226、336-339`，`ui/screens/groups/groups_screen.dart:177-179`，`group_chat_screen.dart:94-95`。
- 问题：列表行显示「接口数加 WS 累加数」，刷新列表不清 WS 累加数，会重复计数；底栏徽章只用 WS 累加数，冷启动后和列表不一致。

#### C9 好友请求红点｜风险：中｜【子代理·未复核】
- 位置：`home_screen.dart:219、223、244、274、571`。一个计数器混了接口快照、收到请求加一、被拒加一三种来源。

#### C10 私聊「会话是否已建」｜风险：中｜【子代理·未复核】
- 位置：`chat_screen.dart:64、689、661、712`。会话列表正在刷新时进聊天页，会被当成「无会话」，显示空白页。

#### C11 「加载弹窗在导航栈顶」假设｜风险：高｜【子代理·已抽查】
- 位置：`utils/dialogs.dart:17-36`，调用 18 处；来电弹窗压栈在 `incoming_call_overlay.dart:88`。
- 问题：加载弹窗关不掉（点外面和返回键都无效），关闭全靠调用方之后 `Navigator.pop`。加载期间来电或点推送，新路由压在上面，操作完成时弹掉的是来电弹窗或新页面，加载弹窗永久留在屏幕上，只能杀进程。

#### C12 会话置顶与归档本地状态｜风险：中｜【主会话核对】
- 位置：`ui/screens/home/conversations_tab.dart:38-45、74-75、100-104`，`ui/screens/home/archived_conversations_screen.dart:35-48`。
- 问题：键 `pinned_conversations`、`archived_conversations` 不带用户 id，登出时也不清（`services/auth_service.dart:399-405`）。同一台设备换账号，两个账号之间的那条私聊会沿用上一个账号的置顶和归档。
- 问题：读盘失败后静默不保存（`conversations_tab.dart:100`），归档照样提示成功。【子代理·未复核】

#### C13–C20（低）｜【子代理·未复核】
- C13 文件下载标志：`chat_screen.dart:94`、`group_chat_screen.dart:73`。全页共用一个标志。
- C14 群消息单条展示状态：`group_chat_screen.dart:1483-1672`。由系统通知、已撤回、类型整数、密钥状态、解密结果拼出。
- C15 首页私聊未读副本：`home_screen.dart:51、586、603`。
- C16 会话行左滑开合：`conversations_tab.dart:48、1520-1559`。
- C17 表情面板本地状态：`ui/screens/chat/widgets/expression_panel.dart:38-58`。进程级静态缓存不带用户 id。
- C18 连点解锁调试入口：`ui/widgets/debug_tap_to_reveal.dart:58-95`。
- C19 赞助徽章动画：`ui/screens/profile/profile_screen.dart:1855-1883、1966-1988`，两份。
- C20 补丁重启提示：`home_screen.dart:48、190-215`。

### D 好友与群

#### D1 好友关系｜风险：高｜【主会话核对】
- 位置：`models/social/friendship.go:20-24、32-33`。每对用户两行，各有 `status`（待确认、已接受、已拒绝、已屏蔽、已删除）和 `initiator_id`。转移函数在 `:53-308`。
- 拒绝、删除无前置校验且覆盖对方那一行，见 S2、S5。
- 屏蔽（`:257-274`）只更新已有的行。两人之间没有任何关系行时，更新 0 行并返回成功，等于没屏蔽。
- 取消屏蔽（`:291-308`）无条件置为已接受，不看之前是什么状态。只要有过任何关系行，调一次取消屏蔽就能把自己这一侧变成「好友」。
- 接受（`:162-185`）把双方都置为已接受，会盖掉对方已设的屏蔽；两次更新不在事务里。
- 根因：屏蔽和「好友关系进展」是两个正交的维度，却挤在同一个 `status` 字段里。
- 前端：未知值和空串一律当成待确认（`models/friend_model.dart:55-56、98-100`）。【子代理·未复核】

#### D2 群成员角色｜风险：中｜【主会话核对】
- 位置：`models/social/group.go:18-20、29（owner_id）、48（role）`。「谁是群主」有两份来源。
- 改角色（`controllers/api/group_controller.go:1042-1078`、`group.go:520-537`）不校验角色取值：群主可以设出第二个群主，可以把自己改成普通成员（之后没有人是群主），也可以写入任意字符串。没有转让群主的接口。
- 禁言（`group_controller.go:1089-1128`）不看目标角色，管理员可以禁言群主；时长不校验。
- 移除成员（`:901-911`）只保护群主，管理员可以移除其他管理员。

#### D3 群成员禁言｜风险：低｜【主会话核对】
- 后端：`group.go:540-591`，发消息时检查（`group_controller.go:1217`）。前端：`models/group_model.dart:179-180` 在解析那一刻算定，到期后仍显示禁言。

#### D4 群存续（解散、退群、被移出）｜风险：中｜【子代理·未复核】
- 位置：`group_chat_screen.dart:74、383-393、344-378`。被解散时弹掉的是栈顶页面；被移出群后输入框照常可用。

#### D5 群密钥加载｜风险：中｜【子代理·未复核】
- 位置：`group_chat_screen.dart:76-80、118-158`。五个入口无重入保护；每次收到密钥分发通知都整屏闪占位。

#### D6 建群、邀请、处理好友请求的多步流程｜风险：中｜【子代理·未复核】
- 位置：`ui/screens/groups/create_group_screen.dart:157-210`，`ui/screens/groups/invite_friends_screen.dart:192-256`，`ui/screens/friends/friends_screen.dart:1337-1399`。
- 建群时密钥保存失败只打日志，用户看到「创建成功」；邀请时人已进群但密钥分发失败，报「邀请失败」。

#### D7–D9（低）｜【子代理·未复核】
- D7 好友请求行展示分支：`friends_screen.dart:551-552、660-724`。
- D8 好友页子标签跳转意图：`friends_screen.dart:41-99`、`providers/friend_provider.dart:19-33`。
- D9 加好友弹窗：`friends_screen.dart:1511-1530`。

### E 账号、登录、密钥、支付

#### E1 令牌有效性与种类｜风险：高｜【实测】加【主会话核对】
- 位置：`utils/jwt_util.go:51-122`，`utils/math_challenge.go:62-78`，`utils/token_blacklist.go`，`controllers/api/token_validator.go:32-55`，`models/auth/user.go:895-914`。
- 有效性五态：有效、自然过期、已登出（黑名单）、版本作废、依赖出错时放行。种类三种（登录、刷新、口算题）没有标记，见 S1。
- 其它：Redis 故障时已登出的令牌复活；刷新令牌可以直接当登录令牌用；改密码或注销后旧令牌最多再有效 60 秒。这三条代码注释里自己写了。【子代理·未复核】

#### E2 前端登录态与续期｜风险：中｜【子代理·已抽查】
- 位置：`services/api_service.dart:28、166-171、293、309-330`，`services/auth_service.dart:333-415`。
- 「是否已登录」有三种口径。两条登出路径清理范围不同：主动登出清本地存储、消息缓存、推送状态并通知后端；401 被动登出只删 4 个键。
- 续期请求因网络失败会被当成续期被拒，用户被强制登出。【子代理·未复核】

#### E3 当前用户编号缓存｜风险：高｜【子代理·已抽查】
- 位置：`providers/auth_provider.dart:17-19`。首次读取后缓存在根容器里，全工程没有任何失效调用。
- 问题：不杀进程换账号后，聊天页仍按上一个账号判断左右气泡，本地新消息的发送者也写成上一个账号（`chat_screen.dart:353、1789`）。

#### E4 用户账号生命周期｜风险：中｜【子代理·未复核】
- 位置：`models/auth/user.go:38-51、404-451`。按编号查用户不过滤已注销。
- 问题：注销不断开已建立的长连接（`controllers/api/auth_controller.go:1011-1020`）；设置密码接口不查是否已注销（`:587-606`）。

#### E5 账号密码过渡期｜已接受设计｜【主会话核对】
- 位置：`auth_controller.go:254-267、410-418`。两个配置开关乘以「账号有无密码」。无密码老账号凭手机号加口算题就能登录，是 `docs/password-auth-spec.md:227-270` 写明长期保留的设计。

#### E6 设备行与推送 token 归属｜风险：高（有前提）｜【子代理·未复核】
- 位置：`models/auth/user.go:59-71、620-670、742-753、793-861`，`controllers/api/device_controller.go:161-177`。
- 问题：停用设备只按用户和平台定位。同一账号在两台同平台手机上登录时，旧手机登出会把新手机的推送停掉。产品不支持多设备的话降为中。
- 问题：推送失败不让 token 失效。

#### E7 密钥上传三步流程｜风险：高｜【子代理·已抽查】
- 位置：`services/signal_protocol_service.dart:84-104、774`，`main.dart:457-467`，`controllers/api/key_controller.go:218-227、313-331`。
- 问题：本地先落盘密钥对，再上传公钥。上传失败只打日志，之后每次冷启动看到本地有密钥对就跳过上传，要重新登录才恢复。期间别人拿不到公钥或拿到旧公钥。

#### E8 会话密钥缓存与加密服务初始化｜风险：中｜【子代理·未复核】
- 位置：`services/signal_protocol_service.dart:52-55、675-703`。对方换公钥时没有失效信号。

#### E9 登录与注册页流程｜风险：中｜【子代理·未复核】
- 位置：`ui/screens/auth/login_screen.dart:96-105、127-166、532-545、871-884`。7 个标志位；取题期间切换登录和注册，会拿着另一个场景的题。

#### E11 内购购买流｜风险：高｜【子代理·已抽查】
- 位置：`services/support_service.dart:102-104、188-203、213-226`。
- 问题：验单失败后 `finally` 里照样完成交易（`:218-225`），付了钱没入账且无法补单。可能是为避免「买过一次再也买不了」做的取舍，需要你确认意图。
- 问题：付款面板停留超过 30 秒后再确认，交易悬空。【子代理·未复核】

#### E20 推送 token 上报｜风险：中｜【主会话核对，只看了字段和登出段】
- 位置：`services/auth_service.dart:39-60、102-139、334-346、413`。6 个字段加一个会话计数器，没有做转移分析。

#### E10、E12–E19（低）
- E10 设密码页：`ui/screens/auth/set_password_screen.dart:30-36`。【子代理·未复核】
- E12 用户资料与待处理请求加载：`providers/user_provider.dart:15-46`。【子代理·未复核】
- E13 推送通道选择：`services/push/manager.go:306-319`、`models/auth/user.go:758-771`。【子代理·未复核】
- E14 内存限流窗口：`services/ratelimit/limiter.go:38-55`。进程内存，重启清零。【子代理·未复核】
- E15 口算题令牌本身：`utils/math_challenge.go:85-103`。无状态，5 分钟内可重复用。【主会话核对】
- E16 补丁提示状态：`services/patch_update_service.dart:99-124`。【子代理·未复核】
- E17 强制升级判定：`services/update_service.dart:78-83`。【子代理·未复核】
- E18 应用启动与升级提示：`main.dart:410-415、479、553`。【主会话核对，只看了字段】
- E19 推送点击待处理载荷重试：`main.dart:37-39、88-110`。【主会话核对，只看了字段】

## 三、残留（字段或代码还在，但已经不构成活的状态机）

- R1 消息四态设计的空壳：`message_delivery_status` 表只删不写（`models/message/message.go:63-74、340、403`）；接口返回的 `status` 恒为 `sent`（`message_controller.go:153`）；上报「已送达」是空操作（`:476-479`）；模型层 `UpdateMessageStatus`（`message.go:284`）无调用；前端 `updateMessageStatus`、`sendReadReceipt`、`deliveredAt` 无调用；WS 的 ack 状态前端只打日志（`websocket_service.dart:388-390`）。
- R2 `conversations.is_pinned`、`is_muted`：只有声明（`message.go:28-29`）。置顶和归档实际存在前端本地。
- R3 `group_members.is_banned`：到处按 `false` 过滤，但没有任何地方把它置为真。
- R4 `users.is_active`、`password_set_at`：只写不读。
- R5 sessions 表、`/sessions/*` 接口、前端 `SessionService`：没有调用方。
- R6 `prekeys.is_used`、`signed_prekeys.rotated_at`、`identity_keys.is_active` 和 `deleted_at`，以及 `models/key/key.go` 里 13 个没有调用链的函数。
- R7 `sms_codes.is_used`、`used_at`。
- R8 `ReportStatus`：声明三个值，只写 `pending`。
- R9 通话：`CallState.ended` 从不赋给状态字段，只出现在事件里；`CallEndReason.timeout` 不可达；断连计时器里对「已接通」的判断不可达（`call_service.dart:635、655`）。
- R10 12 个零引用的后端错误码；前端识别的 2202、2203 后端从不下发。
- R11 `valid` 标签：只有 `device_controller.go:30、92` 两处走校验，其余接口用的 `ParseJson`（`controllers/api/base.go:133-139`）只做反序列化，标签形同注释。
- R12 没有调用方的前端入口：`getChatLatestMessageId`、`getGroupLatestMessageId`、`isLoggedInProvider`、`checkFriendStatus`、`getKeyStatus`、`saveKeysLocally`、`getLocalKeys`。

## 四、这一轮没有动、需要你决定的事

- **发消息、打电话都不要求是好友**（S3）。现在任何登录用户都能给任何人发消息和来电，只有屏蔽能挡。是否有意如此？
- **屏蔽方自己删除好友，屏蔽会一起消失**。A 屏蔽骚扰者 B 之后把 B 从列表里删掉，B 立刻又能给 A 发消息、打电话。
- **没有关系行的陌生人无法被屏蔽**。屏蔽只更新已有的行，两人之间没有任何好友记录时，接口返回成功但什么都没发生；而聊天页里是可以对陌生人点屏蔽的。
- **正在输入、已读回执、群邀请没有屏蔽检查**。
- 以上几条的根因相同：屏蔽和好友关系挤在同一个 `status` 字段里。彻底的做法是把屏蔽拆成独立的列或表，这要改表结构，需要先和你对齐。

## 五、建议的处理顺序

1. **S1 口算题令牌**。线上、免登录可达，改动小。
2. **D1 好友关系**。后端加一张转移表（当前状态、动作、操作人决定下一个状态），屏蔽从 `status` 里拆出去单独存。一并解决 S2、S3、S5。
3. **B1–B4 通话**。合成一个显式状态机：每次转移都带对端和 `call_id` 守卫，await 之后按代次复核（WS 服务里 `_connectGen` 的做法可以照搬），页面只读服务状态、不留副本。一并解决 S4。
4. **C11 导航栈**。弹窗持有自己的路由引用，只关自己。
5. **小修**：E3 用户编号缓存、E7 密钥上传失败重试、A1 重连开关、C3 录音取消。

## 六、覆盖说明

- 主会话完整读过：`services/websocket/hub.go`、`client.go`、`types.go`（前 60 行）；前端 `websocket_service.dart`、`call_service.dart`；`models/social/friendship.go`（50–418 行）。
- 主会话只读了片段或只扫了关键词：`controllers/api/auth_controller.go`（读了注册、登录、设密码、口算题四个接口，其余没读）、`message_controller.go`（发送、历史、已读三段）、`group_controller.go`（改角色、禁言、退群、移除四段；入群、邀请、解散、密钥分发没读）、`models/social/group.go`（成员相关约 150 行）、`friend_controller.go`（200–362 行）、`call_controller.go`（没读）、前端 `message_service.dart` 和 `group_service.dart`（只扫关键词）、`main.dart`（启动和推送点击两段）、`auth_service.dart`（285–420 行）。
- 界面层由子代理盘点：`ui/screens/` 和 `ui/widgets/` 共 31 个文件。其中 4 个文件整读，16 个读了全部状态相关方法、布局段只扫关键词，其余只扫关键词。
- 长尾服务和后端由子代理盘点：前端 16 个 service、3 个 provider、5 个 model 完整读过；后端 `key.go`、`key_controller.go`、`user.go`、推送、限流、令牌相关文件完整读过。
- 没看：所有测试文件、数据库迁移文件（所以各表有没有唯一约束不清楚）、`conf/app.conf` 的其它内容、`*.g.dart`、`ui/theme/`、`ui/i18n/`。
- 没做完：两端消息类型的逐值对照；群成员接口实际返回的结构。
- 「没找到」的东西（多选、回复引用、转发、消息重发、会话静音）是按关键词搜索无命中得出的，没有逐行确认。
