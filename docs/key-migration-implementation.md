# 换机密钥迁移：实现计划（2026-11-11）

产品形态以 [`key-migration-spec.md`](./key-migration-spec.md)、[ADR 0001](./adr/0001-migration-is-a-copy-not-a-handover.md)、[ADR 0002](./adr/0002-gate-identity-key-generation-behind-a-migration-prompt.md) 为准：离线单二维码 + PIN，原样搬同一把身份密钥对和本机全部群密钥，零后端改动，旧机迁出后不自动擦除。本文只写「怎么落地」。spec 里的行号已经漂移，以本文核对过的现状为准。

## 1. 现状（2026-11-11 核对代码）

- **新机登录会生成新钥并覆盖服务器公钥**：登录成功后无条件调 `initializePostLoginServices`，再跳 `/home`（`login_screen.dart:253`）。它调 `initializeKeys`，本地无钥就生成并上传（`auth_service.dart:277-303`、`signal_protocol_service.dart:84-98, 746-785`）。冷启动同理（`main.dart:449-463`）。后端按 (user_id, device_id) 直接 UPDATE（`key_controller.go:51-95`），device_id 恒为 `default-device`（`app_config.dart:105`）。
- **解密路径也会隐式生成新钥**：`_getOrCreateKeyPair` 另有 4 个调用点在 ECDH 和解密路径上（`signal_protocol_service.dart` :493/:537/:580/:635），首页的解密和拉群钥会触发（`home_screen.dart:350/481/541`）。只挡 `initializeKeys` 不够。
- **存储**：`${env}_u${uid}_local_keypair`、`group_key_$gid`、`group_keys_$gid`，JSON + base64，Hive 明文（`signal_protocol_service.dart:351-383`、`main.dart:248`）。登出不清 keysBox（`auth_service.dart:402`）。PreKey 私钥只写不读，不进载荷。
- **依赖**：已有 `cryptography` 2.9.0（自带 Argon2id、AES-GCM）、`pointycastle`、`flutter_secure_storage`；没有二维码生成和扫码包。
- **群主的群密钥只在本机**：建群和补发都跳过群主自己（`group_chat_screen.dart` 补发里 `id == ownerId` 直接 continue），服务器上没有群主的包裹。普通成员的群密钥在服务器上有包裹，公钥不变时新机进群会尝试拉回（`group_chat_screen.dart` `_loadGroupKey`）。但包裹用**分发者的当前公钥**解（`signal_protocol_service.dart` `decryptGroupKey`），包裹不带指纹；分发者换过手机生成过新钥，旧包裹就解不开，而服务器只要当前版本有我的记录就不再补发（`group.go` `GetMembersWithoutKey`）。所以群主的群一定要带；普通成员的群「大概率能拉回、不保证」。
- **群密钥按多版本列表存**（`group_keys_$gid`），载荷按列表带全部版本。
- **多手机同时在线现状不可行**：登录不作废旧 token；WS 按 userID→deviceID 存，同 deviceID 新连接关掉旧连接（`hub.go:126-141`），客户端会自动重连，两台互相顶替（待实测）；`devices` 按 (user_id, device_type) 定位（`user.go:612-615`），推送只到最后上报的那台。

## 2. 已定事项（2026-11-11 用户「按推荐」）

1. **群数超限**：一张码最多带 `kMaxGroupsInQr` 个群（先定 40，S0 实测后调整）。超出时**先带自己是群主的群**（服务器上没有包裹，丢了就永久丢失），剩余名额按最近活跃。旧机列出未带上的群，注明普通成员的群新机进群后**通常**能从服务器拉回，但分发者换过手机的群可能拉不回；群主的群装不下时明确提示会丢失。是否装得下以 `fitsInSingleQr`（按编码后长度）判断，不只看群数。用户确认后才出码。不分帧。
2. **多手机同时在线**：本期不做。迁移是一次一台的旧→新复制；界面如实提示两台同时用会互相顶替、推送只到一台。
3. **Hive 落盘加密**：单独一期，不与迁移同批。
4. **「需要迁移」横幅**：随 S5 一起做——本机解不开群密钥包裹且属于「包给了别的身份钥」时，提示去旧手机迁移，或说明不可恢复。
5. **调试版「粘贴码文本」入口**：不加，只用真机验收。

## 3. 载荷格式 v1（二进制）

- 明文头：`magic "BT"(2) | version=1(1) | argon2 m(4) t(1) p(1) | salt(16) | nonce(12)`，整个头作为 AES-256-GCM 的 AAD。
- 密文体：`env(1) | uid(8) | 身份私钥(32) | 群数(2) | [gid varint | 版本数(1) | [groupKeyVersion(2) | key(32)]…]…`，后接 GCM tag(16)。公钥由私钥推导，不传。
- 编码：Base45（二维码字母数字模式）。固定约 90B，每群约 40B；40 群约 1.7KB。
- 密钥：Argon2id(PIN, salt, m, t, p) → 32 字节。参数写在头里，旧版本码也能解。PIN 位数为常量（默认 6）。

