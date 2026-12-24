// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package social

import (
	"os"
	"testing"

	"github.com/beego/beego/v2/client/orm"
	_ "github.com/go-sql-driver/mysql"
)

// 集成测试：验证 N+1 优化后 model 层函数返回的条数/字段/顺序与优化前一致。
// 需真实 MySQL，通过 TEST_MYSQL_DSN 提供，未设置则跳过：
//
//	TEST_MYSQL_DSN='root@tcp(127.0.0.1:3307)/secure_chat_test?charset=utf8mb4&parseTime=true&loc=Local' \
//	  go test ./models/social/ -run 'GetUserGroups|MemberCounts|UnreadGroupMessagesCounts'

func setupNPlus1TestDB(t *testing.T) {
	t.Helper()

	dsn := os.Getenv("TEST_MYSQL_DSN")
	if dsn == "" {
		t.Skip("未设置 TEST_MYSQL_DSN，跳过 MySQL 集成测试")
	}

	// registerTestDB 复用同包 group_message_sync_test.go 中的 sync.Once
	registerTestDB.Do(func() {
		if err := orm.RegisterDataBase("default", "mysql", dsn); err != nil {
			t.Fatalf("注册测试数据库失败: %v", err)
		}
	})

	o := orm.NewOrm()
	ddl := []string{
		"DROP TABLE IF EXISTS group_message_read_status",
		"DROP TABLE IF EXISTS group_messages",
		"DROP TABLE IF EXISTS group_members",
		"DROP TABLE IF EXISTS `groups`",
		"DROP TABLE IF EXISTS users",
		`CREATE TABLE users (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			username VARCHAR(50) NOT NULL,
			nickname VARCHAR(50) NOT NULL DEFAULT '',
			avatar_url VARCHAR(255) NOT NULL DEFAULT ''
		) ENGINE=InnoDB`,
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
			") ENGINE=InnoDB",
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
		`CREATE TABLE group_message_read_status (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			group_id BIGINT NOT NULL,
			message_id BIGINT NOT NULL,
			user_id BIGINT NOT NULL,
			read_at DATETIME NOT NULL
		) ENGINE=InnoDB`,
	}
	for _, stmt := range ddl {
		if _, err := o.Raw(stmt).Exec(); err != nil {
			t.Fatalf("初始化表结构失败: %v\nSQL: %s", err, stmt)
		}
	}
}

// seedGroupsAndMembers 造数：
// - groups 1,2,3 owner=10；group 4 owner=99
// - 用户 1 的成员记录按 gm.id 递增依次为 group 1、group 3、group 2（乱序 group_id，验证顺序取决于 gm.id）
// - 用户 1 在 group 4 的成员记录 is_banned=1（必须被排除）
// - group 1 额外有成员 2、3；group 2 额外有成员 2（正常）与成员 5（banned）
func seedGroupsAndMembers(t *testing.T) {
	t.Helper()
	o := orm.NewOrm()
	stmts := []string{
		`INSERT INTO users(id,username,nickname,avatar_url) VALUES
			(1,'u1','',''),(2,'u2','',''),(3,'u3','',''),(5,'u5','',''),(10,'owner','',''),(99,'other','','')`,
		"INSERT INTO `groups`(id,group_name,description,avatar,owner_id,max_members,is_private,invite_code,created_at,updated_at) VALUES" +
			"(1,'G1','desc1','av1',10,500,0,'ic1','2026-01-01 00:00:00','2026-01-01 00:00:00')," +
			"(2,'G2','desc2','av2',10,300,1,'ic2','2026-01-02 00:00:00','2026-01-02 00:00:00')," +
			"(3,'G3','desc3','av3',10,500,0,'ic3','2026-01-03 00:00:00','2026-01-03 00:00:00')," +
			"(4,'G4','desc4','av4',99,500,0,'ic4','2026-01-04 00:00:00','2026-01-04 00:00:00')",
		// 用户 1 的成员记录：gm.id=1->g1, gm.id=2->g3, gm.id=3->g2, gm.id=4->g4(banned)
		`INSERT INTO group_members(group_id,user_id,role,joined_at,is_banned) VALUES
			(1,1,'owner','2026-01-01 00:00:00',0),
			(3,1,'member','2026-01-03 00:00:00',0),
			(2,1,'member','2026-01-02 00:00:00',0),
			(4,1,'member','2026-01-04 00:00:00',1)`,
		// 其他成员影响 member_count
		`INSERT INTO group_members(group_id,user_id,role,joined_at,is_banned) VALUES
			(1,2,'member','2026-01-01 00:00:00',0),
			(1,3,'member','2026-01-01 00:00:00',0),
			(2,2,'member','2026-01-02 00:00:00',0),
			(2,5,'member','2026-01-02 00:00:00',1)`,
	}
	for _, s := range stmts {
		if _, err := o.Raw(s).Exec(); err != nil {
			t.Fatalf("seed 失败: %v\nSQL: %s", err, s)
		}
	}
}

