package api

import (
	"os"
	"reflect"
	"sync"
	"testing"
	"time"

	"github.com/beego/beego/v2/client/orm"
	_ "github.com/go-sql-driver/mysql"
)

// 集成测试：证明 GetConversations 优化后的 SQL（getConversationsSQL，单次 last-message
// 定位 + 主键 JOIN）与优化前的双相关子查询版本在相同数据上返回逐行一致的结果。
// 需真实 MySQL，通过 TEST_MYSQL_DSN 提供，未设置则跳过。

var registerConvTestDB sync.Once

// legacyGetConversationsSQL 为优化前的原始查询（两条相关子查询分别取 last_message 与
// last_message_type），仅用于测试对照，证明新查询结果与其一致。
const legacyGetConversationsSQL = `
	SELECT
		c.id as conversation_id,
		CASE WHEN c.user_1_id = ? THEN c.user_2_id ELSE c.user_1_id END as contact_user_id,
		u.username as contact_username,
		COALESCE(NULLIF(u.nickname, ''), u.username) as contact_display_name,
		u.avatar_url as contact_avatar,
		c.updated_at,
		(SELECT COUNT(*) FROM messages m
		 WHERE m.conversation_id = c.id
		 AND m.to_user_id = ?
		 AND m.read_at IS NULL) as unread_count,
		(SELECT m2.ciphertext FROM messages m2
		 WHERE m2.conversation_id = c.id
		 ORDER BY m2.created_at DESC LIMIT 1) as last_message,
		(SELECT m2.message_type FROM messages m2
		 WHERE m2.conversation_id = c.id
		 ORDER BY m2.created_at DESC LIMIT 1) as last_message_type
	FROM conversations c
	LEFT JOIN users u ON (
		CASE WHEN c.user_1_id = ? THEN c.user_2_id ELSE c.user_1_id END = u.id
	)
	WHERE c.user_1_id = ? OR c.user_2_id = ?
	ORDER BY c.updated_at DESC
	LIMIT ? OFFSET ?
`

type convEquivRow struct {
	ConversationID     int64     `orm:"column(conversation_id)"`
	ContactUserID      int64     `orm:"column(contact_user_id)"`
	ContactUsername    string    `orm:"column(contact_username)"`
	ContactDisplayName string    `orm:"column(contact_display_name)"`
	ContactAvatar      string    `orm:"column(contact_avatar)"`
	UpdatedAt          time.Time `orm:"column(updated_at)"`
	UnreadCount        int       `orm:"column(unread_count)"`
	LastMessage        string    `orm:"column(last_message)"`
	LastMessageType    int       `orm:"column(last_message_type)"`
}

