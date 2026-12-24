// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package social

import (
	"os"
	"testing"

	"github.com/beego/beego/v2/client/orm"
	_ "github.com/go-sql-driver/mysql"
)

// 集成测试：验证接受好友请求的越权校验（需真实 MySQL，TEST_MYSQL_DSN，未设置则跳过）。
//
//	TEST_MYSQL_DSN='root@tcp(127.0.0.1:3307)/secure_chat_test?charset=utf8mb4&parseTime=true&loc=Local' \
//	  go test ./models/social/ -run TestAcceptFriendRequest

func setupFriendshipTestDB(t *testing.T) orm.Ormer {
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
	ddl := []string{
		`DROP TABLE IF EXISTS friendships`,
		`CREATE TABLE friendships (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			user_id BIGINT NOT NULL,
			friend_id BIGINT NOT NULL,
			status VARCHAR(20) NOT NULL,
			initiator_id BIGINT NOT NULL,
			message TEXT,
			created_at DATETIME NOT NULL,
			updated_at DATETIME NOT NULL
		)`,
	}
	for _, stmt := range ddl {
		if _, err := o.Raw(stmt).Exec(); err != nil {
			t.Fatalf("初始化 friendships 表失败: %v\nSQL: %s", err, stmt)
		}
	}
	return o
}

func statusOf(t *testing.T, o orm.Ormer, userID, friendID int64) FriendshipStatus {
	t.Helper()
	f := &Friendship{}
	err := o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		One(f)
	if err != nil {
		t.Fatalf("查询好友关系失败: user=%d friend=%d err=%v", userID, friendID, err)
	}
	return f.Status
}

// TestAcceptFriendRequest_Authorization 覆盖：
// ① 被请求方可接受；② 发起方不能接受自己发的请求；
// ③ 被请求方重复接受（已 accepted）幂等成功；④ 发起方对已 accepted 关系接受仍被拒。
func TestAcceptFriendRequest_Authorization(t *testing.T) {
	o := setupFriendshipTestDB(t)

	const initiator, recipient = int64(1), int64(2)

	// ② 发起方不能接受自己发的请求
	if _, _, err := SendFriendRequest(initiator, recipient, "hi"); err != nil {
		t.Fatalf("发送好友请求失败: %v", err)
	}
	if _, err := AcceptFriendRequest(initiator, recipient); err != ErrFriendRequestNotAcceptable {
		t.Fatalf("发起方接受自己请求应返回 ErrFriendRequestNotAcceptable, got %v", err)
	}
	if s := statusOf(t, o, recipient, initiator); s != FriendshipPending {
		t.Fatalf("越权接受后状态不应改变, got %s", s)
	}

	// ① 被请求方可接受
	if _, err := AcceptFriendRequest(recipient, initiator); err != nil {
		t.Fatalf("被请求方接受应成功, got %v", err)
	}
	if s := statusOf(t, o, recipient, initiator); s != FriendshipAccepted {
		t.Fatalf("接受后正向状态应为 accepted, got %s", s)
	}
	if s := statusOf(t, o, initiator, recipient); s != FriendshipAccepted {
		t.Fatalf("接受后反向状态应为 accepted, got %s", s)
	}

	// ③ 被请求方重复接受（已 accepted）：幂等成功，不报错（双击/网络重试）
	if _, err := AcceptFriendRequest(recipient, initiator); err != nil {
		t.Fatalf("被请求方重复接受应幂等成功, got %v", err)
	}

	// ④ 发起方对已 accepted 关系接受：仍被拒（幂等只对接收方成立）
	if _, err := AcceptFriendRequest(initiator, recipient); err != ErrFriendRequestNotAcceptable {
		t.Fatalf("发起方接受已 accepted 关系应返回 ErrFriendRequestNotAcceptable, got %v", err)
	}
}
