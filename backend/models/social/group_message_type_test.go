// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package social

import (
	"errors"
	"fmt"
	"testing"

	"github.com/beego/beego/v2/client/orm"
)

// 集成测试：群系统通知（type 6）只能由服务端 CreateSystemNotice 生成。
// 客户端只看 system_notice 字段就把消息渲染成居中的系统提示，
// 如果成员自己能发 type 6，就能伪造「XX 被移出了群组」之类的通知。
// 复用 group_message_sync_test.go 的 setupSyncTestDB（需 TEST_MYSQL_DSN，未设置时跳过）。

func countGroupMessagesByType(t *testing.T, messageType int) int {
	t.Helper()
	var n int
	if err := orm.NewOrm().Raw(
		`SELECT COUNT(*) FROM group_messages WHERE message_type = ?`, messageType,
	).QueryRow(&n); err != nil {
		t.Fatalf("统计消息失败: %v", err)
	}
	return n
}

// TestCreateGroupMessageRejectsSystemType 成员发 type 6 必须被拒，且不落库
func TestCreateGroupMessageRejectsSystemType(t *testing.T) {
	setupSyncTestDB(t)

	forged := []byte(`{"action":"kicked","name":"bob","operator":"alice"}`)
	msg, err := CreateGroupMessage(1, 1, MessageTypeSystem, forged, "forged-system-notice", nil)
	if !errors.Is(err, ErrSystemMessageNotAllowed) {
		t.Fatalf("成员发 type 6 应返回 ErrSystemMessageNotAllowed，实际 err=%v", err)
	}
	if msg != nil {
		t.Fatalf("被拒时不应返回消息，实际 id=%d", msg.ID)
	}
	if n := countGroupMessagesByType(t, MessageTypeSystem); n != 0 {
		t.Fatalf("type 6 不应落库，实际 %d 条", n)
	}

	// 服务端自己的系统通知不受影响
	if err := CreateSystemNotice(1, `{"action":"joined","name":"bob"}`); err != nil {
		t.Fatalf("服务端生成系统通知失败: %v", err)
	}
	if n := countGroupMessagesByType(t, MessageTypeSystem); n != 1 {
		t.Fatalf("服务端系统通知应落库 1 条，实际 %d 条", n)
	}
}

// TestCreateGroupMessageAcceptsClientTypes 客户端正常会发的类型照常落库
func TestCreateGroupMessageAcceptsClientTypes(t *testing.T) {
	setupSyncTestDB(t)

	// 1 文本、2 图片、3 视频、4 文件、5 语音、7 贴纸
	for _, messageType := range []int{1, 2, 3, 4, 5, 7} {
		msg, err := CreateGroupMessage(1, 1, messageType, []byte("cipher"), fmt.Sprintf("client-type-%d", messageType), nil)
		if err != nil {
			t.Fatalf("type %d 发送失败: %v", messageType, err)
		}
		var stored int
		if err := orm.NewOrm().Raw(
			`SELECT message_type FROM group_messages WHERE id = ?`, msg.ID,
		).QueryRow(&stored); err != nil {
			t.Fatalf("查询 type %d 消息失败: %v", messageType, err)
		}
		if stored != messageType {
			t.Fatalf("落库类型应为 %d，实际 %d", messageType, stored)
		}
	}
}
