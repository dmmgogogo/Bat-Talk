// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// Package syncevent 多设备同步：安全游标、同步事件的写入和读取。规格见 docs/multi-device-implementation.md 3.1、3.6。
package syncevent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strings"
	"sync"
	"time"

	"secure-chat/utils"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

// SafeDelay 自增 id 在插入时分配、提交时才可见，创建不满这个时长的行之前可能还有没提交的小 id，游标不能越过它。
const SafeDelay = 5 * time.Second

// SafeDelaySeconds 用于只存到秒的列（messages.created_at、group_messages.sent_at）：
// 存进去的值最多比实际早 1 秒，要多等 1 秒。sync_events.created_at 存到毫秒，用 SafeDelay。
const SafeDelaySeconds = SafeDelay + time.Second

// Now 当前时间，测试时替换。
// 必须在查询之前取：查询之后再取，查询耗时会被算进 SafeDelay，等于缩短了等待。
var Now = time.Now

// Row 算安全游标要用的两列
type Row struct {
	ID        int64
	CreatedAt time.Time
}

// NextAfterID 按 id 升序，从头起连续满足「创建时间早于 now 减 delay」的最后一行的 id。
// 第一行就不满足（或没有行）时返回 nil，响应里不带这个字段。rows 的顺序不限。
func NextAfterID(rows []Row, now time.Time, delay time.Duration) *int64 {
	sorted := append([]Row(nil), rows...)
	sort.Slice(sorted, func(i, j int) bool { return sorted[i].ID < sorted[j].ID })
	cutoff := now.Add(-delay)
	var next *int64
	for i := range sorted {
		if !sorted[i].CreatedAt.Before(cutoff) {
			break
		}
		next = &sorted[i].ID
	}
	return next
}

// 事件类型
const (
	TypeMessageDeleted       = "message_deleted"
	TypeConversationDeleted  = "conversation_deleted"
	TypeConversationCleared  = "conversation_cleared"
	TypeConversationRead     = "conversation_read"
	TypeMessagesRead         = "messages_read"
	TypeGroupMessageRecalled = "group_message_recalled"
	TypeGroupRead            = "group_read"
	TypeGroupMessageRead     = "group_message_read"
)

const (
	// maxCommitDelay 从取 created_at 到提交的上限，必须小于 SafeDelay
	maxCommitDelay = 4 * time.Second
	maxPayloadLen  = 1000 // sync_events.payload 的长度
	retention      = 30 * 24 * time.Hour
	// MaxPageSize 一次最多拉取的事件数
	MaxPageSize = 200
)

// 清理任务的参数，测试时替换
var (
	cleanupInterval = time.Hour
	cleanupBatch    = 5000
)

// ErrCommitTooSlow 写事件之后拖得太久。这时再提交，别的设备的游标可能已经越过它的 id，只能回滚。
var ErrCommitTooSlow = errors.New("同步事件提交超时，已回滚")

// Payload 事件内容，只放 id
type Payload map[string]interface{}

// Event 一条待写入的事件
type Event struct {
	UserID  int64 // 给谁
	Type    string
	Payload Payload
}

// Tx 数据修改和事件共用的事务。写事件必须是事务的最后一条语句。
type Tx struct {
	orm.TxOrmer
	stampedAt time.Time // 取 created_at 的时刻，零值表示没写事件
}

// WithTx 在一个事务里执行 fn，返回错误就回滚。fn 里不能做网络调用。
// 不用 orm 的 DoTx：它提交失败时只打日志、返回 nil，会让没落库的修改被当成成功。
func WithTx(fn func(tx *Tx) error) error {
	raw, err := orm.NewOrm().Begin()
	if err != nil {
		return err
	}
	defer func() { _ = raw.RollbackUnlessCommit() }()

	tx := &Tx{TxOrmer: raw}
	if err := fn(tx); err != nil {
		return err
	}
	if !tx.stampedAt.IsZero() && time.Since(tx.stampedAt) > maxCommitDelay {
		return ErrCommitTooSlow
	}
	return raw.Commit()
}

