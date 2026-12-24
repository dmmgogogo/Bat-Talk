// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package message

import (
	"os"
	"sync"
	"testing"

	"github.com/beego/beego/v2/client/orm"
	_ "github.com/go-sql-driver/mysql"
)

// 集成测试：验证 GetOrCreateConversation 规范化 + 唯一索引下并发不建重复会话。
// 需 TEST_MYSQL_DSN，未设则跳过。

var convTestOnce sync.Once

func setupConvTestDB(t *testing.T) {
	t.Helper()
	dsn := os.Getenv("TEST_MYSQL_DSN")
	if dsn == "" {
		t.Skip("未设置 TEST_MYSQL_DSN，跳过会话并发测试")
	}
	convTestOnce.Do(func() {
		if err := orm.RegisterDataBase("default", "mysql", dsn); err != nil {
			t.Fatalf("注册测试库失败: %v", err)
		}
	})
	o := orm.NewOrm()
	for _, stmt := range []string{
		`DROP TABLE IF EXISTS conversations`,
		// 与生产等价：带 (user_1_id, user_2_id) 唯一索引
		`CREATE TABLE conversations (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			user_1_id BIGINT NOT NULL,
			user_2_id BIGINT NOT NULL,
			last_message_id BIGINT NULL,
			last_message_at DATETIME NULL,
			is_pinned TINYINT(1) NOT NULL DEFAULT 0,
			is_muted TINYINT(1) NOT NULL DEFAULT 0,
			created_at DATETIME NOT NULL,
			updated_at DATETIME NOT NULL,
			UNIQUE KEY uk_conversations_pair (user_1_id, user_2_id)
		) ENGINE=InnoDB`,
	} {
		if _, err := o.Raw(stmt).Exec(); err != nil {
			t.Fatalf("建表失败: %v\nSQL: %s", err, stmt)
		}
	}
}

func convCount(t *testing.T) int {
	t.Helper()
	var n int
	if err := orm.NewOrm().Raw(`SELECT COUNT(*) FROM conversations`).QueryRow(&n); err != nil {
		t.Fatalf("计数失败: %v", err)
	}
	return n
}

// TestGetOrCreateConversation_NormalizedIdempotent 乱序传入同一对用户应复用同一条会话。
func TestGetOrCreateConversation_NormalizedIdempotent(t *testing.T) {
	setupConvTestDB(t)

	id1, err := GetOrCreateConversation(3, 5)
	if err != nil {
		t.Fatalf("首次创建失败: %v", err)
	}
	id2, err := GetOrCreateConversation(5, 3) // 反序
	if err != nil {
		t.Fatalf("反序调用失败: %v", err)
	}
	if id1 != id2 {
		t.Fatalf("乱序传入应复用同一会话: id1=%d id2=%d", id1, id2)
	}
	if c := convCount(t); c != 1 {
		t.Fatalf("应只建一条会话, got %d", c)
	}
}

// TestGetOrCreateConversation_Concurrent 并发（正反序混合）创建同一对用户会话，只应有一条。
func TestGetOrCreateConversation_Concurrent(t *testing.T) {
	setupConvTestDB(t)

	const N = 30
	var wg sync.WaitGroup
	ids := make([]int64, N)
	errs := make([]error, N)
	for i := 0; i < N; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			a, b := int64(7), int64(9)
			if idx%2 == 0 {
				a, b = b, a // 一半反序
			}
			ids[idx], errs[idx] = GetOrCreateConversation(a, b)
		}(i)
	}
	wg.Wait()

	for i, err := range errs {
		if err != nil {
			t.Fatalf("并发第 %d 次出错: %v", i, err)
		}
	}
	var cnt int
	orm.NewOrm().Raw(`SELECT COUNT(*) FROM conversations WHERE user_1_id=7 AND user_2_id=9`).QueryRow(&cnt)
	if cnt != 1 {
		t.Fatalf("并发建同一对会话应只有一条, got %d", cnt)
	}
	// 所有返回的 id 应指向同一条
	for i, id := range ids {
		if id != ids[0] {
			t.Fatalf("并发返回的会话 id 不一致: ids[0]=%d ids[%d]=%d", ids[0], i, id)
		}
	}
}
