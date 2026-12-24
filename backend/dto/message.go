// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package dto

// ============= 发送消息 =============

// SendMessageReq 发送消息请求
type SendMessageReq struct {
	RecipientUserID   int64  `json:"recipient_user_id" valid:"Required;Min(1)"`
	RecipientDeviceID string `json:"recipient_device_id"`                          // 可选，默认 default-device
	EncryptedContent  string `json:"encrypted_content" valid:"Required"`           // Base64 编码的密文
	MessageType       int    `json:"message_type" valid:"Required;Min(1);Max(10)"` // 1:文本 2:图片 3:视频 等
	IsPreKeyMessage   bool   `json:"is_prekey_message"`                            // 是否是 PreKey 消息（首次建立会话）
	ClientMsgID       string `json:"client_msg_id"`                                // 可选，32 位小写十六进制随机值；重发同一条时不变，服务端据此去重
}

// SendMessageResp 发送消息响应
type SendMessageResp struct {
	MessageID      int64  `json:"message_id"`
	MessageKey     string `json:"message_key"`     // 消息去重 key
	SentAt         int64  `json:"sent_at"`         // 发送时间戳
	Status         string `json:"status"`          // sent, delivered, read
	ConversationID int64  `json:"conversation_id"` // 会话 ID
}

// ============= 获取会话列表 =============

// ConversationListQuery 会话列表查询参数
type ConversationListQuery struct {
	PageQuery
	LastActiveAfter int64 `json:"last_active_after" form:"last_active_after"` // 筛选最后活跃时间
}

// ConversationItem 会话列表项
type ConversationItem struct {
	ConversationID     int64  `json:"conversation_id"`
	ContactUserID      int64  `json:"contact_user_id"`
	ContactUsername    string `json:"contact_username"`
	ContactDisplayName string `json:"contact_display_name"`
	ContactAvatar      string `json:"contact_avatar"`
	LastMessage        string `json:"last_message"`      // 最后一条消息（密文）
	LastMessageType    int    `json:"last_message_type"` // 最后消息类型 1=文本 2=图片 3=视频 4=文件 5=音频
	LastActiveAt       int64  `json:"last_active_at"`    // 最后活跃时间
	UnreadCount        int    `json:"unread_count"`      // 未读消息数

	// 最后一条消息的 id 和发送者，客户端用来核对预览是不是重放
	LastMessageID     int64 `json:"last_message_id"`
	LastMessageSender int64 `json:"last_message_sender_id"`
}

// ConversationListResp 会话列表响应
type ConversationListResp struct {
	Conversations []ConversationItem `json:"conversations"`
	Total         int                `json:"total"`
}

// ============= 获取消息历史 =============

// MessageHistoryQuery 消息历史查询参数
type MessageHistoryQuery struct {
	ConversationID  int64 `json:"conversation_id" form:"conversation_id" valid:"Required;Min(1)"`
	BeforeMessageID int64 `json:"before_message_id" form:"before_message_id"` // 分页：在此消息之前
	AfterMessageID  int64 `json:"after_message_id" form:"after_message_id"`   // 增量同步：在此消息之后
	Limit           int   `json:"limit" form:"limit" valid:"Min(1);Max(100)"` // 默认 20，最多 100
}

// MessageItem 消息项
type MessageItem struct {
	MessageID        int64  `json:"message_id"`
	MessageKey       string `json:"message_key"`
	SenderUserID     int64  `json:"sender_user_id"`
	SenderDeviceID   string `json:"sender_device_id"`
	EncryptedContent string `json:"encrypted_content"` // Base64 密文（客户端解密）
	MessageType      int    `json:"message_type"`
	IsPreKeyMessage  bool   `json:"is_prekey_message"`
	SentAt           int64  `json:"sent_at"`
	DeliveredAt      *int64 `json:"delivered_at,omitempty"`
	ReadAt           *int64 `json:"read_at,omitempty"`
}

// MessageHistoryResp 消息历史响应
type MessageHistoryResp struct {
	Messages []MessageItem `json:"messages"`
	HasMore  bool          `json:"has_more"` // 是否还有更多历史消息
	// 增量游标可以安全推进到的 id；本页最小 id 的消息创建不满 5 秒时不返回，客户端不动游标
	NextAfterID *int64 `json:"next_after_id,omitempty"`
}

// ============= 消息送达/已读 =============

// UpdateMessageStatusReq 更新消息状态请求
type UpdateMessageStatusReq struct {
	MessageIDs []int64 `json:"message_ids" valid:"Required"`               // 消息 ID 列表
	Status     string  `json:"status" valid:"Required;In(delivered,read)"` // delivered 或 read
}

// UpdateMessageStatusResp 更新消息状态响应
type UpdateMessageStatusResp struct {
	UpdatedCount int `json:"updated_count"`
}

// ============= 获取新消息 =============

// PullNewMessagesQuery 拉取新消息查询参数
type PullNewMessagesQuery struct {
	AfterMessageID int64 `json:"after_message_id" form:"after_message_id"`   // 拉取此消息 ID 之后的消息
	Limit          int   `json:"limit" form:"limit" valid:"Min(1);Max(100)"` // 默认 50
}

// PullNewMessagesResp 拉取新消息响应
type PullNewMessagesResp struct {
	Messages []MessageItem `json:"messages"`
	HasMore  bool          `json:"has_more"`
}
