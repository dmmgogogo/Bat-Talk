// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package social

import (
	"os"
	"testing"

	"github.com/beego/beego/v2/client/orm"
	_ "github.com/go-sql-driver/mysql"
)

// 多表写入事务测试：验证事务边界，第二步失败时第一步写入必须回滚、不留脏数据。
// 需要真实 MySQL，通过环境变量 TEST_MYSQL_DSN 提供，例如：
//
//	TEST_MYSQL_DSN='root@tcp(127.0.0.1:3307)/secure_chat_test?charset=utf8mb4&parseTime=true&loc=Local' go test ./models/social/
//
// 未设置时跳过。复用 group_message_sync_test.go 中的 registerTestDB(sync.Once) 避免重复注册。

func setupTxTestDB(t *testing.T) orm.Ormer {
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
	// 先删阻断表（带外键，必须先于父表删除），再重建各业务表。全部 InnoDB 以支持事务。
	ddl := []string{
		`DROP TABLE IF EXISTS tx_test_group_blocker`,
		`DROP TABLE IF EXISTS tx_test_gek_blocker`,
		`DROP TABLE IF EXISTS group_messages`,
		`DROP TABLE IF EXISTS group_members`,
		`DROP TABLE IF EXISTS group_encrypted_keys`,
		`DROP TABLE IF EXISTS friendships`,
		"DROP TABLE IF EXISTS `groups`",
		"CREATE TABLE `groups` (" +
			`id BIGINT PRIMARY KEY AUTO_INCREMENT,
			group_name VARCHAR(100) NOT NULL DEFAULT '',
			description TEXT,
			avatar VARCHAR(500),
			owner_id BIGINT NOT NULL,
			max_members INT NOT NULL DEFAULT 500,
			is_private TINYINT(1) NOT NULL DEFAULT 0,
			invite_code VARCHAR(50) UNIQUE,
			settings TEXT,
			created_at DATETIME NOT NULL,
			updated_at DATETIME NOT NULL
		) ENGINE=InnoDB`,
		`CREATE TABLE group_members (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			group_id BIGINT NOT NULL,
			user_id BIGINT NOT NULL,
			role VARCHAR(20) NOT NULL DEFAULT 'member',
			nickname VARCHAR(100),
			joined_at DATETIME NOT NULL,
			muted_until DATETIME NULL,
			is_banned TINYINT(1) NOT NULL DEFAULT 0
		) ENGINE=InnoDB`,
		`CREATE TABLE group_encrypted_keys (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			group_id BIGINT NOT NULL,
			user_id BIGINT NOT NULL,
			encrypted_key TEXT NOT NULL,
			distributor_user_id BIGINT NOT NULL,
			key_version INT NOT NULL DEFAULT 1,
			created_at DATETIME NOT NULL
		) ENGINE=InnoDB`,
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
		) ENGINE=InnoDB`,
		`CREATE TABLE friendships (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			user_id BIGINT NOT NULL,
			friend_id BIGINT NOT NULL,
			status VARCHAR(20) NOT NULL DEFAULT 'pending',
			initiator_id BIGINT NOT NULL,
			message TEXT,
			created_at DATETIME NOT NULL,
			updated_at DATETIME NOT NULL
		) ENGINE=InnoDB`,
	}
	for _, stmt := range ddl {
		if _, err := o.Raw(stmt).Exec(); err != nil {
			t.Fatalf("初始化表结构失败: %v\nSQL: %s", err, stmt)
		}
	}
	return o
}

func execTx(t *testing.T, o orm.Ormer, query string, args ...interface{}) {
	t.Helper()
	if _, err := o.Raw(query, args...).Exec(); err != nil {
		t.Fatalf("执行 SQL 失败: %v\nSQL: %s", err, query)
	}
}

func countTx(t *testing.T, o orm.Ormer, query string, args ...interface{}) int64 {
	t.Helper()
	var n int64
	if err := o.Raw(query, args...).QueryRow(&n); err != nil {
		t.Fatalf("统计查询失败: %v\nSQL: %s", err, query)
	}
	return n
}

// ============ CreateGroup ============

func TestCreateGroup_Commit(t *testing.T) {
	o := setupTxTestDB(t)

	group, err := CreateGroup(1, "正常群", "desc", "", false)
	if err != nil {
		t.Fatalf("CreateGroup 应成功, got err=%v", err)
	}
	if group == nil || group.ID == 0 {
		t.Fatalf("返回的 group.ID 应有效, got=%+v", group)
	}

	if n := countTx(t, o, "SELECT COUNT(*) FROM `groups` WHERE id=?", group.ID); n != 1 {
		t.Fatalf("groups 应有 1 行, got=%d", n)
	}
	if n := countTx(t, o, "SELECT COUNT(*) FROM `groups` WHERE id=? AND max_members=?", group.ID, GroupMaxMembers); n != 1 {
		t.Fatalf("成员上限应为服务器规定的 %d", GroupMaxMembers)
	}
	if n := countTx(t, o, "SELECT COUNT(*) FROM group_members WHERE group_id=? AND user_id=1 AND role='owner'", group.ID); n != 1 {
		t.Fatalf("群主成员应有 1 行, got=%d", n)
	}
}

func TestCreateGroup_RollbackOnMemberFailure(t *testing.T) {
	o := setupTxTestDB(t)

	// 制造第二步（插群主成员）失败：group_members.user_id 加唯一约束并预埋同 user_id 行。
	execTx(t, o, "ALTER TABLE group_members ADD CONSTRAINT uk_gm_uid UNIQUE (user_id)")
	execTx(t, o, "INSERT INTO group_members (group_id, user_id, role, joined_at, is_banned) VALUES (999, 1, 'member', NOW(), 0)")

	group, err := CreateGroup(1, "回滚群", "desc", "", false)
	if err == nil {
		t.Fatalf("CreateGroup 应因群主成员唯一键冲突失败, 但返回 nil error")
	}
	if group != nil {
		t.Fatalf("失败时应返回 nil group, got=%+v", group)
	}

	// 关键：群插入必须已回滚，不留孤儿群。
	if n := countTx(t, o, "SELECT COUNT(*) FROM `groups` WHERE owner_id=1"); n != 0 {
		t.Fatalf("群插入应已回滚(0 行), 却残留 %d 行孤儿群", n)
	}
	// 仅预埋的 1 行成员，无新增。
	if n := countTx(t, o, "SELECT COUNT(*) FROM group_members"); n != 1 {
		t.Fatalf("group_members 应仅剩预埋 1 行, got=%d", n)
	}
}

// ============ SendFriendRequest ============

func TestSendFriendRequest_Commit(t *testing.T) {
	o := setupTxTestDB(t)

	fr, _, err := SendFriendRequest(1, 2, "hi")
	if err != nil {
		t.Fatalf("SendFriendRequest 应成功, got err=%v", err)
	}
	if fr == nil || fr.UserID != 1 || fr.FriendID != 2 || fr.Status != FriendshipPending {
		t.Fatalf("返回的 friendship 不符预期, got=%+v", fr)
	}

	if n := countTx(t, o, "SELECT COUNT(*) FROM friendships WHERE user_id=1 AND friend_id=2 AND status='pending'"); n != 1 {
		t.Fatalf("正向好友记录应有 1 行, got=%d", n)
	}
	if n := countTx(t, o, "SELECT COUNT(*) FROM friendships WHERE user_id=2 AND friend_id=1 AND status='pending'"); n != 1 {
		t.Fatalf("反向好友记录应有 1 行, got=%d", n)
	}
}

func TestSendFriendRequest_RollbackOnReverseFailure(t *testing.T) {
	o := setupTxTestDB(t)

	// 制造第二步（插反向记录）失败：加唯一约束并预埋会与反向记录冲突的行。
	execTx(t, o, "ALTER TABLE friendships ADD CONSTRAINT uk_fs_pair UNIQUE (user_id, friend_id)")
	execTx(t, o, "INSERT INTO friendships (user_id, friend_id, status, initiator_id, message, created_at, updated_at) VALUES (2, 1, 'accepted', 2, '', NOW(), NOW())")

	fr, _, err := SendFriendRequest(1, 2, "hi")
	if err == nil {
		t.Fatalf("SendFriendRequest 应因反向记录唯一键冲突失败, 但返回 nil error")
	}
	if fr != nil {
		t.Fatalf("失败时应返回 nil friendship, got=%+v", fr)
	}

	// 关键：正向记录必须已回滚。
	if n := countTx(t, o, "SELECT COUNT(*) FROM friendships WHERE user_id=1 AND friend_id=2"); n != 0 {
		t.Fatalf("正向好友记录应已回滚(0 行), 却残留 %d 行", n)
	}
	// 仅预埋的反向记录保留，状态不应被篡改。
	if n := countTx(t, o, "SELECT COUNT(*) FROM friendships WHERE user_id=2 AND friend_id=1 AND status='accepted'"); n != 1 {
		t.Fatalf("预埋反向记录应保持不变, got=%d", n)
	}
}

// ============ DeleteGroup（解散群） ============

func seedGroupForDelete(t *testing.T, o orm.Ormer, groupID int64) {
	t.Helper()
	execTx(t, o, "INSERT INTO `groups` (id, group_name, owner_id, max_members, is_private, invite_code, created_at, updated_at) VALUES (?, 'dg', 10, 500, 0, ?, NOW(), NOW())", groupID, "code-"+itoa(groupID))
	execTx(t, o, "INSERT INTO group_members (group_id, user_id, role, joined_at, is_banned) VALUES (?, 10, 'owner', NOW(), 0)", groupID)
	execTx(t, o, "INSERT INTO group_encrypted_keys (group_id, user_id, encrypted_key, distributor_user_id, key_version, created_at) VALUES (?, 10, 'k', 10, 1, NOW())", groupID)
	execTx(t, o, "INSERT INTO group_messages (group_id, from_user_id, message_type, ciphertext, message_key, is_recalled, sent_at) VALUES (?, 10, 1, 'c', ?, 0, NOW())", groupID, "mk-"+itoa(groupID))
}

func TestDeleteGroup_Commit(t *testing.T) {
	o := setupTxTestDB(t)

	const gid = 7000
	seedGroupForDelete(t, o, gid)

	if err := DeleteGroup(gid); err != nil {
		t.Fatalf("DeleteGroup 应成功, got err=%v", err)
	}

	for _, tbl := range []string{"`groups`", "group_members", "group_encrypted_keys", "group_messages"} {
		col := "id"
		if tbl != "`groups`" {
			col = "group_id"
		}
		if n := countTx(t, o, "SELECT COUNT(*) FROM "+tbl+" WHERE "+col+"=?", gid); n != 0 {
			t.Fatalf("%s 应被清空(0 行), got=%d", tbl, n)
		}
	}
}

func TestDeleteGroup_RollbackOnFailure(t *testing.T) {
	o := setupTxTestDB(t)

	const gid = 7001
	seedGroupForDelete(t, o, gid)

	// 制造最后一步（删 groups）失败：建外键阻断表引用该群，RESTRICT 阻止删除。
	execTx(t, o, "CREATE TABLE tx_test_group_blocker (id BIGINT PRIMARY KEY AUTO_INCREMENT, group_id BIGINT, CONSTRAINT fk_blk_group FOREIGN KEY (group_id) REFERENCES `groups`(id)) ENGINE=InnoDB")
	execTx(t, o, "INSERT INTO tx_test_group_blocker (group_id) VALUES (?)", gid)

	if err := DeleteGroup(gid); err == nil {
		t.Fatalf("DeleteGroup 应因外键约束失败, 但返回 nil error")
	}

	// 关键：前三张表的删除必须已回滚，不能删一半。
	checks := map[string]string{
		"group_members":        "group_id",
		"group_encrypted_keys": "group_id",
		"group_messages":       "group_id",
		"`groups`":             "id",
	}
	for tbl, col := range checks {
		if n := countTx(t, o, "SELECT COUNT(*) FROM "+tbl+" WHERE "+col+"=?", gid); n != 1 {
			t.Fatalf("%s 删除应已回滚(应剩 1 行), got=%d", tbl, n)
		}
	}
}

// ============ RemoveGroupMemberAndKey（退群/被踢） ============

func TestRemoveGroupMemberAndKey_Commit(t *testing.T) {
	o := setupTxTestDB(t)

	const gid, uid = 8000, 20
	execTx(t, o, "INSERT INTO group_members (group_id, user_id, role, joined_at, is_banned) VALUES (?, ?, 'member', NOW(), 0)", gid, uid)
	execTx(t, o, "INSERT INTO group_encrypted_keys (group_id, user_id, encrypted_key, distributor_user_id, key_version, created_at) VALUES (?, ?, 'k', 1, 1, NOW())", gid, uid)

	if err := RemoveGroupMemberAndKey(gid, uid); err != nil {
		t.Fatalf("RemoveGroupMemberAndKey 应成功, got err=%v", err)
	}

	if n := countTx(t, o, "SELECT COUNT(*) FROM group_members WHERE group_id=? AND user_id=?", gid, uid); n != 0 {
		t.Fatalf("成员应被移除(0 行), got=%d", n)
	}
	if n := countTx(t, o, "SELECT COUNT(*) FROM group_encrypted_keys WHERE group_id=? AND user_id=?", gid, uid); n != 0 {
		t.Fatalf("成员密钥应被清理(0 行), got=%d", n)
	}
}

func TestRemoveGroupMemberAndKey_RollbackOnKeyFailure(t *testing.T) {
	o := setupTxTestDB(t)

	const gid, uid, keyID = 8001, 21, 8500
	execTx(t, o, "INSERT INTO group_members (group_id, user_id, role, joined_at, is_banned) VALUES (?, ?, 'member', NOW(), 0)", gid, uid)
	execTx(t, o, "INSERT INTO group_encrypted_keys (id, group_id, user_id, encrypted_key, distributor_user_id, key_version, created_at) VALUES (?, ?, ?, 'k', 1, 1, NOW())", keyID, gid, uid)

	// 制造第二步（删密钥）失败：外键阻断表引用该密钥行。
	execTx(t, o, "CREATE TABLE tx_test_gek_blocker (id BIGINT PRIMARY KEY AUTO_INCREMENT, gek_id BIGINT, CONSTRAINT fk_blk_gek FOREIGN KEY (gek_id) REFERENCES group_encrypted_keys(id)) ENGINE=InnoDB")
	execTx(t, o, "INSERT INTO tx_test_gek_blocker (gek_id) VALUES (?)", keyID)

	if err := RemoveGroupMemberAndKey(gid, uid); err == nil {
		t.Fatalf("RemoveGroupMemberAndKey 应因外键约束失败, 但返回 nil error")
	}

	// 关键：成员删除必须已回滚（成员仍在），密钥也仍在。
	if n := countTx(t, o, "SELECT COUNT(*) FROM group_members WHERE group_id=? AND user_id=?", gid, uid); n != 1 {
		t.Fatalf("成员删除应已回滚(应剩 1 行), got=%d", n)
	}
	if n := countTx(t, o, "SELECT COUNT(*) FROM group_encrypted_keys WHERE group_id=? AND user_id=?", gid, uid); n != 1 {
		t.Fatalf("密钥应保持存在(1 行), got=%d", n)
	}
}

// itoa 简单整数转字符串（避免引入 strconv 仅为拼接测试数据）
func itoa(n int64) string {
	if n == 0 {
		return "0"
	}
	neg := n < 0
	if neg {
		n = -n
	}
	var buf [20]byte
	i := len(buf)
	for n > 0 {
		i--
		buf[i] = byte('0' + n%10)
		n /= 10
	}
	if neg {
		i--
		buf[i] = '-'
	}
	return string(buf[i:])
}
