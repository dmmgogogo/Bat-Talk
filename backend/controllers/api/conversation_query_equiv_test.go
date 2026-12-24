// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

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

// legacyGetConversationsSQL 参照实现：用两条相关子查询分别取 last_message 与 last_message_type，
// 并用 EXISTS 只保留有消息的会话（与线上语义一致）。用它对照 getConversationsSQL 的单子查询 + 主键 JOIN
// 写法，证明两种写法结果逐行一致。
// 「只为我删除」的水位在这里每处都用标量子查询单独取（不 JOIN），和正式 SQL 的 LEFT JOIN 写法互相印证。
// 占位符顺序：userID×11, PageSize, offset。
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
		 AND m.read_at IS NULL
		 AND m.id > IFNULL((SELECT x.cleared_up_to_message_id FROM conversation_user_clears x
		                    WHERE x.conversation_id = c.id AND x.user_id = ?), 0)) as unread_count,
		(SELECT m2.ciphertext FROM messages m2
		 WHERE m2.conversation_id = c.id
		 AND m2.id > IFNULL((SELECT x.cleared_up_to_message_id FROM conversation_user_clears x
		                     WHERE x.conversation_id = c.id AND x.user_id = ?), 0)
		 ORDER BY m2.created_at DESC, m2.id DESC LIMIT 1) as last_message,
		(SELECT m2.message_type FROM messages m2
		 WHERE m2.conversation_id = c.id
		 AND m2.id > IFNULL((SELECT x.cleared_up_to_message_id FROM conversation_user_clears x
		                     WHERE x.conversation_id = c.id AND x.user_id = ?), 0)
		 ORDER BY m2.created_at DESC, m2.id DESC LIMIT 1) as last_message_type,
		(SELECT m2.id FROM messages m2
		 WHERE m2.conversation_id = c.id
		 AND m2.id > IFNULL((SELECT x.cleared_up_to_message_id FROM conversation_user_clears x
		                     WHERE x.conversation_id = c.id AND x.user_id = ?), 0)
		 ORDER BY m2.created_at DESC, m2.id DESC LIMIT 1) as last_message_id,
		(SELECT m2.from_user_id FROM messages m2
		 WHERE m2.conversation_id = c.id
		 AND m2.id > IFNULL((SELECT x.cleared_up_to_message_id FROM conversation_user_clears x
		                     WHERE x.conversation_id = c.id AND x.user_id = ?), 0)
		 ORDER BY m2.created_at DESC, m2.id DESC LIMIT 1) as last_message_sender_id
	FROM conversations c
	LEFT JOIN users u ON (
		CASE WHEN c.user_1_id = ? THEN c.user_2_id ELSE c.user_1_id END = u.id
	)
	WHERE (c.user_1_id = ? OR c.user_2_id = ?)
		AND EXISTS (SELECT 1 FROM messages m3 WHERE m3.conversation_id = c.id
			AND m3.id > IFNULL((SELECT x.cleared_up_to_message_id FROM conversation_user_clears x
			                    WHERE x.conversation_id = c.id AND x.user_id = ?), 0))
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
	LastMessageID      int64     `orm:"column(last_message_id)"`
	LastMessageSender  int64     `orm:"column(last_message_sender_id)"`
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
		"DROP TABLE IF EXISTS conversation_user_clears",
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
		// 与 019 迁移一致
		`CREATE TABLE conversation_user_clears (
			conversation_id BIGINT NOT NULL,
			user_id BIGINT NOT NULL,
			cleared_up_to_message_id BIGINT NOT NULL DEFAULT 0,
			created_at DATETIME NOT NULL,
			updated_at DATETIME NOT NULL,
			PRIMARY KEY (conversation_id, user_id)
		) ENGINE=InnoDB`,
	}
	for _, stmt := range ddl {
		if _, err := o.Raw(stmt).Exec(); err != nil {
			t.Fatalf("初始化表结构失败: %v\nSQL: %s", err, stmt)
		}
	}

	seed := []string{
		`INSERT INTO users(id,username,nickname,avatar_url) VALUES
			(100,'me','',''),(200,'bob','Bob','a2'),(300,'carol','',''),(400,'dave','Dave','a4'),
			(500,'erin','',''),(600,'frank','','')`,
		`INSERT INTO conversations(id,user_1_id,user_2_id,created_at,updated_at) VALUES
			(1,100,200,'2026-07-01 10:00:00','2026-07-20 10:00:00'),
			(2,300,100,'2026-07-01 10:00:00','2026-07-21 10:00:00'),
			(3,100,400,'2026-07-01 10:00:00','2026-07-19 10:00:00'),
			(4,100,500,'2026-07-01 10:00:00','2026-07-22 10:00:00'),
			(5,100,600,'2026-07-01 10:00:00','2026-07-18 10:00:00')`,
		// conv1 含同 created_at 平局（id 11、12），验证新旧查询在平局下选同一行
		`INSERT INTO messages(id,conversation_id,from_user_id,to_user_id,ciphertext,message_key,message_type,read_at,created_at) VALUES
			(10,1,200,100,'c-hello','k10',1,NULL,'2026-07-20 09:00:00'),
			(11,1,100,200,'c-reply1','k11',1,'2026-07-20 09:30:00','2026-07-20 09:30:00'),
			(12,1,200,100,'c-reply2','k12',2,NULL,'2026-07-20 09:30:00'),
			(20,2,300,100,'c-conv2last','k20',1,NULL,'2026-07-21 08:00:00'),
			(30,4,500,100,'c-conv4old','k30',1,NULL,'2026-07-22 08:00:00'),
			(31,4,100,500,'c-conv4mine','k31',1,NULL,'2026-07-22 08:10:00'),
			(40,5,600,100,'c-conv5old','k40',1,NULL,'2026-07-18 08:00:00'),
			(41,5,600,100,'c-conv5new','k41',3,NULL,'2026-07-18 09:00:00')`,
		// conv3 无消息（双方删除了整段对话） -> 不出现在列表里
		// conv4：我（100）只为自己删除到 31，水位之后没有消息 -> 不出现在我的列表里
		// conv5：我只为自己删除到 40 -> 最后一条是 41，未读只算 41
		// conv1：对方（200）只为他自己删除到 12，我这边不受影响
		`INSERT INTO conversation_user_clears(conversation_id,user_id,cleared_up_to_message_id,created_at,updated_at) VALUES
			(4,100,31,'2026-07-22 09:00:00','2026-07-22 09:00:00'),
			(5,100,40,'2026-07-18 08:30:00','2026-07-18 08:30:00'),
			(1,200,12,'2026-07-20 10:00:00','2026-07-20 10:00:00')`,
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

	const userID, pageSize, offset = int64(100), 20, 0

	legacy, optimized := queryConversationsBothWays(t, userID, pageSize, offset)

	if len(legacy) != 3 {
		t.Fatalf("legacy 应返回 3 行（无消息的 conv3、只为我删除后没有新消息的 conv4 不返回）, got %d", len(legacy))
	}
	if !reflect.DeepEqual(legacy, optimized) {
		t.Fatalf("新旧查询结果不一致:\nlegacy=%+v\noptimized=%+v", legacy, optimized)
	}

	// 关键行为点显式校验：顺序按 updated_at DESC -> conv 2,1,5；conv3、conv4 不返回
	if len(optimized) != 3 || optimized[0].ConversationID != 2 || optimized[1].ConversationID != 1 ||
		optimized[2].ConversationID != 5 {
		t.Fatalf("会话顺序错误: %+v", optimized)
	}
	// conv1 平局取 id=12（c-reply2, type=2）
	if optimized[1].LastMessage != "c-reply2" || optimized[1].LastMessageType != 2 {
		t.Fatalf("conv1 last_message 应为 c-reply2/type2: %+v", optimized[1])
	}
	if optimized[1].LastMessageID != 12 || optimized[1].LastMessageSender != 200 {
		t.Fatalf("conv1 最后一条应为 id 12、发送者 200: %+v", optimized[1])
	}
	// conv1 未读 = 2（id 10、12 均 to=100 未读）；对方只为他自己删除，不影响我这边
	if optimized[1].UnreadCount != 2 {
		t.Fatalf("conv1 未读应为 2: %+v", optimized[1])
	}
	// conv5 水位 40：最后一条是 41，未读只算 41
	if optimized[2].LastMessage != "c-conv5new" || optimized[2].LastMessageType != 3 || optimized[2].UnreadCount != 1 {
		t.Fatalf("conv5 应只算水位之后的消息（last=c-conv5new/type3, unread=1）: %+v", optimized[2])
	}
	if n := countConversations(t, userID); n != 3 {
		t.Fatalf("总数应与列表同口径为 3, got %d", n)
	}

	// 对方（200）那边：conv1 被他只为自己删除到 12，水位之后没消息 -> 他的列表里没有 conv1
	_, forBob := queryConversationsBothWays(t, 200, pageSize, offset)
	if len(forBob) != 0 {
		t.Fatalf("对方只为自己删除了 conv1，他的列表应为空: %+v", forBob)
	}
	if n := countConversations(t, 200); n != 0 {
		t.Fatalf("对方的会话总数应为 0, got %d", n)
	}
}