// AppendEvents 写入事件，多条合成一条 INSERT。events 为空时不执行任何语句。
func (tx *Tx) AppendEvents(events ...Event) error {
	if len(events) == 0 {
		return nil
	}
	args := make([]interface{}, 0, len(events)*5)
	payloads := make([]string, len(events))
	for i, e := range events {
		payload, err := encodePayload(e.Payload)
		if err != nil {
			return err
		}
		payloads[i] = payload
	}
	createdAt := tx.stamp()
	for i, e := range events {
		args = append(args, e.UserID, e.Type, payloads[i], createdAt, subMicros(createdAt))
	}
	_, err := tx.Raw(
		"INSERT INTO sync_events (user_id, type, payload, created_at) VALUES "+
			strings.TrimSuffix(strings.Repeat("(?, ?, ?, "+preciseTime+"),", len(events)), ","),
		args...,
	).Exec()
	return err
}

// AppendGroupEvent 给全体群成员各写一条相同的事件
func (tx *Tx) AppendGroupEvent(groupID int64, eventType string, p Payload) error {
	payload, err := encodePayload(p)
	if err != nil {
		return err
	}
	createdAt := tx.stamp()
	_, err = tx.Raw(
		`INSERT INTO sync_events (user_id, type, payload, created_at)
		 SELECT user_id, ?, ?, `+preciseTime+` FROM group_members WHERE group_id = ?`,
		eventType, payload, createdAt, subMicros(createdAt), groupID,
	).Exec()
	return err
}

// preciseTime 带毫秒的时间参数，占两个参数：时间本身、subMicros(时间)。
// ORM 把 time.Time 参数格式化到秒，直接传的话 DATETIME(3) 里存的毫秒永远是 0，水位会提前最多 1 秒。
const preciseTime = "DATE_ADD(?, INTERVAL ? MICROSECOND)"

// subMicros 不满一秒的部分，截到毫秒，单位微秒
func subMicros(t time.Time) int64 { return int64(t.Nanosecond()) / 1e6 * 1e3 }

func (tx *Tx) stamp() time.Time {
	tx.stampedAt = time.Now()
	return Now()
}

func encodePayload(p Payload) (string, error) {
	b, err := json.Marshal(p)
	if err != nil {
		return "", err
	}
	// 非严格模式的 MySQL 会静默截断，存进去的就不是合法 JSON 了
	if len(b) > maxPayloadLen {
		return "", fmt.Errorf("同步事件内容过长: %d 字节", len(b))
	}
	return string(b), nil
}

// Item 返回给客户端的事件
type Item struct {
	ID        int64           `json:"id"`
	Type      string          `json:"type"`
	Payload   json.RawMessage `json:"payload"`
	CreatedAt int64           `json:"created_at"`
}

// Page 一页事件
type Page struct {
	Events         []Item `json:"events"`
	NextAfterID    *int64 `json:"next_after_id,omitempty"`
	HasMore        bool   `json:"has_more"`
	MinAvailableID int64  `json:"min_available_id"`
}

// List 拉取该用户 id 大于 afterID 的事件，按 id 升序。afterID 为 nil 时不返回事件，只给出初始游标。
func List(userID int64, afterID *int64, limit int) (*Page, error) {
	now := Now()
	page := &Page{Events: []Item{}}

	// 全表水位必须先于事件查询：反过来的话，两次查询之间提交的事件会在水位以内却没有返回
	watermark, err := globalWatermark(now)
	if err != nil {
		return nil, err
	}
	page.NextAfterID = &watermark

	if afterID != nil {
		var rows []struct {
			ID        int64     `orm:"column(id)"`
			Type      string    `orm:"column(type)"`
			Payload   string    `orm:"column(payload)"`
			CreatedAt time.Time `orm:"column(created_at)"`
		}
		if _, err := orm.NewOrm().Raw(
			`SELECT id, type, payload, created_at FROM sync_events WHERE user_id = ? AND id > ? ORDER BY id ASC LIMIT ?`,
			userID, *afterID, limit+1, // 多取一条判断是否有更多
		).QueryRows(&rows); err != nil {
			return nil, err
		}
		if page.HasMore = len(rows) > limit; page.HasMore {
			rows = rows[:limit]
		}
		cursorRows := make([]Row, 0, len(rows))
		for _, r := range rows {
			page.Events = append(page.Events, Item{ID: r.ID, Type: r.Type, Payload: json.RawMessage(r.Payload), CreatedAt: r.CreatedAt.Unix()})
			cursorRows = append(cursorRows, Row{ID: r.ID, CreatedAt: r.CreatedAt})
		}
		// 没有更多时用全表水位：min_available_id 是全表的，30 天内没有自己事件的用户游标若一直不动，会被误判为过期
		if page.HasMore {
			page.NextAfterID = NextAfterID(cursorRows, now, SafeDelay)
		}
	}

	// 最后才取：清理任务可能在前面的查询之后删掉旧行，取早了客户端发现不了自己漏了事件
	if page.MinAvailableID, err = minAvailableID(); err != nil {
		return nil, err
	}
	return page, nil
}

