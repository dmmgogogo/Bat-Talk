// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package social

import (
	"os"
	"testing"

	"github.com/beego/beego/v2/client/orm"
	_ "github.com/go-sql-driver/mysql"
)

// 集成测试：建群和成员上限（需真实 MySQL，TEST_MYSQL_DSN，未设置则跳过）。
//
//	TEST_MYSQL_DSN='root@tcp(127.0.0.1:3307)/secure_chat_test?charset=utf8mb4&parseTime=true&loc=Local' \
//	  go test ./models/social/ -run 'TestGroupJoin|TestCreateGroup'

func setupGroupJoinTestDB(t *testing.T) {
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
		"DROP TABLE IF EXISTS `groups`",
		`DROP TABLE IF EXISTS group_members`,
		"CREATE TABLE `groups` (" +
			"id BIGINT PRIMARY KEY AUTO_INCREMENT," +
			"group_name VARCHAR(100) NOT NULL DEFAULT ''," +
			"description TEXT," +
			"avatar VARCHAR(500)," +
			"owner_id BIGINT NOT NULL," +
			"max_members INT NOT NULL DEFAULT 500," +
			"is_private TINYINT(1) NOT NULL DEFAULT 0," +
			"invite_code VARCHAR(50) UNIQUE," +
			"settings TEXT," +
			"created_at DATETIME NOT NULL," +
			"updated_at DATETIME NOT NULL" +
			")",
		`CREATE TABLE group_members (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			group_id BIGINT NOT NULL,
			user_id BIGINT NOT NULL,
			role VARCHAR(20) NOT NULL DEFAULT 'member',
			nickname VARCHAR(100),
			joined_at DATETIME NOT NULL,
			muted_until DATETIME NULL,
			is_banned TINYINT(1) NOT NULL DEFAULT 0
		)`,
	}
	for _, stmt := range ddl {
		if _, err := o.Raw(stmt).Exec(); err != nil {
			t.Fatalf("初始化群组表失败: %v\nSQL: %s", err, stmt)
		}
	}
}

// TestCreateGroup_InviteCodeStaysNull 已停用的 invite_code 列有唯一索引，新群必须存 NULL，存空字符串第二个群就建不出来
func TestCreateGroup_InviteCodeStaysNull(t *testing.T) {
	setupGroupJoinTestDB(t)
	for _, private := range []bool{false, false, true} {
		if _, err := CreateGroup(1, "群", "", "", private); err != nil {
			t.Fatalf("连续建群失败: %v", err)
		}
	}
	var n int
	if err := orm.NewOrm().Raw("SELECT COUNT(*) FROM `groups` WHERE invite_code IS NULL").QueryRow(&n); err != nil || n != 3 {
		t.Fatalf("invite_code 为 NULL 的群 %d 个，应为 3，err=%v", n, err)
	}
}

// TestGroupJoin_UsesServerMaxMembers 老群的 max_members 是旧版客户端自选的值，
// 判满时应只看服务器上限 GroupMaxMembers，不采信该列。
func TestGroupJoin_UsesServerMaxMembers(t *testing.T) {
	setupGroupJoinTestDB(t)

	const owner, joiner = int64(1), int64(2)
	g, err := CreateGroup(owner, "老群", "", "", false)
	if err != nil {
		t.Fatalf("创建群失败: %v", err)
	}
	// 模拟旧版客户端把上限设成 1（群主已占满）
	if _, err := orm.NewOrm().Raw("UPDATE `groups` SET max_members=1 WHERE id=?", g.ID).Exec(); err != nil {
		t.Fatalf("改写 max_members 失败: %v", err)
	}
	if err := AddGroupMember(g.ID, joiner, RoleMember, ""); err != nil {
		t.Fatalf("未达服务器上限 %d 时应能加入: %v", GroupMaxMembers, err)
	}
}
