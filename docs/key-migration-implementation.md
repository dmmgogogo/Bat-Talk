# 换机密钥迁移：实现计划（2026-11-11）

产品形态以 [`key-migration-spec.md`](./key-migration-spec.md)、[ADR 0001](./adr/0001-migration-is-a-copy-not-a-handover.md)、[ADR 0002](./adr/0002-gate-identity-key-generation-behind-a-migration-prompt.md) 为准：离线单二维码 + PIN，原样搬同一把身份密钥对和本机全部群密钥，零后端改动，旧机迁出后不自动擦除。本文只写「怎么落地」。spec 里的行号已经漂移，以本文核对过的现状为准。

## 1. 现状（2026-11-11 核对代码）

- **新机登录会生成新钥并覆盖服务器公钥**：登录成功后无条件调 `initializePostLoginServices`，再跳 `/home`（`login_screen.dart:253`）。它调 `initializeKeys`，本地无钥就生成并上传（`auth_service.dart:277-303`、`signal_protocol_service.dart:84-98, 746-785`）。冷启动同理（`main.dart:449-463`）。后端按 (user_id, device_id) 直接 UPDATE（`key_controller.go:51-95`），device_id 恒为 `default-device`（`app_config.dart:105`）。
- **解密路径也会隐式生成新钥**：`_getOrCreateKeyPair` 另有 4 个调用点在 ECDH 和解密路径上（`signal_protocol_service.dart` :493/:537/:580/:635），首页的解密和拉群钥会触发（`home_screen.dart:350/481/541`）。只挡 `initializeKeys` 不够。
- **存储**：`${env}_u${uid}_local_keypair`、`group_key_$gid`、`group_keys_$gid`，JSON + base64，Hive 明文（`signal_protocol_service.dart:351-383`、`main.dart:248`）。登出不清 keysBox（`auth_service.dart:402`）。PreKey 私钥只写不读，不进载荷。
- **依赖**：已有 `cryptography` 2.9.0（自带 Argon2id、AES-GCM）、`pointycastle`、`flutter_secure_storage`；没有二维码生成和扫码包。
- **群主的群密钥只在本机**：建群和补发都跳过群主自己（`group_chat_screen.dart` 补发里 `id == ownerId` 直接 continue），服务器上没有群主的包裹。普通成员的群密钥在服务器上有包裹，公钥不变时新机进群会自动拉回（`group_chat_screen.dart` `_loadGroupKey`）。所以二维码里真正不可替代的是「自己是群主的群」。
- **群密钥按多版本列表存**（`group_keys_$gid`），载荷按列表带全部版本。
- **多手机同时在线现状不可行**：登录不作废旧 token；WS 按 userID→deviceID 存，同 deviceID 新连接关掉旧连接（`hub.go:126-141`），客户端会自动重连，两台互相顶替（待实测）；`devices` 按 (user_id, device_type) 定位（`user.go:612-615`），推送只到最后上报的那台。

## 2. 已定事项（2026-11-11 用户「按推荐」）

1. **群数超限**：一张码最多带 `kMaxGroupsInQr` 个群（先定 40，S0 实测后调整）。超出时**先带自己是群主的群**（服务器上没有包裹，丢了就永久丢失），剩余名额按最近活跃。旧机列出未带上的群，并注明普通成员的群新机进群后会从服务器自动拉回；群主的群装不下时明确提示会丢失。用户确认后才出码。不分帧。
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
- 新机已有本地钥：同指纹只合并群密钥。不同指纹说明新机已生成并上传过新钥，服务器当前指纹就是新钥，导入必然撞上「指纹不符则拒绝」——2026-11-11 用户定：**拒绝并说明**，不重传旧公钥。提示用户：新手机已生成过新密钥，旧手机上的密钥无法再迁入，旧群消息无法在新手机恢复。新版登录闸门上线后不会再出现这种情况。
- 导入中途失败或被杀：按备份回滚，`migration_pending` 标记保留，重启回询问页。
