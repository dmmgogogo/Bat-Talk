# 群密钥「换机 / 重装恢复」方案设计文档

> ⚠️ **本文的“方案设计”部分（§3 起）已于 2026-07-25 被 [`key-migration-spec.md`](./key-migration-spec.md) 取代。**
> 变化：**Phase 0 服务器自动补发已废弃**（“丢机不迁移=永久失访”是有意设计，自动补发会违背意图）；迁移传输由“服务器中转 + SAS / 双二维码”改为**离线单二维码 + PIN**（owner 明确取向：简单 + 零后端，已知并接受偷拍→离线爆破的残留风险）。
> **本文 §1「现状（带 file:line）」与 §2「根因链条」仍然有效**，作为背景/根因参考保留；具体要实现的方案请以 `key-migration-spec.md` 为准。

> 项目：private-chat-app（后端 module 名 `secure-chat`，Go + Beego v2 + MySQL；前端 Flutter + Hive）
> 状态：**方案设计（§3 起已被取代，见上）**
> 结论依据标注约定：`[代码引用]` = 直接读源码得出；`[推测]` = 基于代码的设计推断；`[文档]` = 密码学/规范/标准依据。

---

## 0. TL;DR

- **根因**已由代码坐实：换机 / 重装 → 本地 Hive 清空 → 身份 X25519 **私钥丢失** → 客户端生成全新密钥对并覆盖上传公钥 → 服务器上「用旧公钥 ECDH 包裹」的群密钥密文对新私钥再也解不开；而群密钥包裹**没有指纹机制**（不同于单聊 v2 消息的 sfp/rfp），新设备连"该用哪把历史私钥"都无从判断，且**旧私钥已不可恢复**，故本地无解。 `[代码引用]`
- 补发判据 `GetMembersWithoutKey` 用「表里有没有行」判断"有没有钥"，换机成员的旧密文行仍在 → 永远不进补发名单 → 永不重发。 `[代码引用]`
- 群主更彻底：群主的群密钥**只存在自己设备**，服务端无任何记录（创建时本地生成、补发时被显式排除），换机后既拉不到、也没人给他重包。 `[代码引用]`
- **未实现任何群密钥轮换**：`generateGroupKey` 只在建群时调用一次，版本恒为 1。→ 这意味着"重新包裹一次"就能恢复**全部历史**，而不只是新消息。这是分期决策的关键。 `[代码引用]`
- **方案分两层**：
  1. **Phase 0 小修（服务端为主，无需换机迁移）**：给 `group_encrypted_keys` 增加"这行是包给哪个公钥指纹的"，让补发判据按"当前公钥是否有可解密文"重判 → 换机成员自动重新进补发名单，任一在线持钥人自动为其用**新公钥**重包 → 恢复当前版本群密钥（在本项目无轮换前提下=恢复全部历史）。**仍受限于"需要另一名持钥成员在线"** 这一 E2E 固有代价。
  2. **Phase 1 完整迁移（旧设备在）**：旧设备把「身份私钥 + 所有群 AES-256 群密钥（含所有版本）」打包，经**配对握手 + 服务器中转端到端密文 blob**（或本地直传）交给新设备导入。迁移后新设备**在密码学上就是旧设备**，不依赖任何其他成员在线，且能覆盖群主。

---

## 1. 现状小结（带 file:line）

### 1.1 身份密钥的生成与存储（前端）

- 身份密钥对 = X25519，私钥只存本地 Hive、永不上传：`frontend/lib/services/signal_protocol_service.dart:722`（`_getOrCreateKeyPair`）。存储键 `${env}_u${userId}_local_keypair`，`{publicKey, privateKey}` base64。 `[代码引用]`
- Hive box 名与固定 deviceId：`frontend/lib/config/app_config.dart:94`（`keysBox='keys'`）、`:95`（`sessionsBox='sessions'`）、`:101`（`defaultDeviceId='default-device'`，**所有安装共用同一 deviceId**）。 `[代码引用]`
- 启动时判断本地有无密钥对：`frontend/lib/main.dart:362-377`，`keysBox.get('${envPrefix}_u${userId}_local_keypair')` 为 null（=重装/换机）才 `initializeKeys` 生成新对并上传公钥。 `[代码引用]`
- 登录/注册后台初始化同理：`frontend/lib/services/auth_service.dart:180-208`。 `[代码引用]`

