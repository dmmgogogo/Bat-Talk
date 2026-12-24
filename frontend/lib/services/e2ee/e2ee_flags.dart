// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 端到端加密的切换开关（docs/e2ee-hardening-implementation.md 1.4「切换」、1.5）。
///
/// 都是编译期常量，不由服务器控制，从 1.10.0 起都为 true；两个必须一起改。
library;

/// 是否发送 v3 格式。同时控制私聊、群聊和群密钥包裹。
/// 接收端始终能读 v3。
const bool kSendV3 = true;

/// 是否发送密文通话信令。为 true 时同时拒绝明文信令。
const bool kSendEncryptedCall = true;
