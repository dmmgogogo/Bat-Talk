// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package social

import (
	"fmt"
	"os"
	"sort"
	"sync"
	"testing"

	"github.com/beego/beego/v2/client/orm"
	_ "github.com/go-sql-driver/mysql"
)

// 集成测试：验证增量同步（after_message_id 游标）不丢消息。
// 需要真实 MySQL，通过环境变量 TEST_MYSQL_DSN 提供，例如：
//
//	TEST_MYSQL_DSN='root@tcp(127.0.0.1:3307)/secure_chat_test?charset=utf8mb4&parseTime=true&loc=Local' go test ./models/social/
//
// 未设置时跳过。

var registerTestDB sync.Once

func setupSyncTestDB(t *testing.T) {
	t.Helper()

	dsn := os.Getenv("TEST_MYSQL_DSN")
	if dsn == "" {
		t.Skip("未设置 TEST_MYSQL_DSN，跳过 MySQL 集成测试")
	}

	registerTestDB.Do(func() {
		if err := orm.RegisterDataBase("default", "mysql", dsn); err != nil {
			t.Fatalf("注册测试数据库失败: %v", err)
		}
	})

	o := orm.NewOrm()
	// 与生产等价的最小表结构（sent_at 为秒级 DATETIME，与 ORM type(datetime) 一致）
	ddl := []string{
		`DROP TABLE IF EXISTS group_messages`,
		`DROP TABLE IF EXISTS group_members`,
		`DROP TABLE IF EXISTS users`,
		`CREATE TABLE users (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			username VARCHAR(50) NOT NULL,
			nickname VARCHAR(50) NOT NULL DEFAULT ''
		)`,
		`CREATE TABLE group_members (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			group_id BIGINT NOT NULL,
			user_id BIGINT NOT NULL,
			nickname VARCHAR(50) NOT NULL DEFAULT ''
		)`,
		`CREATE TABLE group_messages (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			group_id BIGINT NOT NULL,
			from_user_id BIGINT NOT NULL,
			message_type INT NOT NULL DEFAULT 1,
			ciphertext TEXT NOT NULL,
			message_key VARCHAR(100) NOT NULL UNIQUE,
			encrypted_metadata TEXT,
			is_recalled TINYINT(1) NOT NULL DEFAULT 0,
			sent_at DATETIME NOT NULL
		)`,
		`INSERT INTO users (id, username, nickname) VALUES (1, 'alice', '')`,
		`INSERT INTO group_members (group_id, user_id, nickname) VALUES (1, 1, '')`,
	}
	for _, stmt := range ddl {
		if _, err := o.Raw(stmt).Exec(); err != nil {
			t.Fatalf("初始化表结构失败: %v\nSQL: %s", err, stmt)
		}
	}
}

func insertSyncTestMessage(t *testing.T, id int64, sentAt string) {
	t.Helper()
	o := orm.NewOrm()
	_, err := o.Raw(
		`INSERT INTO group_messages (id, group_id, from_user_id, message_type, ciphertext, message_key, encrypted_metadata, is_recalled, sent_at)
		 VALUES (?, 1, 1, 1, 'cipher', ?, '', 0, ?)`,
		id, fmt.Sprintf("key-%d", id), sentAt,
	).Exec()
	if err != nil {
		t.Fatalf("插入测试消息失败: id=%d, err=%v", id, err)
	}
}

// TestIncrementalSyncDoesNotLoseMessages 模拟客户端增量同步循环：
// 从游标 after_message_id 开始反复拉取，每轮把游标推进到本批最大 id，直到拉空。
// 消息在同一秒内爆发（sent_at 秒级精度相同）、且存在 id 大但 sent_at 更早的消息
// （时钟回拨/并发写入）时，任何一条 id > 游标的消息都不允许被跳过。
func TestIncrementalSyncDoesNotLoseMessages(t *testing.T) {
	setupSyncTestDB(t)

	// id 1-2：游标之前的历史消息
	insertSyncTestMessage(t, 1, "2026-07-21 10:00:00")
	insertSyncTestMessage(t, 2, "2026-07-21 10:00:00")
	// id 3-24：同一秒内的刷屏消息（22 条 > 单页 limit 20）
	for id := int64(3); id <= 24; id++ {
		insertSyncTestMessage(t, id, "2026-07-21 10:00:00")
	}
	// id 25：id 最大但 sent_at 更早（写入乱序场景）
	insertSyncTestMessage(t, 25, "2026-07-21 09:59:59")

	const limit = 20
	cursor := int64(2)
	got := make(map[int64]bool)

	for i := 0; i < 10; i++ { // 防死循环上限
		batch, err := GetGroupMessages(1, limit, 0, cursor)
		if err != nil {
			t.Fatalf("增量拉取失败: %v", err)
		}
		if len(batch) == 0 {
			break
		}
		batchCursor := cursor
		for _, m := range batch {
			if m.ID <= batchCursor {
				t.Fatalf("返回了游标之前的消息: id=%d, cursor=%d", m.ID, batchCursor)
			}
			if got[m.ID] {
				t.Fatalf("消息重复返回: id=%d", m.ID)
			}
			got[m.ID] = true
			if m.ID > cursor {
				cursor = m.ID
			}
		}
	}

	var missing []int64
	for id := int64(3); id <= 25; id++ {
		if !got[id] {
			missing = append(missing, id)
		}
	}
	if len(missing) > 0 {
		sort.Slice(missing, func(i, j int) bool { return missing[i] < missing[j] })
		t.Fatalf("增量同步循环漏掉了消息（永久丢失）: %v", missing)
	}
}

// TestIncrementalSyncOrderedByID 增量同步结果必须按 id 升序返回，
// 游标推进（取本批最后一条/最大 id）才是安全的。
func TestIncrementalSyncOrderedByID(t *testing.T) {
	setupSyncTestDB(t)

	insertSyncTestMessage(t, 1, "2026-07-21 10:00:00")
	insertSyncTestMessage(t, 2, "2026-07-21 10:00:01")
	insertSyncTestMessage(t, 3, "2026-07-21 10:00:00") // id 3 的 sent_at 早于 id 2

	batch, err := GetGroupMessages(1, 10, 0, 1)
	if err != nil {
		t.Fatalf("增量拉取失败: %v", err)
	}
	if len(batch) != 2 {
		t.Fatalf("应返回 2 条, got %d", len(batch))
	}
	for i := 1; i < len(batch); i++ {
		if batch[i].ID <= batch[i-1].ID {
			t.Fatalf("增量结果未按 id 升序: %d 在 %d 之后", batch[i].ID, batch[i-1].ID)
		}
	}
}