### 1.2 单聊已有的"指纹回退"机制（群密钥没接）

- 加密消息 v2 在密文里嵌入双方公钥指纹 `sfp`/`rfp`：`signal_protocol_service.dart:113-144`。 `[代码引用]`
- 解密时按指纹反查对方**历史公钥**：`signal_protocol_service.dart:200-246`、`_performECDHByFingerprint:554-583`。 `[代码引用]`
- 后端指纹回退查询（先当前表、再历史表）：`backend/models/key/key.go:402-428`（`GetIdentityKeyByFingerprint`）、归档 `ArchiveIdentityKey:431-466`。上传身份密钥变更时归档旧公钥：`backend/controllers/api/key_controller.go:80-95`。 `[代码引用]`
- **关键限制**：指纹回退恢复的是**对方的历史公钥**（对方私钥不变，我方私钥不变时才能重算 ECDH）。换机场景下丢的是**我方自己的私钥**，ECDH 需要我方私钥参与，指纹回退在原理上救不了。 `[推测]`

### 1.3 群密钥的生成 / 包裹 / 解包（前端）

- 生成随机 AES-256 群密钥（借 X25519 私钥字节当 32 字节随机数）：`signal_protocol_service.dart:251-255`。 `[代码引用]`
- 为成员用 ECDH 会话密钥包裹群密钥，**产物只有 `{iv, ciphertext}`，无任何指纹/版本内嵌**：`signal_protocol_service.dart:259-284`（`encryptGroupKeyForMember`）。 `[代码引用]`
- 解包：`decryptGroupKey:288-305`，`_getOrCreateSessionKey(distributorUserId)` → `_performECDH` 取分发者**当前**公钥 → `ECDH(我方私钥, 分发者公钥)` → AES-GCM 解密（`_doDecrypt:816-824`，失败即抛）。 `[代码引用]`
- 本地群密钥按版本存全量、当前版本单存：`saveGroupKey:351-383`、`getGroupKey:386-397`、`getAllGroupKeys:400-414`、`getGroupKeyVersion:417-425`。换机后这些本地数据全部丢失。 `[代码引用]`
- 建群时生成 v1 群密钥、仅存本地、**不分发给自己**：`frontend/lib/ui/screens/groups/create_group_screen.dart:232-237`。 `[代码引用]`

### 1.4 群密钥分发 / 拉取 / 补发（前后端）

- 前端补发（持钥人打开群聊触发一次）：`frontend/lib/ui/screens/groups/group_chat_screen.dart:162-209`（`_backfillMissingMemberKeys`）。**显式排除自己与群主**（`:184` `id == myId || id == ownerId` → continue）。 `[代码引用]`
- 拉取并解包群密钥：`group_chat_screen.dart:110-154`（`_loadGroupKey`）、`home_screen.dart:408-428`（`_tryFetchGroupKey`）。 `[代码引用]`
- 前端服务封装：`frontend/lib/services/group_service.dart:558`（`distributeGroupKey`）、`:588`（`fetchGroupKey`）、`:613`（`getGroupKeyStatus`）。 `[代码引用]`
- 后端表模型 `GroupEncryptedKey`：`backend/models/social/group.go:60-74`（列：`group_id, user_id, encrypted_key, distributor_user_id, key_version, created_at`；**无接收方公钥指纹列**）。 `[代码引用]`
- 存/取/版本：`SaveGroupEncryptedKey:626-667`、`GetGroupEncryptedKey:669-688`（`OrderBy(-key_version)` 只取最新版）、`GetGroupKeyVersion:691-700`。 `[代码引用]`
- 分发/拉取/状态接口：`backend/controllers/api/group_controller.go:1509`（`DistributeGroupKey`）、`:1572`（`FetchGroupKey`，只返回单条最新）、`:1614`（`GetGroupKeyStatus`）。 `[代码引用]`
- 请求 DTO：`backend/dto/social.go:146-165`（`DistributeGroupKeyReq{GroupID, KeyVersion, Keys[]{UserID, EncryptedKey}}`）。 `[代码引用]`
- 路由：`backend/routers/router.go:123-125`（`/groups/distribute-key`、`/fetch-key`、`/key-status`）、`:34-42`（`/keys/*`）。 `[代码引用]`
- WS 通知类型 `group_key_distributed`：`backend/services/websocket/types.go:27`。 `[代码引用]`

