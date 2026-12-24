// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package message

import (
	"testing"

	"github.com/beego/beego/v2/client/orm"
)

// 集成测试：「只为我删除」的水位取会话当前最大消息 id、只升不降、只影响自己。
// 需 TEST_MYSQL_DSN，未设则跳过（复用 setupDeleteConvTestDB 的数据：会话 1 有消息 1~3，会话 2 有消息 4）。

func setupClearForUserTestDB(t *testing.T) orm.Ormer {
	t.Helper()
	o := setupDeleteConvTestDB(t)
	for _, stmt := range []string{
		`DROP TABLE IF EXISTS conversation_user_clears`,
		// 与 019 迁移一致
		`CREATE TABLE conversation_user_clears (
			conversation_id BIGINT NOT NULL,
			user_id BIGINT NOT NULL,
			cleared_up_to_message_id BIGINT NOT NULL DEFAULT 0,
			created_at DATETIME NOT NULL,
			updated_at DATETIME NOT NULL,
			PRIMARY KEY (conversation_id, user_id)
		) ENGINE=InnoDB`,
	} {
		if _, err := o.Raw(stmt).Exec(); err != nil {
			t.Fatalf("初始化失败: %v\nSQL: %s", err, stmt)
		}
	}
	return o
}

func mustClearedUpTo(t *testing.T, conversationID, userID int64) int64 {
	t.Helper()
	upTo, err := GetClearedUpTo(conversationID, userID)
	if err != nil {
		t.Fatalf("查询水位失败: %v", err)
	}
	return upTo
}

func TestClearConversationForUser_WatermarkIsConversationMax(t *testing.T) {
	setupClearForUserTestDB(t)

	upTo, err := ClearConversationForUser(1, 100)
	if err != nil {
		t.Fatalf("只为我删除失败: %v", err)
	}
	// 取的是会话 1 自己的最大 id 3，不是全表最大的 4
	if upTo != 3 {
		t.Fatalf("水位应为会话 1 的最大消息 id 3, got %d", upTo)
	}
	if got := mustClearedUpTo(t, 1, 100); got != 3 {
		t.Fatalf("落库的水位应为 3, got %d", got)
	}
	// 对方、以及我在别的会话里都不受影响：没有记录就是 0，看到全部消息（旧客户端也走这条）
	if got := mustClearedUpTo(t, 1, 200); got != 0 {
		t.Fatalf("对方的水位应为 0, got %d", got)
	}
	if got := mustClearedUpTo(t, 2, 100); got != 0 {
		t.Fatalf("会话 2 的水位应为 0, got %d", got)
	}
}

func TestClearConversationForUser_OnlyRises(t *testing.T) {
	o := setupClearForUserTestDB(t)

	if _, err := ClearConversationForUser(1, 100); err != nil {
		t.Fatalf("第一次删除失败: %v", err)
	}
	// 对方又发了一条，再删一次：水位跟着升到新的最大 id
	if _, err := o.Raw(`INSERT INTO messages(id, conversation_id, from_user_id, to_user_id) VALUES (5, 1, 200, 100)`).Exec(); err != nil {
		t.Fatalf("插入新消息失败: %v", err)
	}
	upTo, err := ClearConversationForUser(1, 100)
	if err != nil {
		t.Fatalf("第二次删除失败: %v", err)
	}
	if upTo != 5 {
		t.Fatalf("再次删除后水位应升到 5, got %d", upTo)
	}

	// 之后双方的消息被整段删掉，会话里没消息了（MAX 为空、COALESCE 成 0）：再删一次水位也不能退回 0
	if _, err := DeleteAllMessagesInConversation(1, 100, 200); err != nil {
		t.Fatalf("删除双方消息失败: %v", err)
	}
	upTo, err = ClearConversationForUser(1, 100)
	if err != nil {
		t.Fatalf("空会话删除失败: %v", err)
	}
	if upTo != 5 {
		t.Fatalf("水位只升不降，应仍为 5, got %d", upTo)
	}
}

func TestClearConversationForUser_EmptyConversation(t *testing.T) {
	setupClearForUserTestDB(t)

	// 会话 9 一条消息都没有：记 0，不报错
	upTo, err := ClearConversationForUser(9, 100)
	if err != nil {
		t.Fatalf("空会话删除失败: %v", err)
	}
	if upTo != 0 {
		t.Fatalf("空会话水位应为 0, got %d", upTo)
	}
}

// 新接口靠 CheckConversationAccess 挡越权：只有会话双方能通过，别人的会话、不存在的会话都不行
func TestCheckConversationAccess_OnlyParticipants(t *testing.T) {
	setupConvTestDB(t)

	mine, err := GetOrCreateConversation(100, 200)
	if err != nil {
		t.Fatalf("建会话失败: %v", err)
	}
	others, err := GetOrCreateConversation(300, 400)
	if err != nil {
		t.Fatalf("建会话失败: %v", err)
	}

	cases := []struct {
		name           string
		conversationID int64
		userID         int64
		want           bool
	}{
		{"会话一方", mine, 100, true},
		{"会话另一方", mine, 200, true},
		{"别人的会话（我在别处有会话）", others, 100, false},
		{"不存在的会话", 999999999, 100, false},
	}
	for _, tc := range cases {
		got, err := CheckConversationAccess(tc.conversationID, tc.userID)
		if err != nil {
			t.Fatalf("%s: 查询失败: %v", tc.name, err)
		}
		if got != tc.want {
			t.Fatalf("%s: want %v, got %v", tc.name, tc.want, got)
		}
	}
}
