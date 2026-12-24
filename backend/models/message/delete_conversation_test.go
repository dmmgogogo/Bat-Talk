// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package message

import (
	"testing"

	"github.com/beego/beego/v2/client/orm"
)

// 集成测试：删除整段对话要把双方的消息和送达状态都删掉，其他会话不受影响。
// 需 TEST_MYSQL_DSN，未设则跳过（复用 setupConvTestDB 的注册与跳过逻辑）。

func setupDeleteConvTestDB(t *testing.T) orm.Ormer {
	t.Helper()
	setupConvTestDB(t)
	o := orm.NewOrm()
	for _, stmt := range []string{
		`DROP TABLE IF EXISTS message_delivery_status`,
		`DROP TABLE IF EXISTS sync_events`,
		// 与 022 迁移一致
		`CREATE TABLE sync_events (
			id BIGINT AUTO_INCREMENT PRIMARY KEY, user_id BIGINT NOT NULL, type VARCHAR(32) NOT NULL,
			payload VARCHAR(1000) NOT NULL, created_at DATETIME(3) NOT NULL
		) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS messages`,
		`CREATE TABLE messages (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			conversation_id BIGINT NOT NULL,
			from_user_id BIGINT NOT NULL,
			to_user_id BIGINT NOT NULL
		) ENGINE=InnoDB`,
		`CREATE TABLE message_delivery_status (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			message_id BIGINT NOT NULL
		) ENGINE=InnoDB`,
		// 会话 1：双方各发了消息；会话 2：别的对话，不能被波及
		`INSERT INTO messages(id, conversation_id, from_user_id, to_user_id) VALUES
			(1, 1, 100, 200), (2, 1, 200, 100), (3, 1, 100, 200), (4, 2, 100, 300)`,
		`INSERT INTO message_delivery_status(message_id) VALUES (1), (2), (4)`,
	} {
		if _, err := o.Raw(stmt).Exec(); err != nil {
			t.Fatalf("初始化失败: %v\nSQL: %s", err, stmt)
		}
	}
	return o
}

func countRows(t *testing.T, o orm.Ormer, query string, args ...interface{}) int {
	t.Helper()
	var n int
	if err := o.Raw(query, args...).QueryRow(&n); err != nil {
		t.Fatalf("计数失败: %v", err)
	}
	return n
}

func TestDeleteAllMessagesInConversation_DeletesBothSides(t *testing.T) {
	o := setupDeleteConvTestDB(t)

	count, err := DeleteAllMessagesInConversation(1, 100, 200)
	if err != nil {
		t.Fatalf("删除失败: %v", err)
	}
	if count != 3 {
		t.Fatalf("应删除会话 1 的 3 条消息（双方各自发的都算）, got %d", count)
	}
	if n := countRows(t, o, `SELECT COUNT(*) FROM messages WHERE conversation_id = ?`, 1); n != 0 {
		t.Fatalf("会话 1 应不剩消息, got %d", n)
	}
	if n := countRows(t, o, `SELECT COUNT(*) FROM message_delivery_status WHERE message_id IN (1, 2)`); n != 0 {
		t.Fatalf("会话 1 的送达状态应一并删除, got %d", n)
	}
	if n := countRows(t, o, `SELECT COUNT(*) FROM messages WHERE conversation_id = ?`, 2); n != 1 {
		t.Fatalf("会话 2 不应受影响, got %d", n)
	}
	if n := countRows(t, o, `SELECT COUNT(*) FROM message_delivery_status WHERE message_id = 4`); n != 1 {
		t.Fatalf("会话 2 的送达状态不应受影响, got %d", n)
	}
}

// 旧版客户端的「为我和对方删除」只删我发的消息，对方发的保留（行为不能被新语义带偏）
func TestDeleteMyMessagesInConversation_OnlyMine(t *testing.T) {
	o := setupDeleteConvTestDB(t)

	count, err := DeleteMyMessagesInConversation(1, 100, 200)
	if err != nil {
		t.Fatalf("删除失败: %v", err)
	}
	if count != 2 {
		t.Fatalf("应只删用户 100 在会话 1 发的 2 条, got %d", count)
	}
	if n := countRows(t, o, `SELECT COUNT(*) FROM messages WHERE conversation_id = 1 AND from_user_id = 200`); n != 1 {
		t.Fatalf("对方发的消息应保留, got %d", n)
	}
	if n := countRows(t, o, `SELECT COUNT(*) FROM message_delivery_status WHERE message_id = 2`); n != 1 {
		t.Fatalf("对方消息的送达状态应保留, got %d", n)
	}
	if n := countRows(t, o, `SELECT COUNT(*) FROM messages WHERE conversation_id = 2`); n != 1 {
		t.Fatalf("会话 2 不应受影响, got %d", n)
	}
}