### 1.5 补发判据缺陷 `GetMembersWithoutKey`

`backend/models/social/group.go:711-751`： `[代码引用]`

```go
// currentVersion = MAX(key_version)
// 返回 group_members 中 user_id NOT IN (group_encrypted_keys 里 key_version=currentVersion 的 user_id)
SELECT gm.user_id FROM group_members gm
WHERE gm.group_id = ? AND gm.is_banned = false
AND gm.user_id NOT IN (
    SELECT gek.user_id FROM group_encrypted_keys gek
    WHERE gek.group_id = ? AND gek.key_version = ?
)
```

判据是"**该成员在当前版本有没有一行记录**"。换机成员的旧密文行仍在当前版本里 → 被判定为"已有钥" → 永远不进补发名单。即使进了，重包也会用其**新公钥**（`getPreKeyBundle` 返回换机后的新公钥），故重包后新设备能解——问题只在"判据认不出它需要重包"。 `[代码引用]`+`[推测]`

### 1.6 无群密钥轮换（决定"能恢复多少历史"）

全仓检索：`generateGroupKey` 仅建群时调用一次、`keyVersion` 硬编码为 1（`create_group_screen.dart:235-237`）；`distributeGroupKey` 的所有调用都用**本地当前版本**（补发/新成员分发均取 `getGroupKeyVersion`），**没有任何地方 version+1 或重新生成群密钥**。成员退群/被踢时后端注释写"用于触发密钥轮换"（`group_controller.go:623,960`），但客户端只是刷新成员列表 + 插系统通知，**并未实现轮换**。 `[代码引用]`

推论：本项目当前每个群实际只有**一把**群密钥（v1）。因此"给换机成员重新包裹一次"= 恢复**全部群历史**（不只是新消息）。这让 Phase 0 小修的价值远高于"只救新消息"的补丁。 `[推测]`

---

## 2. 根因链条（把已确认根因坐实到代码）

```mermaid
flowchart TD
    A["换机 / 重装 App"] --> B["本地 Hive 全清<br/>local_keypair 丢失<br/>signal_protocol_service.dart:728"]
    B --> C["initializeKeys 生成全新 X25519 对<br/>signal_protocol_service.dart:745-760"]
    C --> D["上传新公钥（device_id 仍是 default-device）<br/>key_controller.go:80-95<br/>旧公钥归档进 identity_key_history"]
    D --> E["服务器 identity_keys 现在是新公钥<br/>群成员表 group_encrypted_keys 仍是<br/>ECDH(分发者私钥, 我方旧公钥) 包裹的密文"]
    E --> F["打开群聊 fetchGroupKey → decryptGroupKey<br/>ECDH(我方新私钥, 分发者当前公钥)<br/>≠ 旧会话密钥"]
    F --> G["AES-256-GCM 认证失败 → 抛异常<br/>signal_protocol_service.dart:303,816-824"]
    G --> H["群历史 + 新消息全部乱码"]
    E --> I["GetMembersWithoutKey：旧密文行仍在<br/>group.go:736-744 → 判定'已有钥'<br/>→ 永不补发"]
    I --> H
```

**为什么单聊能自愈、群聊不能**：单聊 v2 消息带 `sfp/rfp`，解密方丢的是"对方历史公钥"，可按指纹从服务器反查回来（对方公钥是公开可查的）；而群密钥解包依赖的是**我方自己的私钥**，换机后该私钥不可恢复，且群密钥密文里没有任何指纹标记，故本地无论如何都解不开——这正是 E2E 的固有代价，也是产品决策"只能靠旧设备迁移"的根据。 `[推测]`