func setupConvEquivTestDB(t *testing.T) {
	t.Helper()
	dsn := os.Getenv("TEST_MYSQL_DSN")
	if dsn == "" {
		t.Skip("未设置 TEST_MYSQL_DSN，跳过 MySQL 集成测试")
	}
	registerConvTestDB.Do(func() {
		if err := orm.RegisterDataBase("default", "mysql", dsn); err != nil {
			t.Fatalf("注册测试数据库失败: %v", err)
		}
	})

	o := orm.NewOrm()
	ddl := []string{
		"DROP TABLE IF EXISTS messages",
		"DROP TABLE IF EXISTS conversations",
		"DROP TABLE IF EXISTS users",
		`CREATE TABLE users (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			username VARCHAR(50) NOT NULL,
			nickname VARCHAR(50) NOT NULL DEFAULT '',
			avatar_url VARCHAR(255) NOT NULL DEFAULT ''
		) ENGINE=InnoDB`,
		`CREATE TABLE conversations (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			user_1_id BIGINT NOT NULL,
			user_2_id BIGINT NOT NULL,
			created_at DATETIME NOT NULL,
			updated_at DATETIME NOT NULL
		) ENGINE=InnoDB`,
		`CREATE TABLE messages (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			conversation_id BIGINT NOT NULL,
			from_user_id BIGINT NOT NULL,
			to_user_id BIGINT NOT NULL,
			ciphertext TEXT NOT NULL,
			message_key VARCHAR(100) NOT NULL UNIQUE,
			message_type INT NOT NULL DEFAULT 1,
			read_at DATETIME NULL,
			created_at DATETIME NOT NULL
		) ENGINE=InnoDB`,
	}
	for _, stmt := range ddl {
		if _, err := o.Raw(stmt).Exec(); err != nil {
			t.Fatalf("初始化表结构失败: %v\nSQL: %s", err, stmt)
		}
	}

	seed := []string{
		`INSERT INTO users(id,username,nickname,avatar_url) VALUES
			(100,'me','',''),(200,'bob','Bob','a2'),(300,'carol','',''),(400,'dave','Dave','a4')`,
		`INSERT INTO conversations(id,user_1_id,user_2_id,created_at,updated_at) VALUES
			(1,100,200,'2026-07-01 10:00:00','2026-07-20 10:00:00'),
			(2,300,100,'2026-07-01 10:00:00','2026-07-21 10:00:00'),
			(3,100,400,'2026-07-01 10:00:00','2026-07-19 10:00:00')`,
		// conv1 含同 created_at 平局（id 11、12），验证新旧查询在平局下选同一行
		`INSERT INTO messages(id,conversation_id,from_user_id,to_user_id,ciphertext,message_key,message_type,read_at,created_at) VALUES
			(10,1,200,100,'c-hello','k10',1,NULL,'2026-07-20 09:00:00'),
			(11,1,100,200,'c-reply1','k11',1,'2026-07-20 09:30:00','2026-07-20 09:30:00'),
			(12,1,200,100,'c-reply2','k12',2,NULL,'2026-07-20 09:30:00'),
			(20,2,300,100,'c-conv2last','k20',1,NULL,'2026-07-21 08:00:00')`,
		// conv3 无消息 -> last_message NULL、unread 0
	}
	for _, s := range seed {
		if _, err := o.Raw(s).Exec(); err != nil {
			t.Fatalf("seed 失败: %v\nSQL: %s", err, s)
		}
	}
}

// TestGetConversationsSQL_EquivalentToLegacy 断言新旧 SQL 在相同 seed 下返回逐行一致。
func TestGetConversationsSQL_EquivalentToLegacy(t *testing.T) {
	setupConvEquivTestDB(t)

	o := orm.NewOrm()
	const userID, pageSize, offset = int64(100), 20, 0

	var legacy []convEquivRow
	if _, err := o.Raw(legacyGetConversationsSQL, userID, userID, userID, userID, userID, pageSize, offset).QueryRows(&legacy); err != nil {
		t.Fatalf("legacy 查询失败: %v", err)
	}

	var optimized []convEquivRow
	if _, err := o.Raw(getConversationsSQL, userID, userID, userID, userID, userID, pageSize, offset).QueryRows(&optimized); err != nil {
		t.Fatalf("optimized 查询失败: %v", err)
	}

	if len(legacy) != 3 {
		t.Fatalf("legacy 应返回 3 行, got %d", len(legacy))
	}
	if !reflect.DeepEqual(legacy, optimized) {
		t.Fatalf("新旧查询结果不一致:\nlegacy=%+v\noptimized=%+v", legacy, optimized)
	}

	// 关键行为点显式校验：顺序按 updated_at DESC -> conv 2,1,3
	if optimized[0].ConversationID != 2 || optimized[1].ConversationID != 1 || optimized[2].ConversationID != 3 {
		t.Fatalf("会话顺序错误: %+v", optimized)
	}
	// conv1 平局取 id=12（c-reply2, type=2）
	if optimized[1].LastMessage != "c-reply2" || optimized[1].LastMessageType != 2 {
		t.Fatalf("conv1 last_message 应为 c-reply2/type2: %+v", optimized[1])
	}
	// conv1 未读 = 2（id 10、12 均 to=100 未读）
	if optimized[1].UnreadCount != 2 {
		t.Fatalf("conv1 未读应为 2: %+v", optimized[1])
	}
	// conv3 无消息：last_message 空串、type 0、未读 0
	if optimized[2].LastMessage != "" || optimized[2].LastMessageType != 0 || optimized[2].UnreadCount != 0 {
		t.Fatalf("conv3 应为空 last_message: %+v", optimized[2])
	}
}
