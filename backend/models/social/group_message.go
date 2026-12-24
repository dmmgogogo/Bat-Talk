// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package social

import (
	"encoding/base64"
	"errors"
	"fmt"
	"strings"
	"time"

	syncevent "secure-chat/models/sync"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

const MessageTypeSystem = 6

// ErrSystemMessageNotAllowed 成员不能发系统通知类型：客户端会把它渲染成系统提示，等于可以伪造「XX 被移出了群组」
var ErrSystemMessageNotAllowed = errors.New("群系统通知只能由服务端生成")

// GroupMessage 群组消息模型
type GroupMessage struct {
	ID                int64     `orm:"pk;auto;column(id)" json:"id"`
	GroupID           int64     `orm:"column(group_id);index" json:"group_id"`
	FromUserID        int64     `orm:"column(from_user_id);index" json:"from_user_id"`
	MessageType       int       `orm:"column(message_type);default(1)" json:"message_type"` // 1=文本, 2=图片, 3=文件, 4=语音, 5=视频, 6=系统消息
	Ciphertext        string    `orm:"column(ciphertext);type(text)" json:"-"`              // Base64 编码存储
	MessageKey        string    `orm:"column(message_key);size(100);unique" json:"message_key"`
	EncryptedMetadata string    `orm:"column(encrypted_metadata);type(text);null" json:"-"`
	IsRecalled        bool      `orm:"column(is_recalled);default(false)" json:"is_recalled"`
	SentAt            time.Time `orm:"column(sent_at);auto_now_add;type(datetime)" json:"sent_at"`
}

// TableName 返回表名
func (gm *GroupMessage) TableName() string {
	return "group_messages"
}

// GroupMessageReadStatus 群组消息已读状态
type GroupMessageReadStatus struct {
	ID        int64     `orm:"pk;auto;column(id)" json:"id"`
	GroupID   int64     `orm:"column(group_id);index" json:"group_id"`
	MessageID int64     `orm:"column(message_id);index" json:"message_id"`
	UserID    int64     `orm:"column(user_id);index" json:"user_id"`
	ReadAt    time.Time `orm:"column(read_at);auto_now_add;type(datetime)" json:"read_at"`
}

// TableName 返回表名
func (gmrs *GroupMessageReadStatus) TableName() string {
	return "group_message_read_status"
}

func init() {
	orm.RegisterModel(new(GroupMessage), new(GroupMessageReadStatus))
}

// ==========================================
// 群组消息业务方法
// ==========================================

// CreateGroupMessage 创建群组消息
func CreateGroupMessage(groupID, fromUserID int64, messageType int, ciphertext []byte, messageKey string, encryptedMetadata []byte) (*GroupMessage, error) {
	// 系统通知只走 CreateSystemNotice
	if messageType == MessageTypeSystem {
		return nil, ErrSystemMessageNotAllowed
	}

	o := orm.NewOrm()

	// Base64 编码
	ciphertextStr := base64.StdEncoding.EncodeToString(ciphertext)
	metadataStr := ""
	if len(encryptedMetadata) > 0 {
		metadataStr = base64.StdEncoding.EncodeToString(encryptedMetadata)
	}

	message := &GroupMessage{
		GroupID:           groupID,
		FromUserID:        fromUserID,
		MessageType:       messageType,
		Ciphertext:        ciphertextStr,
		MessageKey:        messageKey,
		EncryptedMetadata: metadataStr,
		IsRecalled:        false,
	}

	id, err := o.Insert(message)
	if err != nil {
		logs.Error("[GroupMessage] 创建群组消息失败: error=%v", err)
		return nil, err
	}
	message.ID = id

	logs.Info("[GroupMessage] 群组消息已创建: group=%d, from=%d, id=%d", groupID, fromUserID, id)
	return message, nil
}

// GroupMessageWithUser 带发送者信息的群组消息（用于 API 返回）
type GroupMessageWithUser struct {
	ID                int64     `json:"id"`
	GroupID           int64     `json:"group_id"`
	FromUserID        int64     `json:"from_user_id"`
	FromUsername      string    `json:"from_username"`
	FromDisplayName   string    `json:"from_display_name"`
	MessageType       int       `json:"message_type"`
	Ciphertext        string    `json:"ciphertext"`
	MessageKey        string    `json:"message_key"`
	EncryptedMetadata string    `json:"encrypted_metadata,omitempty"`
	IsRecalled        bool      `json:"is_recalled"`
	SentAt            time.Time `json:"sent_at"`
	SystemNotice      string    `json:"system_notice,omitempty"`
}

// GetGroupMessages 获取群组消息列表（包含发送者用户名）
// afterMessageID >= 0 时为增量同步模式（id 升序），小于 0 为正常分页模式（id 倒序）
func GetGroupMessages(groupID int64, limit, offset int, afterMessageID int64) ([]*GroupMessageWithUser, error) {
	o := orm.NewOrm()

	var results []struct {
		ID                int64     `orm:"column(id)"`
		GroupID           int64     `orm:"column(group_id)"`
		FromUserID        int64     `orm:"column(from_user_id)"`
		FromUsername      string    `orm:"column(username)"`
		FromDisplayName   string    `orm:"column(display_name)"`
		MessageType       int       `orm:"column(message_type)"`
		Ciphertext        string    `orm:"column(ciphertext)"`
		MessageKey        string    `orm:"column(message_key)"`
		EncryptedMetadata string    `orm:"column(encrypted_metadata)"`
		IsRecalled        bool      `orm:"column(is_recalled)"`
		SentAt            time.Time `orm:"column(sent_at)"`
	}

	baseQuery := `
		SELECT gm.id, gm.group_id, gm.from_user_id,
		       u.username,
		       COALESCE(NULLIF(TRIM(gmem.nickname),''), NULLIF(TRIM(u.nickname),''), u.username) as display_name,
		       gm.message_type, gm.ciphertext, gm.message_key,
		       gm.encrypted_metadata, gm.is_recalled, gm.sent_at
		FROM group_messages gm
		LEFT JOIN users u ON gm.from_user_id = u.id
		LEFT JOIN group_members gmem ON gm.from_user_id = gmem.user_id AND gm.group_id = gmem.group_id
		WHERE gm.group_id = ? AND gm.is_recalled = false
	`

	args := []interface{}{groupID}

	if afterMessageID >= 0 {
		// 增量同步：过滤与排序必须同用 id。sent_at 是秒级精度，同秒消息排序不稳定，
		// 按 sent_at 排序再截断会让 id 介于中间的消息被永久跳过（客户端游标已推过去）
		baseQuery += " AND gm.id > ?"
		args = append(args, afterMessageID)
		baseQuery += " ORDER BY gm.id ASC LIMIT ?"
		args = append(args, limit)
	} else {
		baseQuery += " ORDER BY gm.id DESC LIMIT ? OFFSET ?"
		args = append(args, limit, offset)
	}

	_, err := o.Raw(baseQuery, args...).QueryRows(&results)

	if err != nil {
		logs.Error("[GroupMessage] 获取群组消息失败: error=%v", err)
		return nil, err
	}

	messages := make([]*GroupMessageWithUser, 0, len(results))
	for _, r := range results {
		msg := &GroupMessageWithUser{
			ID:                r.ID,
			GroupID:           r.GroupID,
			FromUserID:        r.FromUserID,
			FromUsername:      r.FromUsername,
			FromDisplayName:   r.FromDisplayName,
			MessageType:       r.MessageType,
			Ciphertext:        r.Ciphertext,
			MessageKey:        r.MessageKey,
			EncryptedMetadata: r.EncryptedMetadata,
			IsRecalled:        r.IsRecalled,
			SentAt:            r.SentAt,
		}
		if r.MessageType == MessageTypeSystem {
			if decoded, err := base64.StdEncoding.DecodeString(r.Ciphertext); err == nil {
				msg.SystemNotice = string(decoded)
				msg.Ciphertext = ""
			} else {
				msg.SystemNotice = "[system]"
			}
		}
		messages = append(messages, msg)
	}

	return messages, nil
}

// CreateSystemNotice 创建群组系统通知消息（如加入、邀请、退出等）
// noticeJSON 为结构化 JSON 字符串，前端解析后做 i18n 渲染
func CreateSystemNotice(groupID int64, noticeJSON string) error {
	o := orm.NewOrm()
	messageKey := fmt.Sprintf("sys-%d-%d", groupID, time.Now().UnixNano())
	message := &GroupMessage{
		GroupID:     groupID,
		FromUserID:  0,
		MessageType: MessageTypeSystem,
		Ciphertext:  base64.StdEncoding.EncodeToString([]byte(noticeJSON)),
		MessageKey:  messageKey,
		IsRecalled:  false,
	}
	_, err := o.Insert(message)
	if err != nil {
		logs.Error("[GroupMessage] 创建系统通知失败: group=%d, error=%v", groupID, err)
	}
	return err
}

// GetGroupMessageByKey 根据 MessageKey 获取消息
func GetGroupMessageByKey(messageKey string) (*GroupMessage, error) {
	o := orm.NewOrm()

	message := &GroupMessage{}
	err := o.QueryTable(new(GroupMessage)).
		Filter("message_key", messageKey).
		One(message)

	if err != nil {
		if err == orm.ErrNoRows {
			return nil, nil
		}
		logs.Error("[GroupMessage] 获取群组消息失败: error=%v", err)
		return nil, err
	}

	return message, nil
}

// RecallGroupMessage 撤回群组消息，同一事务里给全体群成员写同步事件。
// 返回消息所在的群；消息早已撤回时没有改动，不写事件，返回 0。
func RecallGroupMessage(messageID, userID int64) (int64, error) {
	var recalledIn int64
	err := syncevent.WithTx(func(tx *syncevent.Tx) error {
		var groupID, fromUserID int64
		var isRecalled bool
		if err := tx.Raw(
			"SELECT group_id, from_user_id, is_recalled FROM group_messages WHERE id = ? FOR UPDATE", messageID,
		).QueryRow(&groupID, &fromUserID, &isRecalled); err != nil {
			logs.Error("[GroupMessage] 消息不存在: error=%v", err)
			return err
		}
		if fromUserID != userID {
			logs.Warn("[GroupMessage] 非消息发送方无法撤回: message=%d, user=%d", messageID, userID)
			return orm.ErrNoRows // TODO: 返回自定义错误
		}
		if isRecalled {
			return nil
		}
		if _, err := tx.Raw("UPDATE group_messages SET is_recalled = true WHERE id = ?", messageID).Exec(); err != nil {
			return err
		}
		recalledIn = groupID
		return tx.AppendGroupEvent(groupID, syncevent.TypeGroupMessageRecalled, syncevent.Payload{
			"group_id":   groupID,
			"message_id": messageID,
		})
	})
	if err != nil {
		logs.Error("[GroupMessage] 撤回消息失败: error=%v", err)
		return 0, err
	}

	logs.Info("[GroupMessage] 消息已撤回: id=%d, user=%d", messageID, userID)
	return recalledIn, nil
}

// MarkGroupMessageAsRead 标记群组消息为已读，同一事务里写同步事件。早已标记过返回 false，不写事件。
func MarkGroupMessageAsRead(groupID, messageID, userID int64) (bool, error) {
	marked := false
	err := syncevent.WithTx(func(tx *syncevent.Tx) error {
		// 检查是否已标记
		if tx.QueryTable(new(GroupMessageReadStatus)).
			Filter("message_id", messageID).
			Filter("user_id", userID).
			Exist() {
			return nil
		}

		// 插入已读记录
		if _, err := tx.Insert(&GroupMessageReadStatus{
			GroupID:   groupID,
			MessageID: messageID,
			UserID:    userID,
		}); err != nil {
			return err
		}
		marked = true
		return tx.AppendEvents(syncevent.Event{UserID: userID, Type: syncevent.TypeGroupMessageRead, Payload: syncevent.Payload{
			"group_id":   groupID,
			"message_id": messageID,
		}})
	})
	if err != nil {
		logs.Error("[GroupMessage] 标记已读失败: error=%v", err)
		return false, err
	}

	return marked, nil
}

// GetGroupMessageReadCount 获取群组消息已读人数
func GetGroupMessageReadCount(messageID int64) (int64, error) {
	o := orm.NewOrm()

	count, err := o.QueryTable(new(GroupMessageReadStatus)).
		Filter("message_id", messageID).
		Count()

	if err != nil {
		logs.Error("[GroupMessage] 获取已读人数失败: error=%v", err)
		return 0, err
	}

	return count, nil
}

// GetUnreadGroupMessagesCount 获取群组未读消息数（高效 SQL 查询）
// 统计不是自己发的、未撤回、且不在已读表中的消息数量
func GetUnreadGroupMessagesCount(groupID, userID int64) (int64, error) {
	o := orm.NewOrm()

	var count int64
	err := o.Raw(`
		SELECT COUNT(*) FROM group_messages gm
		WHERE gm.group_id = ?
		AND gm.from_user_id != ?
		AND gm.is_recalled = false
		AND gm.message_type != 6
		AND gm.id NOT IN (
			SELECT message_id FROM group_message_read_status
			WHERE group_id = ? AND user_id = ?
		)
	`, groupID, userID, groupID, userID).QueryRow(&count)

	if err != nil {
		logs.Error("[GroupMessage] 查询群组未读数失败: group=%d, user=%d, error=%v", groupID, userID, err)
		return 0, err
	}

	return count, nil
}

// GetUnreadGroupMessagesCounts 批量获取用户在多个群组中的未读消息数。
//
// 语义与逐群调用 GetUnreadGroupMessagesCount 完全一致：统计非自己发送、未撤回、
// 非系统消息（message_type != 6）、且不在已读表中的消息数。用一次 GROUP BY 查询避免 N+1。
// 返回 group_id -> 未读数 的映射；无未读的群不在 map 中，调用方按零值 0 处理，
// 与 per-group 版本对无未读群返回 0 一致。
//
// 已读子查询按 (user_id, group_id IN(...)) 过滤：group_message_read_status.message_id
// 引用全局唯一的 group_messages.id、且每条消息只属于一个群，故与 per-group 的
// (group_id=?, user_id=?) 过滤等价。
func GetUnreadGroupMessagesCounts(groupIDs []int64, userID int64) map[int64]int64 {
	counts := make(map[int64]int64, len(groupIDs))
	if len(groupIDs) == 0 {
		return counts
	}

	o := orm.NewOrm()
	placeholders := make([]string, len(groupIDs))
	inArgs := make([]interface{}, len(groupIDs))
	for i, id := range groupIDs {
		placeholders[i] = "?"
		inArgs[i] = id
	}
	inClause := strings.Join(placeholders, ",")

	// 占位符顺序：外层 group_id IN、from_user_id、NOT EXISTS 子查询 user_id
	args := make([]interface{}, 0, len(groupIDs)+2)
	args = append(args, inArgs...)
	args = append(args, userID)
	args = append(args, userID)

	var rows []struct {
		GroupID int64 `orm:"column(group_id)"`
		Cnt     int64 `orm:"column(cnt)"`
	}
	// 已读判定用 NOT EXISTS 关联 r.group_id = gm.group_id，精确复刻单群版
	// "已读记录须属该消息真实所在群"的语义；避免 group_id IN(集合) 把跨群错配已读
	// 记录误判为已读而少算未读，同时规避 NOT IN 子查询含 NULL 时吞掉全部结果。
	query := fmt.Sprintf(`
		SELECT gm.group_id, COUNT(*) AS cnt FROM group_messages gm
		WHERE gm.group_id IN (%s)
		AND gm.from_user_id != ?
		AND gm.is_recalled = false
		AND gm.message_type != 6
		AND NOT EXISTS (
			SELECT 1 FROM group_message_read_status r
			WHERE r.message_id = gm.id AND r.user_id = ? AND r.group_id = gm.group_id
		)
		GROUP BY gm.group_id
	`, inClause)

	if _, err := o.Raw(query, args...).QueryRows(&rows); err != nil {
		logs.Error("[GroupMessage] 批量查询群未读数失败: user=%d, error=%v", userID, err)
		return counts
	}
	for _, r := range rows {
		counts[r.GroupID] = r.Cnt
	}
	return counts
}

// GetGroupLastMessageTimes 批量获取多个群最后一条聊天消息的发送时间（群列表按活跃度排序用）。
//
// 只看成员发的消息（含自己发的、含已撤回的），不算系统通知（入群/退群/被移出等 type 6）。
// 返回 group_id -> 时间；没有聊天消息的群不在 map 中，查询出错时返回空 map（调用方按无消息处理）。
func GetGroupLastMessageTimes(groupIDs []int64) map[int64]time.Time {
	times := make(map[int64]time.Time, len(groupIDs))
	if len(groupIDs) == 0 {
		return times
	}

	o := orm.NewOrm()
	placeholders := make([]string, len(groupIDs))
	args := make([]interface{}, len(groupIDs))
	for i, id := range groupIDs {
		placeholders[i] = "?"
		args[i] = id
	}

	var rows []struct {
		GroupID  int64     `orm:"column(group_id)"`
		LastSent time.Time `orm:"column(last_sent)"`
	}
	query := fmt.Sprintf(`
		SELECT group_id, MAX(sent_at) AS last_sent FROM group_messages
		WHERE group_id IN (%s) AND message_type != 6
		GROUP BY group_id
	`, strings.Join(placeholders, ","))

	if _, err := o.Raw(query, args...).QueryRows(&rows); err != nil {
		logs.Error("[GroupMessage] 批量查询群最后消息时间失败: error=%v", err)
		return times
	}
	for _, r := range rows {
		times[r.GroupID] = r.LastSent
	}
	return times
}

// MarkAllGroupMessagesAsRead 批量标记群组所有未读消息为已读
// 使用 INSERT ... SELECT 一次性插入所有未读消息的已读记录，同一事务里写同步事件；没有未读时不写。
// 时间由程序传入，和其他时间列一致；用 NOW() 会按数据库的时区存。
func MarkAllGroupMessagesAsRead(groupID, userID int64) (int64, error) {
	var affected int64
	err := syncevent.WithTx(func(tx *syncevent.Tx) error {
		// 先定下上限再写，标记范围和事件里的 up_to_message_id 才一致
		var upTo int64
		if err := tx.Raw("SELECT COALESCE(MAX(id), 0) FROM group_messages WHERE group_id = ?", groupID).QueryRow(&upTo); err != nil || upTo == 0 {
			return err
		}
		result, err := tx.Raw(`
			INSERT INTO group_message_read_status (group_id, message_id, user_id, read_at)
			SELECT ?, gm.id, ?, ?
			FROM group_messages gm
			WHERE gm.group_id = ?
			AND gm.id <= ?
			AND gm.from_user_id != ?
			AND gm.is_recalled = false
			AND gm.message_type != 6
			AND gm.id NOT IN (
				SELECT message_id FROM group_message_read_status
				WHERE group_id = ? AND user_id = ?
			)
		`, groupID, userID, time.Now(), groupID, upTo, userID, groupID, userID).Exec()
		if err != nil {
			return err
		}
		if affected, err = result.RowsAffected(); err != nil || affected == 0 {
			return err
		}
		return tx.AppendEvents(syncevent.Event{UserID: userID, Type: syncevent.TypeGroupRead, Payload: syncevent.Payload{
			"group_id":         groupID,
			"up_to_message_id": upTo,
		}})
	})
	if err != nil {
		logs.Error("[GroupMessage] 批量标记群组消息已读失败: group=%d, user=%d, error=%v", groupID, userID, err)
		return 0, err
	}

	logs.Info("[GroupMessage] 批量标记已读: group=%d, user=%d, count=%d", groupID, userID, affected)
	return affected, nil
}