**群主更彻底**：群主的群密钥仅在建群时本地生成（`create_group_screen.dart:232-237`），补发逻辑又把群主排除在外（`group_chat_screen.dart:184`），因此群主在 `group_encrypted_keys` **没有任何行**。换机后既 `fetchGroupKey` 拿不到（`has_key=false`），也没有任何机制给群主重包。 `[代码引用]`

---

## 3. 方案设计

设计目标（对齐产品决策）：
- E2E 不破：服务器永远只接触**密文**，明文私钥/群密钥绝不上服务器。
- 主恢复路径 = **旧设备 → 新设备**的密钥迁移；接受"旧设备不在 ⇒ 历史可能无法完整恢复"。
- 顺带修复补发判据缺陷，把"换机成员在有持钥人在线时可自动恢复"这条更省事的路也打通。

### 3.1 迁移到底要搬什么（Payload 定义）

新设备要"变回旧设备"，需要旧设备本地这些数据： `[代码引用]`（键名来自 §1.1/§1.3）

| 数据 | Hive 键 | 作用 |
|---|---|---|
| 身份 X25519 私钥 + 公钥 | `${env}_u${uid}_local_keypair` | **最关键**。带上它，新设备身份不变→所有 `group_encrypted_keys` 旧密文可解、单聊历史可解、无需任何重包 |
| 各群全部版本群密钥 | `${env}_u${uid}_group_keys_${gid}` | 直接持钥，覆盖旧版本 + 群主（服务端无行）+ 离线可用，belt-and-suspenders |
| （可选）registration_id / device_id | `u${uid}_registration_id` 等 | 保持一致，避免不必要的重协商 |

设计选择：**同时搬"身份私钥 + 全部群密钥"**。
- 只搬身份私钥理论上够（新设备可用它重新 `fetchGroupKey` 解包），但 `fetch-key` 每群只回**最新单版本**、且群主/无行的群拿不到 → 不够稳。
- 加搬群密钥全量后，新设备**完全不依赖服务器和其他成员在线**即可恢复所有历史，且天然覆盖群主。 `[推测]`

Payload 体积估算：身份私钥 32B + 每群每版本 32B。50 个群 × 1 版本 ≈ 1.6KB 纯密钥 + JSON/base64 元数据，量级几 KB~几十 KB。**超出二维码可靠承载**（二维码 v40 二进制上限 ~2953 字节、字母数字 ~4296 字符，手机屏对屏可靠扫描实际应控制在 ~1KB 内）。 `[文档]` 故二维码只当"配对信道"，真正的 blob 走中转/直传。

### 3.2 主流程：配对握手 + 服务器中转密文 blob（推荐）

核心思路：**新设备出示二维码（内含一枚临时公钥），旧设备扫码**，双方用临时 X25519 对做一次 ECDH 派生"传输密钥"，旧设备用它 AES-256-GCM 加密 blob 上传到服务器中转位；服务器只存密文，新设备取回解密导入。

```mermaid
sequenceDiagram
    participant N as 新设备(重装后)
    participant S as 服务器(中转,只存密文)
    participant O as 旧设备(持钥)

    N->>N: 生成临时对 (eN_priv, eN_pub)
    N->>S: 开一个迁移会话 → 返回 session_id
    N->>N: 屏幕显示二维码 { session_id, eN_pub }（~40字节，二维码轻松容纳）
    O->>N: 扫码读取 { session_id, eN_pub }
    O->>O: 生成临时对 (eO_priv, eO_pub)<br/>shared = X25519(eO_priv, eN_pub)<br/>transferKey = HKDF(shared, "BatTalk-Migration-v1")
    O->>O: blob = { identity_keypair, group_keys[all], meta }<br/>cipher = AES-256-GCM(transferKey, blob)
    O->>S: PUT { session_id, eO_pub, iv, cipher }
    N->>S: 轮询/长连 GET session_id
    S-->>N: { eO_pub, iv, cipher }
    N->>N: shared = X25519(eN_priv, eO_pub) → transferKey → 解密 blob
    N->>N: 校验 SAS（见 3.3）→ 导入 → 落 Hive
    N->>S: 通知服务器销毁该会话（一次性）
```

