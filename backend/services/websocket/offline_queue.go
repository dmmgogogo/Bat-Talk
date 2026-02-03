package websocket

import (
	"encoding/json"
	"fmt"
	"std-library-slim/redis"
	"time"

	"github.com/beego/beego/v2/core/logs"
)

// OfflineQueue 离线消息队列（基于 Redis）
type OfflineQueue struct {
	rdb        *redis.Cli
	expiration time.Duration
}

// NewOfflineQueue 创建离线消息队列
func NewOfflineQueue(expiration time.Duration) *OfflineQueue {
	return &OfflineQueue{
		rdb:        redis.RDB(),
		expiration: expiration,
	}
}

// Push 推送离线消息
func (q *OfflineQueue) Push(userID int64, msg *WebSocketMessage) error {
	key := q.queueKey(userID)

	// 序列化消息
	data, err := json.Marshal(&OfflineMessage{
		Message:   msg,
		QueuedAt:  time.Now().Unix(),
		ExpiresAt: time.Now().Add(q.expiration).Unix(),
	})

	if err != nil {
		logs.Error("[OfflineQueue] 序列化消息失败: error=%v", err)
		return err
	}

	// 推入 Redis List
	_, err = q.rdb.LPush(key, data)
	if err != nil {
		logs.Error("[OfflineQueue] 推入 Redis 失败: error=%v", err)
		return err
	}

	// 设置过期时间
	_, _ = q.rdb.Expire(key, q.expiration)

	logs.Debug("[OfflineQueue] 消息已入队: user=%d, key=%s", userID, msg.MessageKey)
	return nil
}

// Pop 弹出所有离线消息
func (q *OfflineQueue) Pop(userID int64) []*WebSocketMessage {
	key := q.queueKey(userID)

	// 获取所有消息
	data, err := q.rdb.LRange(key, 0, -1)
	if err != nil {
		if err != redis.Nil {
			logs.Error("[OfflineQueue] 获取消息失败: error=%v", err)
		}
		return nil
	}

	if len(data) == 0 {
		return nil
	}

	// 解析消息
	messages := make([]*WebSocketMessage, 0, len(data))
	now := time.Now().Unix()

	for _, item := range data {
		var offlineMsg OfflineMessage
		if err := json.Unmarshal([]byte(item), &offlineMsg); err != nil {
			logs.Error("[OfflineQueue] 解析消息失败: error=%v", err)
			continue
		}

		// 检查是否过期
		if offlineMsg.ExpiresAt < now {
			logs.Warn("[OfflineQueue] 消息已过期: user=%d, key=%s", userID, offlineMsg.Message.MessageKey)
			continue
		}

		messages = append(messages, offlineMsg.Message)
	}

	// 删除队列
	_, _ = q.rdb.Del(key)

	logs.Info("[OfflineQueue] 获取离线消息: user=%d, count=%d", userID, len(messages))
	return messages
}

// Count 获取离线消息数量
func (q *OfflineQueue) Count(userID int64) int64 {
	key := q.queueKey(userID)
	count, err := q.rdb.LLen(key)
	if err != nil {
		return 0
	}
	return count
}

// Clear 清空离线消息
func (q *OfflineQueue) Clear(userID int64) error {
	key := q.queueKey(userID)
	_, err := q.rdb.Del(key)
	return err
}

// queueKey 生成队列键
func (q *OfflineQueue) queueKey(userID int64) string {
	return fmt.Sprintf("offline_queue:user:%d", userID)
}

// GetExpiredKeys 获取所有过期的队列（用于清理）
func (q *OfflineQueue) GetExpiredKeys() []string {
	pattern := "offline_queue:user:*"
	keys := make([]string, 0)

	var cursor uint64
	for {
		result, nextCursor, err := q.rdb.Scan(cursor, pattern, 100)
		if err != nil {
			logs.Error("[OfflineQueue] Scan 失败: error=%v", err)
			break
		}

		keys = append(keys, result...)
		cursor = nextCursor

		if cursor == 0 {
			break
		}
	}

	return keys
}
