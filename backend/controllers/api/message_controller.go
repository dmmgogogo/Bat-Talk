package api

import (
	"database/sql"
	"encoding/base64"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/beego/beego/v2/core/logs"

	"std-library-slim/dbase"

	"github.com/beego/beego/v2/client/orm"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
	"secure-chat/services"
	"secure-chat/services/push"
)

// MessageController 消息管理控制器
type MessageController struct {
	BaseController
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

	// 检查或创建会话
	var conversationID int64
	conversationQuery := `
		SELECT id FROM conversations
		WHERE (user_1_id = ? AND user_2_id = ?) OR (user_1_id = ? AND user_2_id = ?)
		LIMIT 1
	`
	err := dbase.Orm().Raw(conversationQuery, senderUserID, req.RecipientUserID, req.RecipientUserID, senderUserID).QueryRow(&conversationID)

	if err == orm.ErrNoRows {
		// 创建新会话
		insertConvQuery := `
			INSERT INTO conversations (user_1_id, user_2_id, created_at, updated_at)
			VALUES (?, ?, ?, ?)
		`
		now := time.Now()
		result, err := dbase.Orm().Raw(insertConvQuery, senderUserID, req.RecipientUserID, now, now).Exec()
		if err != nil {
			logs.Error("[SendMessage]Failed to create conversation: %v", err)
			c.Error(conf.SERVER_ERROR, "创建会话失败")
			return
		}
		conversationID, err = result.LastInsertId()
		if err != nil {
			logs.Error("[SendMessage]Failed to get conversation ID: %v", err)
			c.Error(conf.SERVER_ERROR, "获取会话ID失败")
			return
		}
	} else if err != nil {
		logs.Error("[SendMessage]Failed to query conversation: %v", err)
		c.Error(conf.SERVER_ERROR, "查询会话失败")
		return
	}

	// 生成消息 key（用于去重和追踪）
	messageKey := fmt.Sprintf("%d-%d-%d", senderUserID, req.RecipientUserID, time.Now().UnixNano())

	// 插入消息
	insertMessageQuery := `
		INSERT INTO messages (
			conversation_id, from_user_id, to_user_id,
			ciphertext, message_key, message_type,
			created_at, updated_at
		)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?)
	`

	now := time.Now()
	result, err := dbase.Orm().Raw(
		insertMessageQuery,
		conversationID, senderUserID, req.RecipientUserID,
		req.EncryptedContent, messageKey, req.MessageType,
		now, now,
	).Exec()

	if err != nil {
		logs.Error("[SendMessage]Failed to insert message: %v", err)
		c.Error(conf.MESSAGE_SEND_FAILED)
		return
	}

	// 获取插入的消息 ID
	messageID, err := result.LastInsertId()
	if err != nil {
		logs.Error("[SendMessage]Failed to get message ID: %v", err)
		c.Error(conf.MESSAGE_SEND_FAILED)
		return
	}

	// 更新会话的最后活跃时间
	updateConvQuery := `UPDATE conversations SET updated_at = ? WHERE id = ?`
	dbase.Orm().Raw(updateConvQuery, time.Now(), conversationID)

	// 推送通知到接收方（如果用户离线）
	go func() {
		// 异步发送推送通知，避免阻塞主流程
		pushManager := push.GetManager()
		if pushManager.IsEnabled() {
			// 获取发送者用户名
			sender, err := auth.GetUserByID(senderUserID)
			if err != nil {
				logs.Error("[SendMessage] 获取发送者信息失败: %v", err)
				return
			}

			// 发送推送通知（"新消息" 提醒，不包含消息内容）
			messagePreview := "发送了一条消息"
			switch req.MessageType {
			case 2: // 图片
				messagePreview = "[图片]"
			case 3: // 文件
				messagePreview = "[文件]"
			case 4: // 语音
				messagePreview = "[语音]"
			}

			err = pushManager.SendMessageNotification(req.RecipientUserID, sender.Username, messagePreview)
			if err != nil {
				logs.Error("[SendMessage] 推送通知失败: %v", err)
			} else {
				logs.Error("[SendMessage] 推送通知已发送到用户 %d", req.RecipientUserID)
			}
		}
	}()

	c.Success(dto.SendMessageResp{
		MessageID:  messageID,
		MessageKey: messageKey,
		SentAt:     now.Unix(),
		Status:     "sent",
	})
}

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

	// 查询会话列表
	conversationsQuery := `
		SELECT 
			c.id as conversation_id,
			CASE WHEN c.user_1_id = ? THEN c.user_2_id ELSE c.user_1_id END as contact_user_id,
			u.username as contact_username,
			u.avatar_url as contact_avatar,
			c.updated_at,
			(SELECT COUNT(*) FROM messages m 
			 WHERE m.conversation_id = c.id 
			 AND m.to_user_id = ? 
			 AND m.read_at IS NULL) as unread_count
		FROM conversations c
		LEFT JOIN users u ON (
			CASE WHEN c.user_1_id = ? THEN c.user_2_id ELSE c.user_1_id END = u.id
		)
		WHERE c.user_1_id = ? OR c.user_2_id = ?
		ORDER BY c.updated_at DESC
		LIMIT ? OFFSET ?
	`

	var rows []orm.Params
	_, err := dbase.Orm().Raw(conversationsQuery, userID, userID, userID, userID, userID, query.PageSize, offset).Values(&rows)
	if err != nil {
		logs.Error("[GetConversations]Failed to query conversations: %v", err)
		c.Error(conf.SERVER_ERROR, "查询会话失败")
		return
	}

	// 初始化为空切片，确保 JSON 返回 [] 而不是 null
	conversations := make([]dto.ConversationItem, 0)
	for _, row := range rows {
		var item dto.ConversationItem

		// 从 orm.Params 中读取数据 - 支持字符串和数字类型
		// conversation_id
		switch v := row["conversation_id"].(type) {
		case int64:
			item.ConversationID = v
		case int:
			item.ConversationID = int64(v)
		case int32:
			item.ConversationID = int64(v)
		case float64:
			item.ConversationID = int64(v)
		case string:
			// MySQL 可能返回字符串，需要转换
			if id, err := strconv.ParseInt(v, 10, 64); err == nil {
				item.ConversationID = id
			} else {
				logs.Error("[GetConversations] conversation_id parse error: %v", err)
			}
		default:
			logs.Error("[GetConversations] conversation_id unexpected type: %T, value: %v", v, v)
		}

		// contact_user_id
		switch v := row["contact_user_id"].(type) {
		case int64:
			item.ContactUserID = v
		case int:
			item.ContactUserID = int64(v)
		case int32:
			item.ContactUserID = int64(v)
		case float64:
			item.ContactUserID = int64(v)
		case string:
			// MySQL 可能返回字符串，需要转换
			if id, err := strconv.ParseInt(v, 10, 64); err == nil {
				item.ContactUserID = id
			} else {
				logs.Error("[GetConversations] contact_user_id parse error: %v", err)
			}
		default:
			logs.Error("[GetConversations] contact_user_id unexpected type: %T, value: %v", v, v)
		}
		
		item.ContactUsername, _ = row["contact_username"].(string)

		if avatar, ok := row["contact_avatar"].(string); ok {
			item.ContactAvatar = avatar
		}

		if updatedAt, ok := row["updated_at"].(time.Time); ok {
			item.LastActiveAt = updatedAt.Unix()
		}

		// unread_count - 支持字符串和数字类型
		switch v := row["unread_count"].(type) {
		case int64:
			item.UnreadCount = int(v)
		case int:
			item.UnreadCount = v
		case int32:
			item.UnreadCount = int(v)
		case float64:
			item.UnreadCount = int(v)
		case string:
			if count, err := strconv.Atoi(v); err == nil {
				item.UnreadCount = count
			}
		default:
			item.UnreadCount = 0
		}

		// 获取最后一条消息
		lastMessageQuery := `
			SELECT ciphertext, message_type
			FROM messages
			WHERE conversation_id = ?
			ORDER BY created_at DESC
			LIMIT 1
		`
		var encryptedContent []byte
		var messageType int
		err = dbase.Orm().Raw(lastMessageQuery, item.ConversationID).QueryRow(&encryptedContent, &messageType)
		if err == nil {
			item.LastMessage = base64.StdEncoding.EncodeToString(encryptedContent)
			item.LastMessageType = messageType
		}

		conversations = append(conversations, item)
	}

	// 查询总数
	var total int
	countQuery := `SELECT COUNT(*) FROM conversations WHERE user_1_id = ? OR user_2_id = ?`
	dbase.Orm().Raw(countQuery, userID, userID).QueryRow(&total)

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

	// 构建查询
	messagesQuery := `
		SELECT 
			id, message_key, from_user_id, from_device_id,
			ciphertext, message_type, is_prekey_message,
			created_at, delivered_at, read_at
		FROM messages
		WHERE conversation_id = ?
	`

	args := []interface{}{query.ConversationID}

	if query.BeforeMessageID > 0 {
		messagesQuery += " AND id < ?"
		args = append(args, query.BeforeMessageID)
	}

	messagesQuery += " ORDER BY created_at DESC LIMIT ?"
	args = append(args, query.Limit+1) // 多取一条判断是否有更多

	db, _ := services.GetDB()
	rows, err := db.Query(messagesQuery, args...)
	if err != nil {
		logs.Error("[GetMessages]Failed to query messages: %v", err)
		c.Error(conf.SERVER_ERROR, "查询消息失败")
		return
	}
	defer rows.Close()

	// 初始化为空切片，确保 JSON 返回 [] 而不是 null
	messages := make([]dto.MessageItem, 0)
	for rows.Next() {
		var item dto.MessageItem
		var encryptedContent []byte
		var sentAt time.Time
		var deliveredAt, readAt sql.NullTime

		err := rows.Scan(
			&item.MessageID,
			&item.MessageKey,
			&item.SenderUserID,
			&item.SenderDeviceID,
			&encryptedContent,
			&item.MessageType,
			&item.IsPreKeyMessage,
			&sentAt,
			&deliveredAt,
			&readAt,
		)
		if err != nil {
			logs.Error("[GetMessages]Failed to scan row: %v", err)
			continue
		}

		item.EncryptedContent = base64.StdEncoding.EncodeToString(encryptedContent)
		item.SentAt = sentAt.Unix()

		if deliveredAt.Valid {
			ts := deliveredAt.Time.Unix()
			item.DeliveredAt = &ts
		}
		if readAt.Valid {
			ts := readAt.Time.Unix()
			item.ReadAt = &ts
		}

		messages = append(messages, item)
	}

	// 判断是否有更多
	hasMore := len(messages) > query.Limit
	if hasMore {
		messages = messages[:query.Limit]
	}

	c.Success(dto.MessageHistoryResp{
		Messages: messages,
		HasMore:  hasMore,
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

	now := time.Now()
	var updateQuery string
	var updatedCount int64

	// MySQL: 构建 IN 子句占位符
	placeholders := make([]string, len(req.MessageIDs))
	for i := range placeholders {
		placeholders[i] = "?"
	}
	inClause := strings.Join(placeholders, ",")

	switch req.Status {
	case "delivered":
		updateQuery = fmt.Sprintf(`
			UPDATE messages 
			SET read_at = ? 
			WHERE id IN (%s) 
			AND to_user_id = ? 
			AND read_at IS NULL
		`, inClause)
	case "read":
		updateQuery = fmt.Sprintf(`
			UPDATE messages 
			SET read_at = ?, read_at = COALESCE(read_at, ?)
			WHERE id IN (%s) 
			AND to_user_id = ? 
			AND read_at IS NULL
		`, inClause)
	default:
		c.Error(conf.PARAMS_ERROR, "无效的状态")
		return
	}

	// 构建参数列表
	args := []interface{}{now}
	if req.Status == "read" {
		args = append(args, now)
	}
	for _, id := range req.MessageIDs {
		args = append(args, id)
	}
	args = append(args, userID)

	result, err := dbase.Orm().Raw(updateQuery, args...).Exec()
	if err != nil {
		logs.Error("[UpdateMessageStatus]Failed to update status: %v", err)
		c.Error(conf.SERVER_ERROR, "更新状态失败")
		return
	}

	updatedCount, _ = result.RowsAffected()

	c.Success(dto.UpdateMessageStatusResp{
		UpdatedCount: int(updatedCount),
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

	// 查询新消息
	messagesQuery := `
		SELECT 
			id, message_key, from_user_id, from_device_id,
			ciphertext, message_type, is_prekey_message,
			created_at, read_at, read_at
		FROM messages
		WHERE to_user_id = ?
	`

	args := []interface{}{userID}
	argIndex := 2

	if query.AfterMessageID > 0 {
		messagesQuery += fmt.Sprintf(" AND id > $%d", argIndex)
		args = append(args, query.AfterMessageID)
		argIndex++
	}

	messagesQuery += " ORDER BY created_at ASC"
	messagesQuery += fmt.Sprintf(" LIMIT $%d", argIndex)
	args = append(args, query.Limit+1)

	db, _ := services.GetDB()
	rows, err := db.Query(messagesQuery, args...)
	if err != nil {
		logs.Error("[PullNewMessages]Failed to query messages: %v", err)
		c.Error(conf.SERVER_ERROR, "查询消息失败")
		return
	}
	defer rows.Close()

	// 初始化为空切片，确保 JSON 返回 [] 而不是 null
	messages := make([]dto.MessageItem, 0)
	for rows.Next() {
		var item dto.MessageItem
		var encryptedContent []byte
		var sentAt time.Time
		var deliveredAt, readAt sql.NullTime

		err := rows.Scan(
			&item.MessageID,
			&item.MessageKey,
			&item.SenderUserID,
			&item.SenderDeviceID,
			&encryptedContent,
			&item.MessageType,
			&item.IsPreKeyMessage,
			&sentAt,
			&deliveredAt,
			&readAt,
		)
		if err != nil {
			logs.Error("[PullNewMessages]Failed to scan row: %v", err)
			continue
		}

		item.EncryptedContent = base64.StdEncoding.EncodeToString(encryptedContent)
		item.SentAt = sentAt.Unix()

		if deliveredAt.Valid {
			ts := deliveredAt.Time.Unix()
			item.DeliveredAt = &ts
		}
		if readAt.Valid {
			ts := readAt.Time.Unix()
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