// TestGetUserGroups_JoinPreservesOrderAndFields 验证 GetUserGroups 从 N+1 改为一次 JOIN 后：
// 条数、字段值、顺序（按 group_members 遍历顺序 = gm.id 升序）与旧实现完全一致。
func TestGetUserGroups_JoinPreservesOrderAndFields(t *testing.T) {
	setupNPlus1TestDB(t)
	seedGroupsAndMembers(t)

	groups, err := GetUserGroups(1)
	if err != nil {
		t.Fatalf("GetUserGroups 出错: %v", err)
	}

	// 条数：3（排除 banned 的 g4）
	if len(groups) != 3 {
		t.Fatalf("应返回 3 个群, got %d", len(groups))
	}

	// 顺序：gm.id 升序 -> group 1, 3, 2
	wantOrder := []int64{1, 3, 2}
	for i, want := range wantOrder {
		if groups[i].ID != want {
			t.Fatalf("顺序错误: 第 %d 个应为群 %d, got %d", i, want, groups[i].ID)
		}
	}

	// 字段值逐一校验（以 group 2 为例，覆盖非默认字段）
	var g2 *Group
	for _, g := range groups {
		if g.ID == 2 {
			g2 = g
		}
	}
	if g2 == nil {
		t.Fatal("结果中缺少 group 2")
	}
	if g2.GroupName != "G2" || g2.Description != "desc2" || g2.Avatar != "av2" ||
		g2.OwnerID != 10 || g2.MaxMembers != 300 || !g2.IsPrivate {
		t.Fatalf("group 2 字段不匹配: %+v", g2)
	}

	// 等价性：用旧实现（先查 group_members 无显式排序，再逐个 GetGroupByID）重建结果，
	// 断言与新 JOIN 实现的 ID 顺序完全一致，证明「结果不变」。
	oldIDs := legacyGetUserGroupIDs(t, 1)
	if len(oldIDs) != len(groups) {
		t.Fatalf("新旧条数不一致: old=%d new=%d", len(oldIDs), len(groups))
	}
	for i := range oldIDs {
		if oldIDs[i] != groups[i].ID {
			t.Fatalf("新旧顺序不一致: idx=%d old=%d new=%d", i, oldIDs[i], groups[i].ID)
		}
	}
}

// legacyGetUserGroupIDs 复刻优化前 GetUserGroups 的算法（N+1），用于等价性对照。
func legacyGetUserGroupIDs(t *testing.T, userID int64) []int64 {
	t.Helper()
	o := orm.NewOrm()
	var members []*GroupMember
	if _, err := o.QueryTable(new(GroupMember)).
		Filter("user_id", userID).
		Filter("is_banned", false).
		All(&members); err != nil {
		t.Fatalf("legacy 查询成员失败: %v", err)
	}
	var ids []int64
	for _, m := range members {
		g, err := GetGroupByID(m.GroupID)
		if err != nil {
			continue
		}
		ids = append(ids, g.ID)
	}
	return ids
}

