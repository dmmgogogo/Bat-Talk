// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package websocket

import (
	"context"
	"encoding/json"
	"fmt"
	"secure-chat/pkg/redis"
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

// legacySeenTTL 旧版客户端多久没连过，就不再为这个用户排队
const legacySeenTTL = 30 * 24 * time.Hour

func legacySeenKey(userID int64) string {
	return fmt.Sprintf("legacy_seen:%d", userID)
}

// MarkLegacySeen 记录该用户刚用旧版客户端（default-device）连接过
func (q *OfflineQueue) MarkLegacySeen(userID int64) {
	if err := q.rdb.Set(legacySeenKey(userID), 1, legacySeenTTL); err != nil {
		logs.Warn("[OfflineQueue] 写旧版客户端标记失败: user=%d, error=%v", userID, err)
	}
}

// LegacySeen 该用户 30 天内是否用旧版客户端连接过。查询出错按用过处理，宁可多排一条也不丢。
func (q *OfflineQueue) LegacySeen(userID int64) bool {
	return q.LegacySeenUsers([]int64{userID})[userID]
}

// LegacySeenUsers 一次往返查多个用户，含义同 LegacySeen，返回值里只有用过旧版的用户
func (q *OfflineQueue) LegacySeenUsers(userIDs []int64) map[int64]bool {
	seen, err := q.legacySeenUsers(userIDs)
	if err != nil {
		logs.Warn("[OfflineQueue] 查旧版客户端标记失败: users=%d, error=%v", len(userIDs), err)
		for _, id := range userIDs {
			seen[id] = true
		}
	}
	return seen
}

func (q *OfflineQueue) legacySeenUsers(userIDs []int64) (map[int64]bool, error) {
	seen := make(map[int64]bool, len(userIDs))
	if len(userIDs) == 0 {
		return seen, nil
	}
	ctx := context.Background()
	pipe := q.rdb.Cli().Pipeline()
	cmds := make([]interface{ Val() int64 }, len(userIDs))
	for i, id := range userIDs {
		cmds[i] = pipe.Exists(ctx, legacySeenKey(id))
	}
	if _, err := pipe.Exec(ctx); err != nil {
		return seen, err
	}
	for i, id := range userIDs {
		if cmds[i].Val() > 0 {
			seen[id] = true
		}
	}
	return seen, nil
}

// CountLegacySeen 这些用户里有多少已有标记。只给 scripts/mark_legacy_seen 用。
func (q *OfflineQueue) CountLegacySeen(userIDs []int64) (int, error) {
	seen, err := q.legacySeenUsers(userIDs)
	return len(seen), err
}

// SeedLegacySeen 上线前给用旧版客户端的用户预写标记，返回是否写入。已有标记时不动它，不缩短有效期。
// 不预写的话，换成新二进制后到用户重连之前，发给他的通知都不会入队。只给 scripts/mark_legacy_seen 用。
func (q *OfflineQueue) SeedLegacySeen(userID int64) (bool, error) {
	return q.rdb.Cli().SetNX(context.Background(), legacySeenKey(userID), 1, legacySeenTTL).Result()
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
