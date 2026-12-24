// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"

	"secure-chat/pkg/dbase"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
	msg "secure-chat/models/message"
	"secure-chat/models/social"
	syncevent "secure-chat/models/sync"
	"secure-chat/services/push"
	"secure-chat/services/websocket"
	"secure-chat/utils"
)

// MessageController 消息管理控制器
type MessageController struct {
	BaseController
}

// clientMsgIDPattern 客户端给每条消息生成的随机值。只收小写：message_key 的唯一键不分大小写
var clientMsgIDPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)

// sentPrivateMessage 已经入库的一条私聊消息
type sentPrivateMessage struct {
	ID             int64     `orm:"column(id)"`
	ConversationID int64     `orm:"column(conversation_id)"`
	CreatedAt      time.Time `orm:"column(created_at)"`
}

// findSentMessage 按 message_key 找 senderUserID 自己发过的消息，没有返回 nil
func findSentMessage(messageKey string, senderUserID int64) (*sentPrivateMessage, error) {
	var row sentPrivateMessage
	err := dbase.Orm().Raw(`SELECT id, conversation_id, created_at FROM messages WHERE message_key = ? AND from_user_id = ? LIMIT 1`,
		messageKey, senderUserID).QueryRow(&row)
	if errors.Is(err, orm.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &row, nil
}

// SendMessage 发送消息
// @Title 发送消息
// @Description 发送加密消息给指定用户
// @Param body body dto.SendMessageReq true "请求参数"
// @Success 200 {object} dto.SendMessageResp "发送成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/messages/send [post]
func (c *MessageController) SendMessage() {
	var req dto.SendMessageReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	senderUserID := c.GetCurrentUserID()
	if senderUserID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	if req.ClientMsgID != "" && !clientMsgIDPattern.MatchString(req.ClientMsgID) {
		c.Error(conf.PARAMS_ERROR, "client_msg_id 格式错误")
		return
	}

	// 接收方已屏蔽发送方：拒绝发送，不入库、不推送
	if social.IsBlocked(req.RecipientUserID, senderUserID) {
		c.Error(conf.MESSAGE_SEND_FAILED, "对方已屏蔽你的消息")
		return
	}

	// 获取或原子创建会话：规范化用户对 + conversations 唯一索引 + INSERT ON DUPLICATE，
	// 并发首条消息也只会有一条会话，杜绝历史被拆分到两条会话。
	conversationID, err := msg.GetOrCreateConversation(senderUserID, req.RecipientUserID)
	if err != nil {
		logs.Error("[SendMessage]Failed to get/create conversation: %v", err)
		c.Error(conf.SERVER_ERROR, "创建会话失败")
		return
	}

	// 生成消息 key（用于去重和追踪）
	messageKey := fmt.Sprintf("%d-%d-%d", senderUserID, req.RecipientUserID, time.Now().UnixNano())

	// 客户端没收到响应、重发同一条：返回已经入库的那条，不再通知任何人。
	// key 里带发送者和接收者，别人用同样的 client_msg_id 碰不到这一条
	replyExisting := func() bool {
		if req.ClientMsgID == "" {
			return false
		}
		sent, err := findSentMessage(messageKey, senderUserID)
		if err != nil {
			logs.Error("[SendMessage]Failed to find sent message: %v", err)
		}
		if sent == nil {
			return false
		}
		c.Success(dto.SendMessageResp{
			MessageID:      sent.ID,
			MessageKey:     messageKey,
			SentAt:         sent.CreatedAt.Unix(),
			Status:         "sent",
			ConversationID: sent.ConversationID,
		})
		return true
	}
	if req.ClientMsgID != "" {
		messageKey = fmt.Sprintf("%d-%d-c-%s", senderUserID, req.RecipientUserID, req.ClientMsgID)
	}
	if replyExisting() {
		return
	}

	// 插入消息
	now := time.Now()
	result, err := dbase.Orm().Raw(
		`INSERT INTO messages (
			conversation_id, from_user_id, to_user_id,
			ciphertext, message_key, message_type,
			created_at, updated_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
		conversationID, senderUserID, req.RecipientUserID,
		req.EncryptedContent, messageKey, req.MessageType,
		now, now,
	).Exec()
	if err != nil {
		// 两次请求同时到，后一次撞唯一键
		if replyExisting() {
			return
		}
		logs.Error("[SendMessage]Failed to insert message: %v", err)
		c.Error(conf.MESSAGE_SEND_FAILED)
		return
	}
	messageID, err := result.LastInsertId()
	if err != nil {
		logs.Error("[SendMessage]Failed to get message ID: %v", err)
		c.Error(conf.MESSAGE_SEND_FAILED)
		return
	}

	// 更新会话的最后活跃时间（best-effort：消息已入库，时间戳更新失败不影响发送）
	updateConvQuery := `UPDATE conversations SET updated_at = ? WHERE id = ?`
	if _, err := dbase.Orm().Raw(updateConvQuery, time.Now(), conversationID).Exec(); err != nil {
		logs.Error("[SendMessage]Failed to update conversation updated_at: %v", err)
	}

	deviceID := c.requestDeviceID()

	// 通知发送者的其他设备来拉这条消息
	utils.SafeGo("SendMessage.selfSync", func() {
		notifySelfSync(senderUserID, deviceID, map[string]interface{}{
			"kind":            "private",
			"conversation_id": conversationID,
			"message_id":      messageID,
		})
	})

	// 通过 WebSocket 实时推送给接收方
	utils.SafeGo("SendMessage.notify", func() {
		hub := websocket.GetHub()
		if hub == nil {
			return
		}

		wsMsg := &websocket.WebSocketMessage{
			Type:            websocket.MessageTypeText,
			FromUserID:      senderUserID,
			ToUserID:        req.RecipientUserID,
			Ciphertext:      req.EncryptedContent,
			MessageKey:      messageKey,
			ChatMessageType: req.MessageType,
			Timestamp:       now.Unix(),
			Metadata:        map[string]interface{}{"message_id": messageID},
		}

		// WebSocket 实时推送（尽力而为，不影响 Push 决策）
		wsDelivered := hub.SendToUser(wsMsg)
		if wsDelivered {
			logs.Info("[SendMessage] WebSocket 实时推送成功: from=%d, to=%d, key=%s", senderUserID, req.RecipientUserID, messageKey)
		} else {
			logs.Info("[SendMessage] 接收方 WebSocket 不在线: to=%d, key=%s", req.RecipientUserID, messageKey)
		}

		// 永远发 Push（Telegram 模式：服务端不猜客户端状态，由客户端决定是否展示）
		pushManager := push.GetManager()
		if pushManager.IsEnabled() {
			sender, senderErr := auth.GetUserByID(senderUserID)
			if senderErr != nil {
				logs.Error("[SendMessage] 获取发送者信息失败: %v", senderErr)
				return
			}

			pushErr := pushManager.SendChatNotification(
				req.RecipientUserID,
				senderUserID,
				conversationID,
				sender.Username,
				privateMessagePushPreview(req.MessageType),
			)
			if pushErr != nil {
				logs.Error("[SendMessage] 推送通知失败: %v", pushErr)
			}
		}
	})

	c.Success(dto.SendMessageResp{
		MessageID:      messageID,
		MessageKey:     messageKey,
		SentAt:         now.Unix(),
		Status:         "sent",
		ConversationID: conversationID,
	})
}

// privateMessagePushPreview 私聊推送里显示的消息摘要。消息体是端到端加密的，服务端只能按类型给占位文案；
// 类型值与客户端 AppConfig.messageType* 一致，文本和其他类型统一显示「发送了一条消息」。
func privateMessagePushPreview(messageType int) string {
	switch messageType {
	case 2:
		return "[图片]"
	case 3:
		return "[视频]"
	case 4:
		return "[文件]"
	case 5:
		return "[语音]"
	case 7:
		return "[贴纸]"
	}
	return "发送了一条消息"
}

// getConversationsSQL 会话列表查询。
//
// 相比旧版（分别用两条相关子查询取 last_message 与 last_message_type，每行扫描两次“最后一条消息”），
// 这里只用一条子查询定位每个会话最后一条消息的 id（ORDER BY created_at DESC LIMIT 1），
// 再用主键 JOIN 一次取回其 ciphertext 与 message_type，把每行的“最后消息”扫描从 2 次降为 1 次，
// 且 ciphertext/message_type 必来自同一行。unread_count 子查询、字段、排序、分页与旧版逐字保持一致。
// 用内连接：没有任何消息的会话（双方删除了整段对话、或只建了加密会话没聊过）不出现在列表里，参照 Telegram。
// 「只为我删除」过的会话按 conversation_user_clears 里我的水位过滤：最后一条消息和未读数只算水位之后的，
// 水位之后没有消息就整行不返回；对方再发消息才会带着新消息回来。cuc 必须在 lm 之前 JOIN，lm 的子查询要用它。
// 占位符顺序：userID×6, PageSize, offset。
const getConversationsSQL = `
	SELECT
		c.id as conversation_id,
		CASE WHEN c.user_1_id = ? THEN c.user_2_id ELSE c.user_1_id END as contact_user_id,
		u.username as contact_username,
		COALESCE(NULLIF(u.nickname, ''), u.username) as contact_display_name,
		u.avatar_url as contact_avatar,
		c.updated_at,
		(SELECT COUNT(*) FROM messages m
		 WHERE m.conversation_id = c.id
		 AND m.to_user_id = ?
		 AND m.read_at IS NULL
		 AND m.id > COALESCE(cuc.cleared_up_to_message_id, 0)) as unread_count,
		lm.ciphertext as last_message,
		lm.message_type as last_message_type,
		lm.id as last_message_id,
		lm.from_user_id as last_message_sender_id
	FROM conversations c
	LEFT JOIN conversation_user_clears cuc ON cuc.conversation_id = c.id AND cuc.user_id = ?
	LEFT JOIN users u ON (
		CASE WHEN c.user_1_id = ? THEN c.user_2_id ELSE c.user_1_id END = u.id
	)
	JOIN messages lm ON lm.id = (
		SELECT m2.id FROM messages m2
		WHERE m2.conversation_id = c.id
		AND m2.id > COALESCE(cuc.cleared_up_to_message_id, 0)
		ORDER BY m2.created_at DESC, m2.id DESC LIMIT 1
	)
	WHERE c.user_1_id = ? OR c.user_2_id = ?
	ORDER BY c.updated_at DESC
	LIMIT ? OFFSET ?
`

// countConversationsSQL 会话总数，和 getConversationsSQL 同一口径：只数我的水位之后还有消息的会话。
// 占位符顺序：userID×3。
const countConversationsSQL = `
	SELECT COUNT(*) FROM conversations c
	LEFT JOIN conversation_user_clears cuc ON cuc.conversation_id = c.id AND cuc.user_id = ?
	WHERE (c.user_1_id = ? OR c.user_2_id = ?)
	AND EXISTS (SELECT 1 FROM messages m WHERE m.conversation_id = c.id
		AND m.id > COALESCE(cuc.cleared_up_to_message_id, 0))
`

// GetConversations 获取会话列表
// @Title 获取会话列表
// @Description 获取当前用户的所有会话列表
// @Param page query int false "页码"
// @Param page_size query int false "每页数量"
// @Success 200 {object} dto.ConversationListResp "会话列表"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/messages/conversations [get]
func (c *MessageController) GetConversations() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	var query dto.ConversationListQuery
	c.ParseForm(&query)

	// 默认分页参数
	if query.Page == 0 {
		query.Page = 1
	}
	if query.PageSize == 0 {
		query.PageSize = 20
	}

	offset := (query.Page - 1) * query.PageSize

	// 定义结构体接收查询结果 - 类型完全确定
	type ConversationRow struct {
		ConversationID     int64     `orm:"column(conversation_id)"`
		ContactUserID      int64     `orm:"column(contact_user_id)"`
		ContactUsername    string    `orm:"column(contact_username)"`
		ContactDisplayName string    `orm:"column(contact_display_name)"`
		ContactAvatar      string    `orm:"column(contact_avatar)"`
		UpdatedAt          time.Time `orm:"column(updated_at)"`
		UnreadCount        int       `orm:"column(unread_count)"`
		LastMessage        string    `orm:"column(last_message)"`
		LastMessageType    int       `orm:"column(last_message_type)"`
		LastMessageID      int64     `orm:"column(last_message_id)"`
		LastMessageSender  int64     `orm:"column(last_message_sender_id)"`
	}

	// 查询会话列表（SQL 见包级常量 getConversationsSQL）
	var rows []ConversationRow
	_, err := dbase.Orm().Raw(getConversationsSQL, userID, userID, userID, userID, userID, userID, query.PageSize, offset).QueryRows(&rows)
	if err != nil {
		logs.Error("[GetConversations] Failed to query conversations: %v", err)
		c.Error(conf.SERVER_ERROR, "查询会话失败")
		return
	}

	// 初始化为空切片，确保 JSON 返回 [] 而不是 null
	conversations := make([]dto.ConversationItem, 0, len(rows))
	for _, row := range rows {
		item := dto.ConversationItem{
			ConversationID:     row.ConversationID,
			ContactUserID:      row.ContactUserID,
			ContactUsername:    row.ContactUsername,
			ContactDisplayName: row.ContactDisplayName,
			ContactAvatar:      row.ContactAvatar,
			LastActiveAt:       row.UpdatedAt.Unix(),
			UnreadCount:        row.UnreadCount,
			LastMessage:        row.LastMessage,
			LastMessageType:    row.LastMessageType,
			LastMessageID:      row.LastMessageID,
			LastMessageSender:  row.LastMessageSender,
		}

		conversations = append(conversations, item)
	}

	// 查询总数（SQL 见包级常量 countConversationsSQL）
	var total int
	dbase.Orm().Raw(countConversationsSQL, userID, userID, userID).QueryRow(&total)

	c.Success(dto.ConversationListResp{
		Conversations: conversations,
		Total:         total,
	})
}

// GetMessages 获取消息历史
// @Title 获取消息历史
// @Description 获取指定会话的消息历史
// @Param conversation_id query int64 true "会话 ID"
// @Param before_message_id query int64 false "在此消息之前（分页）"
// @Param after_message_id query int64 false "在此消息之后（增量同步，按 id 升序返回；不传则按 id 倒序）"
// @Param limit query int false "数量限制"
// @Success 200 {object} dto.MessageHistoryResp "消息历史"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/messages/history [get]
func (c *MessageController) GetMessages() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	var query dto.MessageHistoryQuery
	c.ParseForm(&query)

	if query.ConversationID == 0 {
		c.Error(conf.PARAMS_ERROR, "会话 ID 不能为空")
		return
	}

	// 默认限制
	if query.Limit == 0 {
		query.Limit = 20
	}
	if query.Limit > 100 {
		query.Limit = 100
	}

	// 验证用户是否属于该会话
	var exists bool
	checkQuery := `
		SELECT EXISTS(
			SELECT 1 FROM conversations 
			WHERE id = ? AND (user_1_id = ? OR user_2_id = ?)
		)
	`
	dbase.Orm().Raw(checkQuery, query.ConversationID, userID, userID).QueryRow(&exists)
	if !exists {
		c.Error(conf.CONVERSATION_NOT_FOUND)
		return
	}

	// 「只为我删除」过的会话：水位及之前的消息对我不可见（首屏、往前翻页、增量同步都一样）
	clearedUpTo, err := msg.GetClearedUpTo(query.ConversationID, userID)
	if err != nil {
		logs.Error("[GetMessages] 查询删除水位失败: conversation=%d, user=%d, err=%v", query.ConversationID, userID, err)
		c.Error(conf.SERVER_ERROR, "查询消息失败")
		return
	}

	// 定义结构体接收查询结果 - 类型完全确定
	type MessageRow struct {
		ID          int64      `orm:"column(id)"`
		MessageKey  string     `orm:"column(message_key)"`
		FromUserID  int64      `orm:"column(from_user_id)"`
		Ciphertext  string     `orm:"column(ciphertext)"`
		MessageType int        `orm:"column(message_type)"`
		CreatedAt   time.Time  `orm:"column(created_at)"`
		ReadAt      *time.Time `orm:"column(read_at)"`
	}

	// 构建查询
	messagesQuery := `
		SELECT 
			id, message_key, from_user_id,
			ciphertext, message_type,
			created_at, read_at
		FROM messages
		WHERE conversation_id = ? AND id > ?
	`

	args := []interface{}{query.ConversationID, clearedUpTo}

	afterMessageID, incremental := c.afterIDParam("after_message_id")

	if query.BeforeMessageID > 0 {
		messagesQuery += " AND id < ?"
		args = append(args, query.BeforeMessageID)
	}
	// 排序必须和游标一样用 id：按 created_at 排序再截断，会让 id 介于中间的消息被永久跳过
	if incremental {
		messagesQuery += " AND id > ? ORDER BY id ASC LIMIT ?"
		args = append(args, afterMessageID)
	} else {
		messagesQuery += " ORDER BY id DESC LIMIT ?"
	}
	args = append(args, query.Limit+1) // 多取一条判断是否有更多

	queriedAt := syncevent.Now()
	var rows []MessageRow
	_, err = dbase.Orm().Raw(messagesQuery, args...).QueryRows(&rows)
	if err != nil {
		logs.Error("[GetMessages] Failed to query messages: %v", err)
		c.Error(conf.SERVER_ERROR, "查询消息失败")
		return
	}

	// 判断是否有更多
	hasMore := len(rows) > query.Limit
	if hasMore {
		rows = rows[:query.Limit]
	}

	// 历史消息不做屏蔽过滤，保证双方消息都返回（左右布局正确）；屏蔽仅对新消息生效（WebSocket 已过滤）
	messages := make([]dto.MessageItem, 0, len(rows))
	cursorRows := make([]syncevent.Row, 0, len(rows))
	for _, row := range rows {
		cursorRows = append(cursorRows, syncevent.Row{ID: row.ID, CreatedAt: row.CreatedAt})
		item := dto.MessageItem{
			MessageID:        row.ID,
			MessageKey:       row.MessageKey,
			SenderUserID:     row.FromUserID,
			EncryptedContent: row.Ciphertext,
			MessageType:      row.MessageType,
			SentAt:           row.CreatedAt.Unix(),
		}
		if row.ReadAt != nil {
			ts := row.ReadAt.Unix()
			item.ReadAt = &ts
		}
		messages = append(messages, item)
	}

	c.Success(dto.MessageHistoryResp{
		Messages:    messages,
		HasMore:     hasMore,
		NextAfterID: syncevent.NextAfterID(cursorRows, queriedAt, syncevent.SafeDelaySeconds),
	})
}

// UpdateMessageStatus 更新消息状态
// @Title 更新消息状态
// @Description 更新消息的送达/已读状态
// @Param body body dto.UpdateMessageStatusReq true "请求参数"
// @Success 200 {object} dto.UpdateMessageStatusResp "更新成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/messages/status [put]
func (c *MessageController) UpdateMessageStatus() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	var req dto.UpdateMessageStatusReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	if len(req.MessageIDs) == 0 {
		c.Error(conf.PARAMS_ERROR, "消息 ID 列表不能为空")
		return
	}

	switch req.Status {
	case "delivered":
		// messages 表没有送达时间列，送达不能写进 read_at，否则会被当成已读（对方看到双勾）。
		c.Success(dto.UpdateMessageStatusResp{UpdatedCount: 0})
		return
	case "read":
	default:
		c.Error(conf.PARAMS_ERROR, "无效的状态")
		return
	}

	updatedCount, err := msg.MarkMessagesRead(req.MessageIDs, userID, time.Now())
	if err != nil {
		logs.Error("[UpdateMessageStatus]Failed to update status: %v", err)
		c.Error(conf.SERVER_ERROR, "更新状态失败")
		return
	}
	if updatedCount > 0 {
		notifySyncEvents(userID, c.requestDeviceID(), userID)
	}

	c.Success(dto.UpdateMessageStatusResp{
		UpdatedCount: int(updatedCount),
	})
}

// MarkConversationRead 标记会话所有消息为已读
// @Title 标记会话已读
// @Description 将指定会话中所有未读消息标记为已读
// @Param conversation_id body int64 true "会话ID"
// @Success 200 {object} map[string]interface{} "标记成功"
// @router /api/v1/messages/conversation-read [put]
func (c *MessageController) MarkConversationRead() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	var req struct {
		ConversationID int64 `json:"conversation_id"`
	}
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	if req.ConversationID == 0 {
		c.Error(conf.PARAMS_ERROR, "会话ID不能为空")
		return
	}

	// 「只为我删除」之前的消息我没看到过，不能替它们发已读回执（否则对方那边旧消息会突然变成双勾）
	clearedUpTo, err := msg.GetClearedUpTo(req.ConversationID, userID)
	if err != nil {
		logs.Error("[MarkConversationRead] 查询删除水位失败: conversation=%d, user=%d, err=%v", req.ConversationID, userID, err)
		c.Error(conf.SERVER_ERROR, "标记已读失败")
		return
	}

	now := time.Now()
	updatedCount, maxReadID, err := msg.MarkConversationRead(req.ConversationID, userID, clearedUpTo, now)
	if err != nil {
		logs.Error("[MarkConversationRead] 标记已读失败: %v", err)
		c.Error(conf.SERVER_ERROR, "标记已读失败")
		return
	}

	logs.Info("[MarkConversationRead] user=%d, conversation=%d, marked=%d", userID, req.ConversationID, updatedCount)

	// 有消息新变成已读时，通知发送方把这些消息显示为双勾。
	// UPDATE 已按 to_user_id 限定为本人收到的消息，能更新到行就说明本人属于该会话。
	if updatedCount > 0 {
		notifySyncEvents(userID, c.requestDeviceID(), userID)
		conversationID := req.ConversationID
		readAt := now.Unix()
		utils.SafeGo("MessageController.markConversationRead.notify", func() {
			hub := websocket.GetHub()
			if hub == nil {
				return
			}
			// 回执带「本次标为已读的最大消息 ID」，客户端按 ID 判断哪些消息已读：
			// 按秒级时间比较会把同一秒内刚发出、实际未读的消息误标为已读。
			type ConvRow struct {
				User1ID int64 `orm:"column(user_1_id)"`
				User2ID int64 `orm:"column(user_2_id)"`
			}
			var conv ConvRow
			if err := dbase.Orm().Raw("SELECT user_1_id, user_2_id FROM conversations WHERE id = ?", conversationID).QueryRow(&conv); err != nil {
				logs.Error("[MarkConversationRead] 查询会话失败: %v", err)
				return
			}
			otherUserID := conv.User1ID
			if conv.User1ID == userID {
				otherUserID = conv.User2ID
			}
			hub.SendToUser(&websocket.WebSocketMessage{
				Type:       websocket.MessageTypeRead,
				ToUserID:   otherUserID,
				FromUserID: userID,
				Timestamp:  readAt,
				Metadata: map[string]interface{}{
					"conversation_id": conversationID,
					"read_at":         readAt,
					"max_read_id":     maxReadID,
				},
			})
		})
	}

	c.Success(map[string]interface{}{
		"updated_count": updatedCount,
	})
}

// PullNewMessages 拉取新消息
// @Title 拉取新消息
// @Description 拉取指定消息 ID 之后的新消息
// @Param after_message_id query int64 false "在此消息之后"
// @Param limit query int false "数量限制"
// @Success 200 {object} dto.PullNewMessagesResp "新消息列表"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/messages/pull [get]
func (c *MessageController) PullNewMessages() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	var query dto.PullNewMessagesQuery
	c.ParseForm(&query)

	if query.Limit == 0 {
		query.Limit = 50
	}
	if query.Limit > 100 {
		query.Limit = 100
	}

	// 定义结构体接收查询结果 - 类型完全确定
	type MessageRow struct {
		ID          int64      `orm:"column(id)"`
		MessageKey  string     `orm:"column(message_key)"`
		FromUserID  int64      `orm:"column(from_user_id)"`
		Ciphertext  string     `orm:"column(ciphertext)"`
		MessageType int        `orm:"column(message_type)"`
		CreatedAt   time.Time  `orm:"column(created_at)"`
		ReadAt      *time.Time `orm:"column(read_at)"`
	}

	// 查询新消息 (MySQL 使用 ?)；「只为我删除」过的会话跳过水位及之前的消息
	messagesQuery := `
		SELECT 
			m.id, m.message_key, m.from_user_id,
			m.ciphertext, m.message_type,
			m.created_at, m.read_at
		FROM messages m
		LEFT JOIN conversation_user_clears cuc ON cuc.conversation_id = m.conversation_id AND cuc.user_id = ?
		WHERE m.to_user_id = ?
		AND (cuc.cleared_up_to_message_id IS NULL OR m.id > cuc.cleared_up_to_message_id)
	`

	args := []interface{}{userID, userID}

	if query.AfterMessageID > 0 {
		messagesQuery += " AND m.id > ?"
		args = append(args, query.AfterMessageID)
	}

	messagesQuery += " ORDER BY m.created_at ASC LIMIT ?"
	args = append(args, query.Limit+1)

	var rows []MessageRow
	_, err := dbase.Orm().Raw(messagesQuery, args...).QueryRows(&rows)
	if err != nil {
		logs.Error("[PullNewMessages] Failed to query messages: %v", err)
		c.Error(conf.SERVER_ERROR, "查询消息失败")
		return
	}

	// 拉取新消息也不做屏蔽过滤，与 GetMessages 一致
	messages := make([]dto.MessageItem, 0, len(rows))
	for _, row := range rows {
		item := dto.MessageItem{
			MessageID:        row.ID,
			MessageKey:       row.MessageKey,
			SenderUserID:     row.FromUserID,
			EncryptedContent: row.Ciphertext,
			MessageType:      row.MessageType,
			SentAt:           row.CreatedAt.Unix(),
		}
		if row.ReadAt != nil {
			ts := row.ReadAt.Unix()
			item.ReadAt = &ts
		}
		messages = append(messages, item)
	}

	hasMore := len(messages) > query.Limit
	if hasMore {
		messages = messages[:query.Limit]
	}

	c.Success(dto.PullNewMessagesResp{
		Messages: messages,
		HasMore:  hasMore,
	})
}

// UploadFile 上传消息附件（图片/文件）
// @Title 上传消息附件
// @Description 上传图片或文件，返回文件 URL 供消息发送使用
// @Param file formData file true "文件"
// @Success 200 {object} map[string]interface{} "上传成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/messages/upload [post]
func (c *MessageController) UploadFile() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	file, header, err := c.GetFile("file")
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "请上传文件")
		return
	}
	defer file.Close()

	if header.Size <= 0 {
		c.Error(conf.PARAMS_ERROR, "文件不能为空")
		return
	}

	ext := strings.ToLower(filepath.Ext(header.Filename))

	// 图片格式
	imageExts := map[string]bool{
		".jpg": true, ".jpeg": true, ".png": true, ".gif": true, ".webp": true,
	}

	// 允许的文件格式
	allowedExts := map[string]bool{
		".jpg": true, ".jpeg": true, ".png": true, ".gif": true, ".webp": true,
		".pdf": true, ".doc": true, ".docx": true, ".xls": true, ".xlsx": true,
		".ppt": true, ".pptx": true, ".txt": true, ".zip": true, ".rar": true,
		".7z": true, ".mp3": true, ".mp4": true, ".mov": true, ".avi": true,
		".csv": true, ".json": true, ".xml": true, ".html": true,
		// 语音消息格式
		".m4a": true, ".aac": true, ".webm": true, ".ogg": true, ".wav": true, ".opus": true,
		// 加密附件：真实文件名和类型只在加密 payload 里
		".bin": true,
	}

	if !allowedExts[ext] {
		c.Error(conf.PARAMS_ERROR, "不支持的文件格式")
		return
	}

	// 检查文件大小
	isImage := imageExts[ext]
	if isImage && header.Size > 10*1024*1024 {
		c.Error(conf.PARAMS_ERROR, "图片文件不能超过 10MB")
		return
	}
	if !isImage && header.Size > 50*1024*1024 {
		c.Error(conf.PARAMS_ERROR, "文件不能超过 50MB")
		return
	}

	// 创建存储目录
	if err := os.MkdirAll("uploads/messages", 0755); err != nil {
		logs.Error("[UploadFile] 创建目录失败: %v", err)
		c.Error(conf.SERVER_ERROR, "创建上传目录失败")
		return
	}

	// 生成唯一文件名
	randomBytes := make([]byte, 8)
	if _, err := rand.Read(randomBytes); err != nil {
		logs.Error("[UploadFile] 生成随机文件名失败: %v", err)
		c.Error(conf.SERVER_ERROR, "生成文件名失败")
		return
	}

	filename := fmt.Sprintf("%d_%d_%s%s", userID, time.Now().Unix(), hex.EncodeToString(randomBytes), ext)
	savePath := filepath.Join("uploads", "messages", filename)

	dst, err := os.Create(savePath)
	if err != nil {
		logs.Error("[UploadFile] 创建文件失败: %v", err)
		c.Error(conf.SERVER_ERROR, "保存文件失败")
		return
	}
	defer dst.Close()

	if _, err := io.Copy(dst, file); err != nil {
		logs.Error("[UploadFile] 写入文件失败: %v", err)
		c.Error(conf.SERVER_ERROR, "写入文件失败")
		return
	}

	// 返回相对路径，前端根据平台自行拼接完整 URL
	fileURL := fmt.Sprintf("/uploads/messages/%s", filename)

	logs.Info("[UploadFile] 文件上传成功: user=%d, file=%s, size=%d", userID, filename, header.Size)

	c.Success(map[string]interface{}{
		"url":  fileURL,
		"name": header.Filename,
		"size": header.Size,
	})
}

// DeleteConversation 删除整段对话：双方的全部消息都删掉，并实时通知对方（参照 Telegram「为我和对方删除」）。
// 删完后这个会话不再出现在双方的会话列表里（列表只返回有消息的会话），有人再发消息时自然回来。
// @Title 删除整段对话
// @Description 删除会话中双方的全部消息，并通知对方和自己的其他设备
// @Param conversation_id body int64 true "会话ID"
// @Success 200 {object} map[string]interface{} "删除成功，返回 deleted_count"
// @router /api/v1/messages/delete-conversation [post]
func (c *MessageController) DeleteConversation() {
	c.deleteConversationMessages(true)
}

// ClearConversationForMe 只为我删除整段对话（参照 Telegram 不勾选「为我和对方删除」）。
// 服务端记下我的删除水位（会话当前最大消息 id），水位及之前的消息此后对我不可见，对方那边不受影响；
// 对方再发消息时会话回到我的列表，但只有新消息。只通知我自己的其他设备，不通知对方。
// @Title 只为我删除整段对话
// @Description 记录当前用户在会话中的删除水位，消息列表、增量同步、会话列表此后都按水位过滤
// @Param conversation_id body int64 true "会话ID"
// @Success 200 {object} map[string]interface{} "删除成功，返回 cleared_up_to_message_id"
// @router /api/v1/messages/clear-conversation-for-me [post]
func (c *MessageController) ClearConversationForMe() {
	var req struct {
		ConversationID int64 `json:"conversation_id" valid:"Required"`
	}

	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 只能操作自己参与的会话：不存在和不属于我都回「会话不存在」，不暴露别人的会话是否存在
	ok, err := msg.CheckConversationAccess(req.ConversationID, userID)
	if err != nil {
		logs.Error("[MessageController] 查询会话失败: conversation=%d, err=%v", req.ConversationID, err)
		c.Error(conf.SERVER_ERROR, "删除对话失败")
		return
	}
	if !ok {
		c.Error(conf.NOT_FOUND, "会话不存在")
		return
	}

	clearedUpTo, err := msg.ClearConversationForUser(req.ConversationID, userID)
	if err != nil {
		logs.Error("[MessageController] 只为我删除对话失败: conversation=%d, user=%d, err=%v", req.ConversationID, userID, err)
		c.Error(conf.SERVER_ERROR, "删除对话失败")
		return
	}

	if clearedUpTo > 0 {
		notifySyncEvents(userID, c.requestDeviceID(), userID)
	}

	// 通知我自己的其他设备清掉本机缓存并重拉；要不要进离线队列由 QueueOfflineNotification 判断
	utils.SafeGo("MessageController.clearConversationForMe.notify", func() {
		hub := websocket.GetHub()
		if hub == nil {
			return
		}
		wsMsg := &websocket.WebSocketMessage{
			Type:       websocket.MessageTypeConversationCleared,
			ToUserID:   userID,
			FromUserID: userID,
			Timestamp:  time.Now().Unix(),
			Metadata: map[string]interface{}{
				"conversation_id":          req.ConversationID,
				"cleared_up_to_message_id": clearedUpTo,
			},
		}
		hub.SendToUser(wsMsg)
		hub.QueueOfflineNotification(userID, wsMsg)
	})

	logs.Info("[MessageController] 只为我删除对话: conversation=%d, user=%d, cleared_up_to=%d", req.ConversationID, userID, clearedUpTo)
	c.Success(map[string]interface{}{
		"cleared_up_to_message_id": clearedUpTo,
	})
}

// DeleteMyConversationMessages 删除会话中我发送的全部消息。
// 只给旧版客户端（≤1.9.0 build 1）的「为我和对方删除」用，它的确认框写的是「删除你发送的消息」，行为保持不变。
// @Title 删除我在会话中发送的消息（旧版客户端）
// @Param conversation_id body int64 true "会话ID"
// @Success 200 {object} map[string]interface{} "删除成功，返回 deleted_count"
// @router /api/v1/messages/delete-my-messages [post]
func (c *MessageController) DeleteMyConversationMessages() {
	c.deleteConversationMessages(false)
}

// deleteConversationMessages both 为 true 删双方全部消息，否则只删我发的；删完通知对方和自己的其他设备
func (c *MessageController) deleteConversationMessages(both bool) {
	var req struct {
		ConversationID int64 `json:"conversation_id" valid:"Required"`
	}

	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 校验归属并取出对方 user_id（用于 WS 通知）：查不到行说明会话不存在或不属于我
	type ConvRow struct {
		User1ID int64 `orm:"column(user_1_id)"`
		User2ID int64 `orm:"column(user_2_id)"`
	}
	var conv ConvRow
	err := dbase.Orm().Raw(
		"SELECT user_1_id, user_2_id FROM conversations WHERE id = ? AND (user_1_id = ? OR user_2_id = ?)",
		req.ConversationID, userID, userID,
	).QueryRow(&conv)
	if err == orm.ErrNoRows {
		c.Error(conf.NOT_FOUND, "会话不存在")
		return
	}
	if err != nil {
		logs.Error("[MessageController] 查询会话失败: conversation=%d, err=%v", req.ConversationID, err)
		c.Error(conf.SERVER_ERROR, "删除消息失败")
		return
	}
	otherUserID := conv.User2ID
	if conv.User2ID == userID {
		otherUserID = conv.User1ID
	}

	var count int64
	if both {
		count, err = msg.DeleteAllMessagesInConversation(req.ConversationID, userID, otherUserID)
	} else {
		count, err = msg.DeleteMyMessagesInConversation(req.ConversationID, userID, otherUserID)
	}
	if err != nil {
		logs.Error("[MessageController] 批量删除消息失败: %v", err)
		c.Error(conf.SERVER_ERROR, "删除消息失败")
		return
	}

	if count > 0 {
		notifySyncEvents(userID, c.requestDeviceID(), userID, otherUserID)
	}

	// 通知对方和自己的其他设备清掉这段对话；要不要进离线队列由 QueueOfflineNotification 判断，
	// 否则对方本机缓存里被删的消息会在下次进会话时重新显示
	utils.SafeGo("MessageController.deleteConversation.notify", func() {
		hub := websocket.GetHub()
		if hub == nil {
			return
		}
		meta := map[string]interface{}{
			"conversation_id": req.ConversationID,
			"deleted_count":   count,
		}
		for _, to := range []int64{otherUserID, userID} {
			wsMsg := &websocket.WebSocketMessage{
				Type:       websocket.MessageTypeConversationCleared,
				ToUserID:   to,
				FromUserID: userID,
				Timestamp:  time.Now().Unix(),
				Metadata:   meta,
			}
			hub.SendToUser(wsMsg)
			hub.QueueOfflineNotification(to, wsMsg)
		}
	})

	logs.Info("[MessageController] 删除会话消息: conversation=%d, user=%d, both=%v, count=%d", req.ConversationID, userID, both, count)
	c.Success(map[string]interface{}{
		"deleted_count": count,
	})
}

// DeleteMessage 删除消息（双向物理删除）
func (c *MessageController) DeleteMessage() {
	var req struct {
		MessageID int64 `json:"message_id" valid:"Required"`
	}

	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	message, err := msg.GetMessageByID(req.MessageID)
	if err != nil {
		c.Error(conf.NOT_FOUND, "消息不存在")
		return
	}

	// 会话双方都能「为双方删除」这条消息（参照 Telegram），第三方不行
	if message.FromUserID != userID && message.ToUserID != userID {
		c.Error(conf.FORBIDDEN, "只能删除自己会话中的消息")
		return
	}

	// 要通知的对方：删自己发的就通知接收方，删对方发的就通知发送方
	peerID := message.ToUserID
	if message.FromUserID != userID {
		peerID = message.FromUserID
	}
	messageKey := message.MessageKey
	conversationID := message.ConversationID

	if err := msg.DeleteMessage(message); err != nil {
		logs.Error("[MessageController] 删除消息失败: %v", err)
		c.Error(conf.SERVER_ERROR, "删除消息失败")
		return
	}

	notifySyncEvents(userID, c.requestDeviceID(), userID, peerID)

	// 通知对方 + 发送者自己的其他设备
	utils.SafeGo("MessageController.deleteMessage.notify", func() {
		hub := websocket.GetHub()
		if hub == nil {
			return
		}
		meta := map[string]interface{}{
			"message_id":  req.MessageID,
			"message_key": messageKey,
			// 客户端据此在聊天页没打开时也能把这条从本机缓存里删掉
			"conversation_id": conversationID,
		}
		// 通知对方；离线队列让对方上线后照样能把这条从本机缓存里删掉，要不要入队由 QueueOfflineNotification 判断
		peerMsg := &websocket.WebSocketMessage{
			Type:       websocket.MessageTypeMessageDeleted,
			ToUserID:   peerID,
			FromUserID: userID,
			Timestamp:  time.Now().Unix(),
			Metadata:   meta,
		}
		hub.SendToUser(peerMsg)
		hub.QueueOfflineNotification(peerID, peerMsg)
		// 通知删除者自己的其他设备
		hub.SendToUser(&websocket.WebSocketMessage{
			Type:       websocket.MessageTypeMessageDeleted,
			ToUserID:   userID,
			FromUserID: userID,
			Timestamp:  time.Now().Unix(),
			Metadata:   meta,
		})
	})

	logs.Info("[MessageController] 消息已删除: id=%d, user=%d", req.MessageID, userID)
	c.Success(map[string]interface{}{
		"msg": "消息已删除",
	})
}