为什么这样能防中间人（即便中转服务器完全恶意）：`eN_pub` 是通过**二维码 / 摄像头带外信道**送达旧设备的，网络攻击者无法替换；blob 用 `HKDF(X25519(·, eN_pub))` 加密，攻击者在中转上只看到 `eO_pub, iv, cipher`，缺任一临时私钥都解不开。带外锚点 = 现场扫屏这一物理动作。 `[推测]` `[文档: X25519/HKDF/AES-GCM]`

中转会话要求（后端新增）：
- 新表 `key_migration_sessions`（或直接用 Redis，项目已有 Redis）：`session_id, initiator_user_id, e_pub_new, e_pub_old, iv, cipher, status, created_at`，**TTL 短（如 5 分钟）**、**一次性取用后即删**、`cipher` 大小上限（如 256KB）。
- 会话双方必须是**同一个登录用户**（同账号换机），服务端校验 `initiator_user_id == 当前登录 uid`，防止 A 把 blob 塞给 B。

### 3.3 防中间人：SAS 短认证串（叠加保险）

即便二维码带外已基本免疫 MITM，仍叠加一层用户可见校验，覆盖"二维码被转发/翻拍异地中继"的极端场景： `[文档]`

- 两端各自 `sas = base10(HKDF(shared, "BatTalk-Migration-SAS"))[:6]`（6 位数字）。
- 导入前双方屏幕都显示这 6 位，用户肉眼核对一致才点"确认导入"。不一致 = 中间人，终止。
- 这与 Signal/Matrix 的 SAS（Short Authentication String）同源：用带外人工比对短串来认证已建立的 ECDH 通道。 `[文档]`

配对码（无摄像头）降级形态：若不能扫码，可让旧设备显示一串**高熵配对码**由用户手输到新设备；但短的人类可输入码熵低，必须配 **PAKE（如 SPAKE2）** 才能抗离线猜解，复杂度显著上升。**建议主推二维码**（临时公钥走带外，天然免 PAKE），手输码作为后续可选增强。 `[推测]`

### 3.4 备选：本地网络直传（不经服务器）

同一套临时 ECDH + SAS 握手，但 blob 走**局域网直连**（mDNS/NSD 发现 + 本地 socket），密文（甚至明文，因链路已由 ECDH 加密）不落服务器。

| 维度 | 服务器中转（3.2） | 本地直传（3.4） |
|---|---|---|
| 服务器可见 | 仅密文 blob（短 TTL 即删） | 完全不可见 |
| 网络要求 | 双方能连服务器即可（可跨网） | 必须同一局域网 |
| iOS 复杂度 | 低 | 高（本地网络权限、NSD/Bonjour、后台限制） `[文档: Apple Local Network Privacy]` |
| 实现成本 | 低（复用现有 HTTP + Redis） | 高（新增发现/直连栈） |
| 断连恢复 | 中转天然支持异步取回 | 需双方同时在场 |

**建议**：Phase 1 先做**服务器中转**（成本低、跨网可用、E2E 已满足）；本地直传列为 Phase 2 可选增强，面向"完全不信任服务器"的用户。 `[推测]`

### 3.5 与现有机制的关系（迁移后要不要重传公钥 / 重包）

- **若迁移搬了身份私钥**（推荐）：新设备公钥 = 旧公钥，指纹不变。→ **无需**让其他持钥人对新公钥重包；所有 `group_encrypted_keys` 旧密文继续可解；单聊历史继续可解。新设备启动时 `main.dart:362-377` 检测到已导入的 `local_keypair` 存在 → **跳过生成新对**（现有逻辑天然兼容），`initializeKeys` 若被调用也只是把**同一把**公钥幂等重传（`UploadIdentityKey` 发现同指纹，`ArchiveIdentityKey` 因同指纹跳过）。 `[代码引用]`+`[推测]`
  - **实现注意**：导入必须在"生成新对"之前完成落盘，否则会先生成新对覆盖，再迁移就晚了。迁移入口应放在登录后、`initializeKeys` 前，或提供"我要从旧手机恢复"的显式入口先导入再继续。 `[推测]`