// TestGetGroupMemberCounts_MatchesPerGroup 验证批量成员数聚合与逐群 GetGroupMemberCount 完全一致。
func TestGetGroupMemberCounts_MatchesPerGroup(t *testing.T) {
	setupNPlus1TestDB(t)
	seedGroupsAndMembers(t)

	ids := []int64{1, 3, 2}
	batch := GetGroupMemberCounts(ids)

	for _, id := range ids {
		want := GetGroupMemberCount(id)
		if batch[id] != want {
			t.Fatalf("群 %d 成员数不一致: batch=%d perGroup=%d", id, batch[id], want)
		}
	}
	// 具体值校验：g1=3, g2=2(排除 banned 的成员5), g3=1
	if batch[1] != 3 || batch[2] != 2 || batch[3] != 1 {
		t.Fatalf("成员数具体值不符: %+v", batch)
	}
	// 不存在/无成员的群 -> map 取零值 0（与 GetGroupMemberCount 出错返回 0 一致）
	if batch[999] != 0 {
		t.Fatalf("不存在的群应为 0, got %d", batch[999])
	}
	// 空输入安全
	if got := GetGroupMemberCounts(nil); len(got) != 0 {
		t.Fatalf("空输入应返回空 map, got %+v", got)
	}
}

// TestGetUnreadGroupMessagesCounts_MatchesPerGroup 验证批量未读数聚合与逐群 GetUnreadGroupMessagesCount 完全一致。
func TestGetUnreadGroupMessagesCounts_MatchesPerGroup(t *testing.T) {
	setupNPlus1TestDB(t)
	seedGroupsAndMembers(t)

	o := orm.NewOrm()
	// 群消息：
	// g1: m101(来自2) m102(来自3) m103(来自1自己,排除) m104(系统type6,排除) m105(recalled,排除)
	// g2: m201 m202 (均来自2)
	// g3: 无消息
	seedMsgs := `INSERT INTO group_messages(id,group_id,from_user_id,message_type,ciphertext,message_key,is_recalled,sent_at) VALUES
		(101,1,2,1,'x','m101',0,'2026-02-01 00:00:00'),
		(102,1,3,1,'x','m102',0,'2026-02-01 00:00:01'),
		(103,1,1,1,'x','m103',0,'2026-02-01 00:00:02'),
		(104,1,2,6,'x','m104',0,'2026-02-01 00:00:03'),
		(105,1,2,1,'x','m105',1,'2026-02-01 00:00:04'),
		(201,2,2,1,'x','m201',0,'2026-02-02 00:00:00'),
		(202,2,2,1,'x','m202',0,'2026-02-02 00:00:01')`
	if _, err := o.Raw(seedMsgs).Exec(); err != nil {
		t.Fatalf("seed 群消息失败: %v", err)
	}
	// 用户 1 已读 m101（g1）
	if _, err := o.Raw(`INSERT INTO group_message_read_status(group_id,message_id,user_id,read_at) VALUES (1,101,1,'2026-02-01 01:00:00')`).Exec(); err != nil {
		t.Fatalf("seed 已读失败: %v", err)
	}

	ids := []int64{1, 3, 2}
	batch := GetUnreadGroupMessagesCounts(ids, 1)

	for _, id := range ids {
		want, err := GetUnreadGroupMessagesCount(id, 1)
		if err != nil {
			t.Fatalf("GetUnreadGroupMessagesCount(%d) 出错: %v", id, err)
		}
		if batch[id] != want {
			t.Fatalf("群 %d 未读数不一致: batch=%d perGroup=%d", id, batch[id], want)
		}
	}
	// 具体值：g1=1(仅 m102), g2=2, g3=0（无消息，map 无该键取零值）
	if batch[1] != 1 || batch[2] != 2 || batch[3] != 0 {
		t.Fatalf("未读数具体值不符: %+v", batch)
	}
	if got := GetUnreadGroupMessagesCounts(nil, 1); len(got) != 0 {
		t.Fatalf("空输入应返回空 map, got %+v", got)
	}
}