## 4. 步骤

| 步 | 内容 | 依赖 |
|---|---|---|
| S0 | 真机实测：Isolate 里 Argon2id 在 32/64MB 的耗时（目标 ≤3 秒）；屏对屏扫 v30/v40 码的成功率，定 N | 需要两台 iPhone |
| S1 | `lib/services/key_migration/migration_codec.dart`：载荷、Base45、Argon2id、GCM，纯函数 + 单测 | 无 |
| S2 | `_getOrCreateKeyPair` 拆成 `loadKeyPair()`（无钥抛 `NoIdentityKey`）和 `createAndUploadKeyPair()`；解密路径只用前者 | 无 |
| S3 | `exportKeys()` / `importKeys()`：内存校验 env/uid → 公钥指纹必须等于服务器当前指纹 → 备份 → 一次 putAll → 清缓存；失败还原 | S1、S2 |
| S4 | 登录闸门（ADR 0002）：登录（非注册）且本地无钥时写 `migration_pending_u$uid`，进询问页；冷启动见标记也回询问页；选「不迁移」才生成上传 | S2 |
| S5 | 界面：旧机「我的 → 迁移到新手机」（码 + 大字 PIN，60 秒有效，离页即清）；新机扫码 → 输 PIN（Isolate 解密）→ 导入 → 自检；「需要迁移」横幅；三语文案 | S3、S4 |
| S6 | 两台真机验收：迁移后 `identity_keys.key_fingerprint` 不变；其他成员全部离线时新机仍能解群和单聊历史；旧机显示「已迁出，建议删除」 | 全部 |

每步业务改动完成后跑 `/code-review`。每个测试要配一个能证明它有效的反例（把被测逻辑改回旧版，测试必须失败）。

## 5. 边界

- PIN 错：GCM 失败即提示，5 次后本次作废，需旧机重新出码。
- 过期：只能由旧机界面强制（离线码新机无法验证时效，已接受）。
- 账号或环境不符：拒绝，不落盘。
- 指纹与服务器不符：旧机的钥已不是服务器当前钥，拒绝并说明。
- 新机已有本地钥：同指纹只合并群密钥。不同指纹——2026-11-11 用户定：**拒绝并说明**，不重传旧公钥。注意不能只靠服务器指纹判断（审查找到两种反例：新钥上传失败、服务器仍是旧钥；或旧机重新登录把服务器改回旧钥），所以导入条件是两条同时成立：①载荷指纹 = 服务器当前指纹；②本机无钥，或本机指纹 = 载荷指纹。任一不满足就拒绝。提示用户：新手机已生成过新密钥，旧手机上的密钥无法再迁入，旧群消息无法在新手机恢复。新版登录闸门上线后不会再出现这种情况。
- 导入中途失败或被杀：按备份回滚，`migration_pending` 标记保留，重启回询问页。

## 6. S1/S2 代码审查留给后续步骤的结论（2026-11-11）

- **S3 导出要逐群过滤**：服务器和本机都不校验群密钥版本号范围和密钥长度，某个群不合规（版本号 >65535、密钥不是 32 字节、版本数 >255）时只跳过这个群并列入「未带上」，不能让整次出码失败。
- **S3 不得 destroy `loadKeyPair()` 的返回值**：那是服务内部缓存对象。需要私钥字节时复制一份，用完清零副本。
- **密钥写入要串行化**：`initializeKeys` 的「查有没有钥→生成→写入」中间隔着多次 await；S3 的 `importKeys` 加入后，两者必须互斥（同一把锁），写前再查一次。
- **上传失败要留标记**（既有问题）：`initializeKeys` 生成新钥后上传失败，现在既不回滚也不记录，之后冷启动见本机有钥就不再上传。S4 改闸门时一并处理：记 `identity_key_upload_pending`，冷启动见到就重传。
- **闸门收拢到一处**：「有没有钥」现在在 `main.dart` 用手拼的 Hive key 判断。S4 在服务层加只读的 `hasIdentityKey()`，`main.dart` 和 `auth_service.dart` 都只调它，生成新钥只能经过闸门批准的一个入口。
- **服务未初始化≠本机无钥**：release 包里服务没 `initialize` 时 `loadKeyPair` 会按 `prod_unull_` 查找并抛 `NoIdentityKeyException`。S5 的「需要迁移」提示不能只凭这个异常判断，要先确认服务已初始化、用户已登录。
- **注册瞬间的并发窗口**：登录/注册后 `initializeKeys` 与 WS、首页并行（`auth_service` 的 `Future.wait`），钥写盘前到达的解密、拉群钥会抛 `NoIdentityKeyException` 并静默放弃，之后不重试。S4 让「有钥」成为 WS 和首页开始工作的前提，或钥就绪后补拉一次。
- **错误提示多语言**：`NoIdentityKeyException`、`MigrationException` 的 `toString()` 不是给用户看的（混淆包里 `runtimeType` 会变成乱码），S5 界面按异常类型映射到 `app_text.dart` 的三语文案，不直接拼 `$e`。