- **若只搬群密钥、不搬身份私钥**（不推荐）：新设备是新公钥 → 必须触发其他持钥人对新公钥重包（即走 Phase 0 判据），且单聊历史仍不可解 → 不完整。故不采纳。

### 3.6 补发判据改造 `GetMembersWithoutKey`：从"有行"改为"当前公钥有可解密文"

服务器无法直接测试"密文能否被某私钥解"（E2E），但可以用**公钥指纹**做确定性判据：给每行群密钥记录标注"它是包给哪个接收方公钥指纹的"，再和该成员**当前**身份公钥指纹比对。

改造点：
1. `group_encrypted_keys` 增列 `wrapped_for_fingerprint CHAR(16)`（接收方公钥指纹，前端包裹时已能从 `getPreKeyBundle` 拿到 `key_fingerprint`）。 `[代码引用: signal_protocol_service.dart:517-525]`
2. `DistributeGroupKeyReq.Keys` 增字段 `wrapped_for_fingerprint`（`dto/social.go:154-157`），`SaveGroupEncryptedKey`/前端 `encryptGroupKeyForMember` 一路带上。
3. `GetMembersWithoutKey` 改为：成员进入"缺钥名单"，当且仅当其**当前身份公钥指纹**在本群当前版本没有对应的 `wrapped_for_fingerprint` 行。SQL 关联 `group_members ⋈ identity_keys(当前指纹) ⋈ group_encrypted_keys`。

效果：换机成员上传新公钥后当前指纹变化 → 旧指纹的密文行不再匹配 → 自动重回缺钥名单 → 任一在线持钥人下次补发时用**新公钥**重包（`getPreKeyBundle` 已返回新公钥）→ 新设备可解。**全自动、无需用户操作、服务端确定性判据**。 `[推测]`

**残留依赖**：仍需"另一名持钥成员上线触发补发"。这是 E2E 无法回避的（服务器自己没有明文群密钥可重包）。故 Phase 0 覆盖"有人在线"的多数场景，Phase 1 迁移覆盖"没人在线 / 群主 / 要历史全量"的场景。

补充稳健项：客户端 `fetchGroupKey`→`decryptGroupKey` **解包失败**时（`group_chat_screen.dart:143` 现在只吞掉打日志），应主动上报一个"我的群密钥不可解，请重新分发"信号（可复用上条：解包失败即说明本地指纹与密文不符，触发一次自我重传公钥 + 让服务端把自己列回缺钥名单）。作为判据改造之外的兜底。 `[代码引用]`+`[推测]`

### 3.7 旧设备不在的降级路径

- **能自动恢复的情况**：只要群里**还有任一其他成员持有该群密钥并会上线**，Phase 0 改造会让其自动为换机成员重包 → 恢复当前版本群密钥（无轮换前提下=全部历史）。
- **无法恢复的情况**：旧设备已丢 **且** 没有任何其他成员持钥在线（极端：刚建群只有群主持钥、群主换机；或全员都换过机）→ 该(版本)群密钥对这些成员彻底丢失，历史无法解密。**按产品决策接受此代价**。
- **UI 要求**：群聊内对"当前不可解"要区分两态并给明确文案，不能只是空白/乱码（现状 `group_chat_screen.dart:143-152` 仅 `_groupKeyError=true`）： `[代码引用]`
  - "等待其他成员在线补发密钥…"（可恢复，缺钥名单里有我、群里有其他持钥人）。
  - "历史消息因更换设备无法解密。请用旧设备迁移，或联系群内成员。"（不可恢复态）。
  - 提供入口："从旧手机恢复"（进入 3.2 迁移）。

- **"退群重进"能否兜底？** 结论：**是当下（未改任何代码时）唯一的手动自救，但有损、且不解决群主/无持钥人场景**： `[代码引用]`+`[推测]`
  - 退群 `RemoveGroupMemberAndKey`（`group.go:407-426`）会删掉自己的 `group_encrypted_keys` 行；重进后无行 → 进缺钥名单 → 在线持钥人补发时用**新公钥**重包 → 拿到当前群密钥。因无轮换、群密钥不变，服务器留存的历史消息届时都可解。
  - **代价**：丢失群内角色（重进变普通成员）、已读状态清零、产生退群/入群系统通知（`group_controller.go:606-621` 等），噪音大；**仍然依赖有持钥人在线**（并不比 Phase 0 更强，只是无需改代码即可用）；**群主不能退群**（`group_controller.go:592-596`）故对群主无效。
  - 定位：文档化为"临时手动 workaround"，不作为正式功能；Phase 0 上线后应引导用户走自动补发而非退群重进。

