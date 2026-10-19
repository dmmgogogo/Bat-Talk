package message

import (
	"context"
	"encoding/base64"
	"time"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

func init() {
	// 注册消息相关模型
	orm.RegisterModel(
		new(Conversation),
		new(Message),
		new(MessageDeliveryStatus),
	)
}

// Conversation 会话模型
type Conversation struct {
	ID            int64      `orm:"pk;auto;column(id)" json:"id"`
	User1ID       int64      `orm:"column(user_1_id);index" json:"user_1_id"`
	User2ID       int64      `orm:"column(user_2_id);index" json:"user_2_id"`
	LastMessageID *int64     `orm:"column(last_message_id);null" json:"last_message_id,omitempty"`
	LastMessageAt *time.Time `orm:"column(last_message_at);null;type(datetime)" json:"last_message_at,omitempty"`
	IsPinned      bool       `orm:"column(is_pinned);default(false)" json:"is_pinned"`
	IsMuted       bool       `orm:"column(is_muted);default(false)" json:"is_muted"`
	CreatedAt     time.Time  `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
	UpdatedAt     time.Time  `orm:"column(updated_at);auto_now;type(datetime)" json:"updated_at"`
}

func (c *Conversation) TableName() string {
	return "conversations"
}

// Message 单聊消息模型
type Message struct {
	ID                int64      `orm:"pk;auto;column(id)" json:"id"`
	ConversationID    int64      `orm:"column(conversation_id);index" json:"conversation_id"`                    // 会话ID
	FromUserID        int64      `orm:"column(from_user_id);index" json:"from_user_id"`                          // 发送者ID
	ToUserID          int64      `orm:"column(to_user_id);index" json:"to_user_id"`                              // 接收者ID
	Ciphertext        string     `orm:"column(ciphertext);type(text)" json:"-"`                                  // Base64 编码存储
	CiphertextBase64  string     `orm:"-" json:"ciphertext_base64"`                                              // 用于 JSON 响应
	MessageKey        string     `orm:"column(message_key);size(100);unique;index" json:"message_key"`           // 去重键（幂等性保证）
	MessageType       string     `orm:"column(message_type);size(20);default(text)" json:"message_type"`         // text, image, file, audio, video
	MediaURL          string     `orm:"column(media_url);size(500);null" json:"media_url,omitempty"`             // 媒体URL
	MediaSize         int64      `orm:"column(media_size);null" json:"media_size,omitempty"`                     // 媒体大小
	MediaMimeType     string     `orm:"column(media_mime_type);size(100);null" json:"media_mime_type,omitempty"` // 媒体MIME类型
	EncryptedMetadata string     `orm:"column(encrypted_metadata);type(text);null" json:"-"`                     // Base64 编码存储
	ReadAt            *time.Time `orm:"column(read_at);null;type(datetime)" json:"read_at,omitempty"`            // 已读时间
	CreatedAt         time.Time  `orm:"column(created_at);auto_now_add;type(datetime);index" json:"created_at"`  // 创建时间
	UpdatedAt         time.Time  `orm:"column(updated_at);auto_now;type(datetime)" json:"updated_at"`            // 更新时间
	DeletedAt         *time.Time `orm:"column(deleted_at);null;type(datetime)" json:"deleted_at,omitempty"`      // 删除时间
}

func (m *Message) TableName() string {
	return "messages"
}

// MessageDeliveryStatus 消息送达状态
type MessageDeliveryStatus struct {
	ID                int64     `orm:"pk;auto;column(id)" json:"id"`
	MessageID         int64     `orm:"column(message_id);index" json:"message_id"`
	RecipientUserID   int64     `orm:"column(recipient_user_id);index" json:"recipient_user_id"`
	RecipientDeviceID string    `orm:"column(recipient_device_id);size(100)" json:"recipient_device_id"`
	Status            string    `orm:"column(status);size(20);default(pending)" json:"status"` // pending, sent, delivered, read
	UpdatedAt         time.Time `orm:"column(updated_at);auto_now;type(datetime)" json:"updated_at"`
}

func (m *MessageDeliveryStatus) TableName() string {
	return "message_delivery_status"
}

// ==================== Conversation 业务方法 ====================

// GetConversationByUsers 根据两个用户ID获取会话（双向查询）
func GetConversationByUsers(userID, contactUserID int64) (*Conversation, error) {
	o := orm.NewOrm()

	conversation := &Conversation{}
	err := o.QueryTable(new(Conversation).TableName()).
		Filter("user_1_id", userID).
		Filter("user_2_id", contactUserID).
		One(conversation)

	if err == orm.ErrNoRows {
		// 尝试反向查询
		err = o.QueryTable(new(Conversation).TableName()).
			Filter("user_1_id", contactUserID).
			Filter("user_2_id", userID).
			One(conversation)
	}

	if err != nil {
		return nil, err
	}

	return conversation, nil
}

// GetOrCreateConversation 返回两人 1v1 会话的 id，不存在则原子创建。
// 规范化保证 user_1_id < user_2_id，配合 conversations(user_1_id, user_2_id) 唯一索引，
// 用 INSERT ... ON DUPLICATE KEY UPDATE id=LAST_INSERT_ID(id) 一步完成：
// 新建返回新 id，并发撞唯一键则复用已有会话 id，杜绝并发建重复会话拆分历史。
func GetOrCreateConversation(userA, userB int64) (int64, error) {
	u1, u2 := userA, userB
	if u1 > u2 {
		u1, u2 = u2, u1
	}
	o := orm.NewOrm()
	now := time.Now()
	res, err := o.Raw(
		`INSERT INTO conversations (user_1_id, user_2_id, created_at, updated_at)
		 VALUES (?, ?, ?, ?)
		 ON DUPLICATE KEY UPDATE id = LAST_INSERT_ID(id)`,
		u1, u2, now, now,
	).Exec()
	if err != nil {
		logs.Error("[Conversation] GetOrCreate 失败: user_1=%d user_2=%d error=%v", u1, u2, err)
		return 0, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return 0, err
	}
	return id, nil
}

// CreateConversation 创建会话
func CreateConversation(user1ID, user2ID int64) (*Conversation, error) {
	o := orm.NewOrm()

	conversation := &Conversation{
		User1ID:   user1ID,
		User2ID:   user2ID,
		CreatedAt: time.Now(),
		UpdatedAt: time.Now(),
	}

	id, err := o.Insert(conversation)
	if err != nil {
		return nil, err
	}

	conversation.ID = id
	return conversation, nil
}

// UpdateConversationLastMessage 更新会话的最后消息信息
func UpdateConversationLastMessage(conversationID int64, messageID int64, messageTime time.Time) error {
	o := orm.NewOrm()

	_, err := o.QueryTable(new(Conversation).TableName()).
		Filter("id", conversationID).
		Update(orm.Params{
			"last_message_id": messageID,
			"last_message_at": messageTime,
			"updated_at":      time.Now(),
		})

	return err
}

// GetUserConversations 获取用户的会话列表（分页）
func GetUserConversations(userID int64, limit, offset int) ([]*Conversation, int64, error) {
	o := orm.NewOrm()

	var conversations []*Conversation

	// 查询会话列表（用户可能在 user_1_id 或 user_2_id）
	query := o.QueryTable(new(Conversation).TableName()).
		SetCond(orm.NewCondition().Or("user_1_id", userID).Or("user_2_id", userID))

	// 总数
	total, _ := query.Count()

	// 分页查询
	_, err := query.
		OrderBy("-updated_at").
		Limit(limit).
		Offset(offset).
		All(&conversations)

	if err != nil {
		return nil, 0, err
	}

	return conversations, total, nil
}

// ==================== Message 业务方法 ====================

// CreateMessage 创建消息
func CreateMessage(conversationID, fromUserID, toUserID int64, ciphertext []byte, messageKey, messageType string) (*Message, error) {
	o := orm.NewOrm()

	// Base64 编码
	ciphertextStr := base64.StdEncoding.EncodeToString(ciphertext)

	message := &Message{
		ConversationID: conversationID,
		FromUserID:     fromUserID,
		ToUserID:       toUserID,
		Ciphertext:     ciphertextStr,
		MessageKey:     messageKey,
		MessageType:    messageType,
		CreatedAt:      time.Now(),
		UpdatedAt:      time.Now(),
	}

	id, err := o.Insert(message)
	if err != nil {
		return nil, err
	}

	message.ID = id
	return message, nil
}

// GetConversationMessages 获取会话的消息历史（分页）
func GetConversationMessages(conversationID int64, limit, offset int, beforeMessageID *int64) ([]*Message, error) {
	o := orm.NewOrm()

	var messages []*Message

	query := o.QueryTable(new(Message).TableName()).
		Filter("conversation_id", conversationID).
		Filter("deleted_at__isnull", true)

	// 如果指定了 beforeMessageID，则查询该消息之前的记录
	if beforeMessageID != nil && *beforeMessageID > 0 {
		query = query.Filter("id__lt", *beforeMessageID)
	}

	_, err := query.
		OrderBy("-id").
		Limit(limit).
		Offset(offset).
		All(&messages)

	if err != nil {
		return nil, err
	}

	return messages, nil
}

// GetUnreadMessagesCount 获取会话未读消息数
func GetUnreadMessagesCount(conversationID, userID int64) (int64, error) {
	o := orm.NewOrm()

	count, err := o.QueryTable(new(Message).TableName()).
		Filter("conversation_id", conversationID).
		Filter("to_user_id", userID).
		Filter("read_at__isnull", true).
		Filter("deleted_at__isnull", true).
		Count()

	return count, err
}

// GetConversationLastMessage 获取会话的最后一条消息
func GetConversationLastMessage(conversationID int64) (*Message, error) {
	o := orm.NewOrm()

	message := &Message{}
	err := o.QueryTable(new(Message).TableName()).
		Filter("conversation_id", conversationID).
		Filter("deleted_at__isnull", true).
		OrderBy("-id").
		Limit(1).
		One(message)

	if err != nil {
		return nil, err
	}

	return message, nil
}

// UpdateMessageStatus 批量更新消息状态
func UpdateMessageStatus(messageIDs []int64, userID int64, status string) (int64, error) {
	o := orm.NewOrm()

	params := orm.Params{
		"updated_at": time.Now(),
	}

	if status == "read" {
		params["read_at"] = time.Now()
	}

	num, err := o.QueryTable(new(Message).TableName()).
		Filter("id__in", messageIDs).
		Filter("to_user_id", userID).
		Update(params)

	return num, err
}

// GetNewMessages 获取新消息（用于拉取）
func GetNewMessages(userID int64, afterTimestamp time.Time, limit int) ([]*Message, error) {
	o := orm.NewOrm()

	var messages []*Message

	_, err := o.QueryTable(new(Message).TableName()).
		Filter("to_user_id", userID).
		Filter("created_at__gt", afterTimestamp).
		Filter("deleted_at__isnull", true).
		OrderBy("id").
		Limit(limit).
		All(&messages)

	if err != nil {
		return nil, err
	}

	return messages, nil
}

// GetMessageByID 根据 ID 获取消息
func GetMessageByID(messageID int64) (*Message, error) {
	o := orm.NewOrm()
	msg := &Message{ID: messageID}
	err := o.Read(msg)
	if err != nil {
		return nil, err
	}
	return msg, nil
}

// DeleteMessageByID 物理删除消息及关联状态（事务）
func DeleteMessageByID(messageID int64) error {
	o := orm.NewOrm()
	return o.DoTx(func(ctx context.Context, txOrm orm.TxOrmer) error {
		// 清理关联的送达状态
		_, _ = txOrm.QueryTable(new(MessageDeliveryStatus)).
			Filter("message_id", messageID).
			Delete()
		// 删除消息主记录
		_, err := txOrm.Delete(&Message{ID: messageID})
		return err
	})
}

// DeleteAllMessagesInConversation 删除指定会话中双方的全部消息（事务），参照 Telegram「为我和对方删除」
func DeleteAllMessagesInConversation(conversationID int64) (int64, error) {
	return deleteConversationMessages(conversationID, 0)
}

// DeleteMyMessagesInConversation 删除指定会话中我发送的全部消息（事务）。
// 只给旧版客户端（≤1.9.0 build 1）的「为我和对方删除」用，它的确认框写的是「删除你发送的消息」，行为保持不变。
func DeleteMyMessagesInConversation(conversationID, userID int64) (int64, error) {
	return deleteConversationMessages(conversationID, userID)
}

// ClearConversationForUser 只为该用户删除整段对话（参照 Telegram 不勾选「为我和对方删除」）：
// 把他在会话里的删除水位推到会话当前最大消息 id，id 不大于水位的消息此后对他不可见，对方不受影响。
// 一条语句完成「取最大 id + 写水位」，重复调用只升不降（GREATEST），返回写入后的水位。
func ClearConversationForUser(conversationID, userID int64) (int64, error) {
	now := time.Now()
	if _, err := orm.NewOrm().Raw(
		`INSERT INTO conversation_user_clears (conversation_id, user_id, cleared_up_to_message_id, created_at, updated_at)
		 SELECT ?, ?, COALESCE(MAX(id), 0), ?, ? FROM messages WHERE conversation_id = ?
		 ON DUPLICATE KEY UPDATE
			cleared_up_to_message_id = GREATEST(cleared_up_to_message_id, VALUES(cleared_up_to_message_id)),
			updated_at = VALUES(updated_at)`,
		conversationID, userID, now, now, conversationID,
	).Exec(); err != nil {
		return 0, err
	}
	return GetClearedUpTo(conversationID, userID)
}

// GetClearedUpTo 返回该用户在会话里的删除水位；没有只为自己删除过返回 0，即全部消息可见。
func GetClearedUpTo(conversationID, userID int64) (int64, error) {
	var upTo int64
	err := orm.NewOrm().Raw(
		"SELECT cleared_up_to_message_id FROM conversation_user_clears WHERE conversation_id = ? AND user_id = ?",
		conversationID, userID,
	).QueryRow(&upTo)
	if err == orm.ErrNoRows {
		return 0, nil
	}
	return upTo, err
}

// deleteConversationMessages fromUserID 为 0 时删除会话内全部消息，否则只删该用户发的。
// 物理删除而非软删除：端到端加密的「删除」要让密文从服务器上消失。
func deleteConversationMessages(conversationID, fromUserID int64) (int64, error) {
	cond, args := "conversation_id = ?", []interface{}{conversationID}
	if fromUserID > 0 {
		cond, args = "conversation_id = ? AND from_user_id = ?", []interface{}{conversationID, fromUserID}
	}
	o := orm.NewOrm()
	var count int64
	err := o.DoTx(func(ctx context.Context, txOrm orm.TxOrmer) error {
		// 用子查询删除关联的送达状态
		_, _ = txOrm.Raw(
			"DELETE FROM message_delivery_status WHERE message_id IN (SELECT id FROM messages WHERE "+cond+")",
			args...,
		).Exec()

		// 批量删除消息
		result, err := txOrm.Raw("DELETE FROM messages WHERE "+cond, args...).Exec()
		if err != nil {
			return err
		}
		count, _ = result.RowsAffected()
		return nil
	})
	return count, err
}

// CheckConversationAccess 检查用户是否有权访问会话
func CheckConversationAccess(conversationID, userID int64) (bool, error) {
	o := orm.NewOrm()

	// 条件必须一次拼好再 SetCond：SetCond 会整个替换掉之前 Filter 进去的条件，
	// 先 Filter("id") 再 SetCond 等于只判断「这个用户有没有任何会话」。
	cond := orm.NewCondition().
		And("id", conversationID).
		AndCond(orm.NewCondition().Or("user_1_id", userID).Or("user_2_id", userID))
	count, err := o.QueryTable(new(Conversation).TableName()).
		SetCond(cond).
		Count()

	if err != nil {
		return false, err
	}

	return count > 0, nil
}
