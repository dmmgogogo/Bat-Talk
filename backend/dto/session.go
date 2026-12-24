// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package dto

// ============= 创建会话（建立 Session）=============

// CreateSessionReq 创建会话请求（X3DH 密钥协商）
type CreateSessionReq struct {
	ContactUserID   int64  `json:"contact_user_id" valid:"Required;Min(1)"`
	ContactDeviceID string `json:"contact_device_id" valid:"Required"`
	SessionData     string `json:"session_data" valid:"Required"` // Base64 编码的 Session 初始状态
}

// CreateSessionResp 创建会话响应
type CreateSessionResp struct {
	ConversationID int64  `json:"conversation_id"`
	SessionID      int64  `json:"session_id"`
	Message        string `json:"message"`
}

// ============= 获取会话状态 =============

// GetSessionReq 获取会话请求
type GetSessionReq struct {
	ContactUserID   int64  `json:"contact_user_id" valid:"Required;Min(1)"`
	ContactDeviceID string `json:"contact_device_id"` // 可选
}

// SessionInfo 会话信息
type SessionInfo struct {
	SessionID       int64  `json:"session_id"`
	ConversationID  int64  `json:"conversation_id"`
	ContactUserID   int64  `json:"contact_user_id"`
	ContactDeviceID string `json:"contact_device_id"`
	SessionData     string `json:"session_data,omitempty"` // Base64 编码的会话数据
	IsActive        bool   `json:"is_active"`
	CreatedAt       int64  `json:"created_at"`
	UpdatedAt       int64  `json:"updated_at"`
}

// GetSessionResp 获取会话响应
type GetSessionResp struct {
	Session *SessionInfo `json:"session"`
	Exists  bool         `json:"exists"`
}

// ============= 更新会话状态 =============

// UpdateSessionReq 更新会话请求
type UpdateSessionReq struct {
	SessionID   int64  `json:"session_id" valid:"Required;Min(1)"`
	SessionData string `json:"session_data" valid:"Required"` // Base64 编码的更新后 Session 状态
}

// UpdateSessionResp 更新会话响应
type UpdateSessionResp struct {
	Success bool   `json:"success"`
	Message string `json:"message"`
}

// ============= 删除会话 =============

// DeleteSessionReq 删除会话请求
type DeleteSessionReq struct {
	ContactUserID   int64  `json:"contact_user_id" valid:"Required;Min(1)"`
	ContactDeviceID string `json:"contact_device_id"`
}

// DeleteSessionResp 删除会话响应
type DeleteSessionResp struct {
	Success bool   `json:"success"`
	Message string `json:"message"`
}