### 3.8 群主恢复：建议放开"补发排除群主"

现状把群主排除在补发之外，理由注释是"给群主写记录会把密钥写上服务端，违反'密钥永不上服务器'"（`group_chat_screen.dart:156-171`）。 `[代码引用]`

分析：**给群主重包的密文，与给任何普通成员重包的密文，安全性完全一致**——都是 ECDH 包裹、服务器一样解不开。排除群主并不带来额外安全性，只是**剥夺了群主的自动恢复路径**。 `[推测]`

建议：Phase 2 放开该排除（群主也可被其他持钥成员重包），可覆盖"群主换机、但群里有其他成员持钥在线"的情况。真正无解的只剩"群主是唯一持钥人且换机" → 交给 Phase 1 迁移。需同步评估：群主身份在 `group_encrypted_keys` 出现记录，对现有"群主无行"隐含假设（如某些判空逻辑）是否有副作用。 `[推测]`

---

## 4. 前后端改动点拆解

### 4.1 Phase 0 —— 补发判据小修（不含迁移）

**后端** `[代码引用: 涉及文件]`
- DB 迁移：`group_encrypted_keys` 增列 `wrapped_for_fingerprint CHAR(16) NULL`（建 `database/migrations/` 脚本；注意存量行该列为 NULL 的兼容处理——NULL 视为"未知指纹"，可选择保守地当作"需重包"或"当作匹配当前"，建议**存量按需重包**以自愈历史坏行）。
- `models/social/group.go`：`GroupEncryptedKey` 加字段；`SaveGroupEncryptedKey`（:626）落该列；改写 `GetMembersWithoutKey`（:711）为"关联 identity_keys 当前指纹 + wrapped_for_fingerprint 比对"。
- `dto/social.go:154-157`：`GroupKeyDistribution` 增 `WrappedForFingerprint`。
- `controllers/api/group_controller.go:1509`：`DistributeGroupKey` 透传新字段。
- （可选）`FetchGroupKey`（:1572）在返回时附带该行 `wrapped_for_fingerprint`，供客户端自检。

**前端** `[代码引用: 涉及文件]`
- `signal_protocol_service.dart:259-284`：`encryptGroupKeyForMember` 顺带返回/记录接收方指纹（bundle 里已有 `key_fingerprint`，见 :523），供上层带入分发请求。
- `group_service.dart:558`：`distributeGroupKey` 请求体加 `wrapped_for_fingerprint`。
- `group_chat_screen.dart:110-154`：`_loadGroupKey` 解包失败时，触发一次"自我重传公钥 + 请求重分发"（兜底），并把 UI 错误态细化为 §3.7 两态文案。

**测试** `[文档: 项目 TESTING.md 要求端点实测]`
- 后端 `curl` 造"换机"数据：同 user 换公钥后 `key-status` / `key-status` 应把该成员列回 `members_without_key`。
- 前端两机（或模拟）走：A 持钥打开群聊 → B 换机重装 → B 打开群聊显示"等待补发" → A 在线自动重包 → B 恢复历史。

### 4.2 Phase 1 —— 完整换机迁移（服务器中转）

**后端**（新增，最小面）
- 中转会话：优先用 **Redis**（项目已封装 `std-library-slim/redis`，见 `.claude/CLAUDE.md` 技术栈）存 `session_id → {initiator_uid, e_pub_new, e_pub_old, iv, cipher, status}`，短 TTL、一次性。
- 新 Controller（如 `MigrationController`）+ 路由（`routers/router.go` 加 `/migration` 命名空间）：
  - `POST /migration/session`（新设备开会话，返回 session_id）。
  - `PUT /migration/session/:id`（旧设备上传 `{e_pub_old, iv, cipher}`）。
  - `GET /migration/session/:id`（新设备取回；取后置 consumed / 删除）。
  - `DELETE /migration/session/:id`（收尾销毁）。
  - 全部校验 `当前登录 uid == initiator_uid`；`cipher` 大小上限；限流。