// globalWatermark 全表的安全水位：早于 5 秒前的行里最大的 id；有行但都不满 5 秒取最小 id 减 1；空表取 0
func globalWatermark(now time.Time) (int64, error) {
	var id int64
	// 从主键末尾往回找，扫过的只有最近几秒的行；不指定索引时优化器可能走 created_at 扫出 30 天的数据再排序
	cutoff := now.Add(-SafeDelay)
	err := orm.NewOrm().Raw(
		`SELECT id FROM sync_events FORCE INDEX (PRIMARY) WHERE created_at < `+preciseTime+` ORDER BY id DESC LIMIT 1`, cutoff, subMicros(cutoff),
	).QueryRow(&id)
	if err == nil {
		return id, nil
	}
	if err != orm.ErrNoRows {
		return 0, err
	}
	minID, err := minAvailableID()
	if err != nil || minID == 0 {
		return 0, err
	}
	return minID - 1, nil
}

// minAvailableID 全表现存最小的 id，空表为 0
func minAvailableID() (int64, error) {
	var id int64
	err := orm.NewOrm().Raw(`SELECT COALESCE(MIN(id), 0) FROM sync_events`).QueryRow(&id)
	return id, err
}

// Cleanup 删除超过保留期的事件，返回删除的行数。
// id 最大的一行永远不删：表被清空后 min_available_id 会变回 0，离线很久的设备就发现不了自己的游标已经过期。
func Cleanup(ctx context.Context) (int64, error) {
	o := orm.NewOrm()
	var maxID, total int64
	if err := o.RawWithCtx(ctx, `SELECT COALESCE(MAX(id), 0) FROM sync_events`).QueryRow(&maxID); err != nil {
		return 0, err
	}
	before := Now().Add(-retention)
	for {
		// 从最旧的删起，中途停下时留下的仍是连续的一段，min_available_id 才可信
		result, err := o.RawWithCtx(ctx,
			`DELETE FROM sync_events WHERE created_at < ? AND id < ? ORDER BY created_at, id LIMIT ?`, before, maxID, cleanupBatch,
		).Exec()
		if err != nil {
			return total, err
		}
		n, err := result.RowsAffected()
		if err != nil {
			return total, err
		}
		if total += n; n == 0 {
			return total, nil
		}
	}
}

var cleanupTask struct {
	mu     sync.Mutex
	cancel context.CancelFunc
	done   chan struct{}
}

// StartCleanup 启动清理任务：立即清一次，之后每小时一次。已在运行时什么都不做，返回 false。
func StartCleanup() bool {
	cleanupTask.mu.Lock()
	defer cleanupTask.mu.Unlock()
	if cleanupTask.cancel != nil {
		return false
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	cleanupTask.cancel, cleanupTask.done = cancel, done
	interval := cleanupInterval
	utils.SafeGoResident("SyncEvent.cleanup", func() {
		defer close(done)
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for {
			if n, err := Cleanup(ctx); err != nil && ctx.Err() == nil {
				logs.Error("[SyncEvent] 清理过期事件失败: %v", err)
			} else if n > 0 {
				logs.Info("[SyncEvent] 已清理过期事件: count=%d", n)
			}
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
			}
		}
	})
	return true
}

// StopCleanup 停止清理任务并等它退出。没在运行时直接返回。
func StopCleanup() {
	cleanupTask.mu.Lock()
	defer cleanupTask.mu.Unlock()
	if cleanupTask.cancel == nil {
		return
	}
	cleanupTask.cancel()
	<-cleanupTask.done
	cleanupTask.cancel, cleanupTask.done = nil, nil
}