// TestGetUnreadGroupMessagesCounts_MismatchedReadRecord 钉死批量未读与逐群版在
// "跨群错配已读记录"下的一致性：已读记录 group_id=2 但 message_id 实属群 1
// （可经未校验的 mark-read 接口造出）。旧 group_id IN(集合) 实现会把该记录
// 误判为群 1 消息已读而少算；正确实现（NOT EXISTS 关联 gm.group_id）应与逐群版一致。
func TestGetUnreadGroupMessagesCounts_MismatchedReadRecord(t *testing.T) {
	setupNPlus1TestDB(t)
	seedGroupsAndMembers(t)

	o := orm.NewOrm()
	// 群 1 两条来自他人的未读消息
	if _, err := o.Raw(`INSERT INTO group_messages(id,group_id,from_user_id,message_type,ciphertext,message_key,is_recalled,sent_at) VALUES
		(101,1,2,1,'x','mm101',0,'2026-02-01 00:00:00'),
		(102,1,2,1,'x','mm102',0,'2026-02-01 00:00:01')`).Exec(); err != nil {
		t.Fatalf("seed 群消息失败: %v", err)
	}
	// 错配已读记录：group_id=2，但 message_id=101 实属群 1
	if _, err := o.Raw(`INSERT INTO group_message_read_status(group_id,message_id,user_id,read_at)
		VALUES (2,101,1,'2026-02-01 01:00:00')`).Exec(); err != nil {
		t.Fatalf("seed 错配已读失败: %v", err)
	}

	batch := GetUnreadGroupMessagesCounts([]int64{1, 2}, 1)
	want, err := GetUnreadGroupMessagesCount(1, 1)
	if err != nil {
		t.Fatalf("单群查询出错: %v", err)
	}
	if batch[1] != want {
		t.Fatalf("错配已读记录下批量与逐群不一致: batch=%d perGroup=%d（旧 group_id IN 实现会少算）", batch[1], want)
	}
	// 错配记录 group_id=2 ≠ 消息真实群 1，不生效 → m101、m102 均算未读
	if batch[1] != 2 {
		t.Fatalf("群 1 应有 2 条未读（错配已读不生效）, got %d", batch[1])
	}
}

// TestGetGroupLastMessageTimes 群列表按活跃度排序用：取各群最后一条聊天消息时间，
// 系统通知（type 6）不算；撤回的、自己发的照算；没有聊天消息的群不在结果里。
func TestGetGroupLastMessageTimes(t *testing.T) {
	setupNPlus1TestDB(t)
	seedGroupsAndMembers(t)

	o := orm.NewOrm()
	// g1: 最后一条是系统通知(00:00:09)，其前的已撤回消息(00:00:05) 才是最后一条聊天消息
	// g2: 两条普通消息，最后 2026-02-02 00:00:01
	// g3: 只有系统通知 → 视为没有聊天消息
	if _, err := o.Raw(`INSERT INTO group_messages(id,group_id,from_user_id,message_type,ciphertext,message_key,is_recalled,sent_at) VALUES
		(101,1,2,1,'x','lt101',0,'2026-02-01 00:00:00'),
		(102,1,1,1,'x','lt102',1,'2026-02-01 00:00:05'),
		(103,1,2,6,'x','lt103',0,'2026-02-01 00:00:09'),
		(201,2,2,1,'x','lt201',0,'2026-02-02 00:00:00'),
		(202,2,3,1,'x','lt202',0,'2026-02-02 00:00:01'),
		(301,3,2,6,'x','lt301',0,'2026-02-03 00:00:00')`).Exec(); err != nil {
		t.Fatalf("seed 群消息失败: %v", err)
	}

	got := GetGroupLastMessageTimes([]int64{1, 2, 3})
	want := map[int64]string{
		1: "2026-02-01 00:00:05",
		2: "2026-02-02 00:00:01",
	}
	if len(got) != len(want) {
		t.Fatalf("应只返回有聊天消息的群 %v, got %+v", want, got)
	}
	for id, w := range want {
		if g, ok := got[id]; !ok || g.Format("2006-01-02 15:04:05") != w {
			t.Fatalf("群 %d 最后消息时间应为 %s, got %v (ok=%v)", id, w, g, ok)
		}
	}
	if got := GetGroupLastMessageTimes(nil); len(got) != 0 {
		t.Fatalf("空输入应返回空 map, got %+v", got)
	}
}