**前端**（新增 UI + 迁移服务）
- 依赖：加 `qr_flutter`（生成二维码）+ `mobile_scanner` 或 `qr_code_scanner`（扫码）。当前 `pubspec.yaml` **无**二维码/扫码依赖（已核对）。 `[代码引用]`
- 新 `MigrationService`：临时 X25519 对、`shared→HKDF→transferKey`、blob 组装/解析、AES-256-GCM、SAS 计算（复用 `cryptography`/`encrypt` 现有库，见 `pubspec.yaml:16-20`）。 `[代码引用]`
- 两个界面：新机"从旧手机恢复"（显示二维码 + SAS + 等待）、旧机"迁移到新手机"（扫码 + SAS 确认 + 上传进度）。
- blob 打包：读 §3.1 各 Hive 键；导入端**先落盘身份对与群密钥再继续启动流程**（§3.5 注意）。
- 入口位置：登录后引导页/设置页加"从旧设备迁移"；确保在 `initializeKeys`（`auth_service.dart:200`、`main.dart:373`）生成新对**之前**可介入。 `[代码引用]`

**测试**
- 后端 `curl` 打通 session 四个端点 + 越权（换个 uid 取）应拒。
- 双机实测：旧机扫新机码 → SAS 一致 → 传输 → 新机恢复后可解全部群历史与单聊历史，且**断开其他所有成员**也能解（验证不依赖他人在线）。

### 4.3 Phase 2 —— 增强

- 放开补发排除群主（§3.8），评估副作用。
- 本地网络直传（§3.4）。
- （前瞻）真正的群密钥轮换 + 前向保密：目前无轮换意味着被踢成员仍能解未来消息（本次不修，但应记为已知安全债）。 `[推测]`

---

## 5. 工作量估计（粗量级，含联调与实测）

| 项 | 后端 | 前端 | 说明 |
|---|---|---|---|
| Phase 0 补发判据小修 | 1.5~2.5 人日 | 1.5~2.5 人日 | 含 DB 迁移、存量行兼容、双机实测 |
| Phase 1 迁移（服务器中转） | 2~3 人日 | 6~9 人日 | 前端二维码/扫码/握手/SAS/两界面为大头；新增依赖 |
| Phase 2 增强（群主放开 + 本地直传） | 1~2 人日 | 4~6 人日 | 本地直传 iOS 侧成本高 |

（人日为单人有效开发时间估算，`[推测]`；不含 UI 视觉打磨与多机型兼容长尾。）

---

## 6. 分期建议

```mermaid
flowchart LR
    P0["Phase 0 补发判据小修<br/>当前公钥有可解密文才算'有钥'<br/>+ 解包失败自愈 + UI 两态文案"] --> P1["Phase 1 换机迁移<br/>二维码配对 + SAS + 服务器中转密文 blob<br/>搬身份私钥 + 全部群密钥"]
    P1 --> P2["Phase 2 增强<br/>放开群主补发 + 本地直传<br/>（前瞻：群密钥轮换/前向保密）"]
```

- **先做 Phase 0**：改动小、纯自动、无需用户操作，且因本项目**无群密钥轮换**，重包一次即恢复**全部历史**——投入产出比最高，能立刻消化"有其他成员在线"的大多数换机投诉。但要如实告知其**残留依赖**（需持钥人在线、救不了群主、救不了全员换机）。
- **再做 Phase 1**：这才是产品决策拍板的"正解"——旧设备迁移，密码学上让新设备=旧设备，**不依赖任何他人在线、覆盖群主、恢复全部历史与单聊**。Phase 0 是它的补充而非替代。
- **Phase 2** 视反馈推进。

—— 全文结论均标注依据；`[代码引用]` 处可按 §1 的 file:line 复核，`[推测]` 为基于现状的设计判断，`[文档]` 为密码学/平台规范依据。