// TestGetConversationsSQL_ClearedConversationComesBackWithOnlyNewMessages 只为我删除后，
// 对方再发一条：会话回到我的列表，最后一条是新消息，未读只算新消息，旧的未读不再计入。
func TestGetConversationsSQL_ClearedConversationComesBackWithOnlyNewMessages(t *testing.T) {
	setupConvEquivTestDB(t)

	o := orm.NewOrm()
	// conv4 里旧的 30 是对方发来的未读，被我的水位 31 盖住；对方再发 32
	if _, err := o.Raw(`INSERT INTO messages(id,conversation_id,from_user_id,to_user_id,ciphertext,message_key,message_type,read_at,created_at)
		VALUES (32,4,500,100,'c-conv4new','k32',1,NULL,'2026-07-22 11:00:00')`).Exec(); err != nil {
		t.Fatalf("插入新消息失败: %v", err)
	}

	legacy, optimized := queryConversationsBothWays(t, 100, 20, 0)
	if !reflect.DeepEqual(legacy, optimized) {
		t.Fatalf("新旧查询结果不一致:\nlegacy=%+v\noptimized=%+v", legacy, optimized)
	}
	if len(optimized) != 4 || optimized[0].ConversationID != 4 {
		t.Fatalf("conv4 应回到列表且排第一（updated_at 最新）: %+v", optimized)
	}
	if optimized[0].LastMessage != "c-conv4new" || optimized[0].UnreadCount != 1 {
		t.Fatalf("conv4 最后一条应是新消息，未读只算新消息 1 条: %+v", optimized[0])
	}
	if n := countConversations(t, 100); n != 4 {
		t.Fatalf("总数应为 4, got %d", n)
	}
}

// queryConversationsBothWays 同一份数据分别跑参照 SQL 和正式 SQL
func queryConversationsBothWays(t *testing.T, userID int64, pageSize, offset int) (legacy, optimized []convEquivRow) {
	t.Helper()
	o := orm.NewOrm()
	if _, err := o.Raw(legacyGetConversationsSQL,
		userID, userID, userID, userID, userID, userID, userID, userID, userID, userID, userID, pageSize, offset).QueryRows(&legacy); err != nil {
		t.Fatalf("legacy 查询失败: %v", err)
	}
	if _, err := o.Raw(getConversationsSQL,
		userID, userID, userID, userID, userID, userID, pageSize, offset).QueryRows(&optimized); err != nil {
		t.Fatalf("optimized 查询失败: %v", err)
	}
	return legacy, optimized
}

func countConversations(t *testing.T, userID int64) int {
	t.Helper()
	var n int
	if err := orm.NewOrm().Raw(countConversationsSQL, userID, userID, userID).QueryRow(&n); err != nil {
		t.Fatalf("会话总数查询失败: %v", err)
	}
	return n
}