## 7. S3 代码审查留给后续步骤的结论（2026-11-11）

- **导入接口已定**：`importPayload(p, currentUserId:, fetchServerFingerprint:)`，环境直接和编译期常量比，不再由调用方传。导入前先在锁外查本机钥，注定被拒（本机钥不同或损坏）时不去查服务器，避免白耗自己的一次性 PreKey。
- **被杀后要复验（S4）**：备份只在内存。`putAll` 接近原子，被杀后通常是全写或全没写；全写时自检被跳过。~~S4 冷启动见到待迁移标记且本机已有钥时，先查一次服务器指纹，相同才清标记。~~ S4 实现时改为不做远程复验，见第 8 节。
- **回滚会覆盖期间到达的群密钥（S5 评估）**：`putAll` 之后、自检之前如果 `saveGroupKey` 写入了新版本，回滚会把它冲掉。`saveGroupKey` 不在写入锁内。只在回滚路径发生，概率低；S5 导入时可以先暂停 WS，或把 `saveGroupKey` 也放进锁。
- **自检用的是当时的前缀（S5）**：导入写盘后、自检前切账号，会让一次成功的导入被回滚。不会写错账号。S5 在导入期间禁止登出。
- **拉取指纹的错误一律算「不可达」（S5）**：`catch (_)` 会把编程错误也映射成 `serverUnreachable`。S5 接线时只把网络/接口错误映射过去，其余直接抛。

## 8. S4 登录闸门落地情况与遗留（2026-11-11）

- **标记名**：`${env}_u${uid}_migration_pending`（待迁移）和 `${env}_u${uid}_identity_key_upload_pending`（新钥未上传），都在 keys box，按环境和账号隔离。
- **冷启动「有钥 + 待迁移」不做远程复验**（偏离第 7 节原计划）。理由：新生成的钥和上传标记一次写入（标记在前），所以本地就能分清两种来源——有上传标记是选「不迁移」后新生成的钥，重传即可；没有上传标记是迁移导入的钥，导入写盘前刚核对过服务器指纹。远程复验查不出群钥缺失，按方案 (a) 每查一次还要耗一个 PreKey。审查子代理认可这个判断。
- **生成新钥只有两个入口**：注册，和询问页选「不迁移」。`initializeKeys` 默认 `allowGenerate: false`，别处调用本机无钥时只抛 `NoIdentityKeyException`。
- **停在询问页时挡住的路径**：WS（冷启动阶段 2、登录后网络初始化）、推送跳转（`_open`）、设备注册与推送 token 上报（启动 5 秒兜底、原生 token 刷新回调）。询问页退出登录不停用设备。
- **S4 不能单独发版**：询问页的「从旧手机迁移」按钮要等 S5 接 `MigrationPromptScreen.onMigrate`，此前只有「不迁移」和退出登录两个出口。
- **遗留（Minor，未改）**：
  - 「不迁移」后上传失败，本次运行不再重试，要到下次冷启动或登录才重传；可以在 WS 重连成功时顺便补传。
  - 注册时钥没生成出来（极少见）：账号已建，留在登录页显示原始异常；之后登录会进询问页，新账号被问要不要迁移。
  - 冷启动进询问页再选「不迁移」时，启动用的那条通知点击会丢。
  - 界面层接线（`main.dart` 的 keyReady、`_open` 的闸、登录页等闸门结果、设备注册守卫）没有自动化测试，靠模拟器实测；上传成功后清上传标记也没有单测（要网络）。
- **模拟器实测（本地 docker 后端，开发环境）**：老用户有钥冷启动直接进首页、无上传；注册不弹询问，钥上传完才连 WS；卸载重装后登录停在询问页，期间 0 上传、0 WS、0 设备注册，服务器指纹不变；询问页被杀后冷启动仍回询问页；点「不迁移」后指纹才变；询问页退出登录只调 `/auth/logout`。
- **构建注意**：Xcode 27.2 的 `lipo -verify_arch` 一次给多个架构会报错，`flutter build ios --simulator` 因此失败；用 `flutter run -d <模拟器>` 只编当前架构可以绕过。
