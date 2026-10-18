package social

import (
	"os"
	"testing"

	"github.com/beego/beego/v2/client/orm"
	_ "github.com/go-sql-driver/mysql"
)

// 集成测试：验证私有群加入校验（需真实 MySQL，TEST_MYSQL_DSN，未设置则跳过）。
//
//	TEST_MYSQL_DSN='root@tcp(127.0.0.1:3307)/secure_chat_test?charset=utf8mb4&parseTime=true&loc=Local' \
//	  go test ./models/social/ -run TestGroupJoin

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

// TestGroupJoin_PrivateRequiresInvite 覆盖控制器 JoinGroup 依赖的模型决策：
// ① 私有群通过 group_id 直接加入被拒（IsGroupPubliclyJoinable=false）；
// ② 私有群通过正确邀请码可解析并加入；
// ③ 公开群通过 group_id 直接加入允许（IsGroupPubliclyJoinable=true）。
func TestGroupJoin_PrivateRequiresInvite(t *testing.T) {
	setupGroupJoinTestDB(t)

	const owner, joiner = int64(1), int64(2)

	priv, err := CreateGroup(owner, "私有群", "", "", true)
	if err != nil {
		t.Fatalf("创建私有群失败: %v", err)
	}
	pub, err := CreateGroup(owner, "公开群", "", "", false)
	if err != nil {
		t.Fatalf("创建公开群失败: %v", err)
	}

	// ① 私有群：无邀请码直接加入被拒
	joinable, err := IsGroupPubliclyJoinable(priv.ID)
	if err != nil {
		t.Fatalf("IsGroupPubliclyJoinable(私有群) 出错: %v", err)
	}
	if joinable {
		t.Fatal("私有群不应允许无邀请码通过 group_id 直接加入")
	}

	// ② 私有群：正确邀请码可解析到群组（授权路径），随后可加入
	g, err := GetGroupByInviteCode(priv.InviteCode)
	if err != nil || g == nil || g.ID != priv.ID {
		t.Fatalf("私有群邀请码应解析到该群: g=%v err=%v", g, err)
	}
	if err := AddGroupMember(priv.ID, joiner, RoleMember, ""); err != nil {
		t.Fatalf("私有群凭邀请码加入应成功: %v", err)
	}
	if !IsGroupMember(priv.ID, joiner) {
		t.Fatal("凭邀请码加入后应为群成员")
	}

	// ③ 公开群：无邀请码直接加入允许
	joinable, err = IsGroupPubliclyJoinable(pub.ID)
	if err != nil {
		t.Fatalf("IsGroupPubliclyJoinable(公开群) 出错: %v", err)
	}
	if !joinable {
		t.Fatal("公开群应允许无邀请码通过 group_id 直接加入")
	}
	if err := AddGroupMember(pub.ID, joiner, RoleMember, ""); err != nil {
		t.Fatalf("公开群加入应成功: %v", err)
	}
	if !IsGroupMember(pub.ID, joiner) {
		t.Fatal("公开群加入后应为群成员")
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
