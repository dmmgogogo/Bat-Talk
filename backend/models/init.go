// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package models

// 导入所有子模块以注册 ORM 模型
import (
	_ "secure-chat/models/admin"
	_ "secure-chat/models/auth"
	_ "secure-chat/models/call"
	_ "secure-chat/models/key"
	_ "secure-chat/models/message"
)
