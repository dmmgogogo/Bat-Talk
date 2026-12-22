package api

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"reflect"
	"testing"
	"time"

	"secure-chat/conf"
	syncevent "secure-chat/models/sync"
	"secure-chat/services/websocket"
	"secure-chat/utils"

	"std-library-slim/redis"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/server/web"
)

// 消息同步的接口级测试，环境要求同 key_controller_test.go。

const (
	syncAlice  = int64(990401)
	syncBob    = int64(990402)
	syncCarol  = int64(990403)
	syncDevice = "a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4"
	syncConv   = int64(1)
	syncGroup  = int64(1)
)

type selfSyncCall struct {
	UserID   int64
	Except   string
	Metadata map[string]interface{}
}

type syncTestEnv struct {
	o     orm.Ormer
	h     http.Handler
	now   time.Time
	calls chan selfSyncCall
}

// syncTestTables 消息、群组相关的表，列与模型一致
var syncTestTables = []string{
	`DROP TABLE IF EXISTS conversations`,
	`CREATE TABLE conversations (
		id BIGINT PRIMARY KEY AUTO_INCREMENT, user_1_id BIGINT NOT NULL, user_2_id BIGINT NOT NULL, last_message_id BIGINT,
		last_message_at DATETIME, is_pinned TINYINT(1) NOT NULL DEFAULT 0, is_muted TINYINT(1) NOT NULL DEFAULT 0,
		created_at DATETIME NOT NULL, updated_at DATETIME NOT NULL, UNIQUE KEY uk_conversations_pair (user_1_id, user_2_id)
	) ENGINE=InnoDB`,
	`DROP TABLE IF EXISTS messages`,
	`CREATE TABLE messages (
		id BIGINT PRIMARY KEY AUTO_INCREMENT, conversation_id BIGINT NOT NULL, from_user_id BIGINT NOT NULL, to_user_id BIGINT NOT NULL,
		ciphertext TEXT, message_key VARCHAR(100) NOT NULL UNIQUE, message_type VARCHAR(20) NOT NULL DEFAULT '1', media_url VARCHAR(500),
		media_size BIGINT, media_mime_type VARCHAR(100), encrypted_metadata TEXT, read_at DATETIME, created_at DATETIME NOT NULL,
		updated_at DATETIME NOT NULL, deleted_at DATETIME, KEY idx_messages_conv_id (conversation_id, id)
	) ENGINE=InnoDB`,
	`DROP TABLE IF EXISTS message_delivery_status`,
	`CREATE TABLE message_delivery_status (id BIGINT PRIMARY KEY AUTO_INCREMENT, message_id BIGINT NOT NULL) ENGINE=InnoDB`,
	`DROP TABLE IF EXISTS conversation_user_clears`,
	`CREATE TABLE conversation_user_clears (
		conversation_id BIGINT NOT NULL, user_id BIGINT NOT NULL, cleared_up_to_message_id BIGINT NOT NULL DEFAULT 0,
		created_at DATETIME NOT NULL, updated_at DATETIME NOT NULL, PRIMARY KEY (conversation_id, user_id)
	) ENGINE=InnoDB`,
	`DROP TABLE IF EXISTS group_members`,
	`CREATE TABLE group_members (
		id BIGINT PRIMARY KEY AUTO_INCREMENT, group_id BIGINT NOT NULL, user_id BIGINT NOT NULL, role VARCHAR(20) NOT NULL DEFAULT 'member',
		nickname VARCHAR(100), joined_at DATETIME NOT NULL, muted_until DATETIME, is_banned TINYINT(1) NOT NULL DEFAULT 0,
		UNIQUE KEY uk_group_user (group_id, user_id)
	) ENGINE=InnoDB`,
	`DROP TABLE IF EXISTS group_messages`,
	`CREATE TABLE group_messages (
		id BIGINT PRIMARY KEY AUTO_INCREMENT, group_id BIGINT NOT NULL, from_user_id BIGINT NOT NULL, message_type INT NOT NULL DEFAULT 1,
		ciphertext TEXT, message_key VARCHAR(100) NOT NULL UNIQUE, encrypted_metadata TEXT, is_recalled TINYINT(1) NOT NULL DEFAULT 0,
		sent_at DATETIME NOT NULL
	) ENGINE=InnoDB`,
	`DROP TABLE IF EXISTS group_message_read_status`,
	`CREATE TABLE group_message_read_status (
		id BIGINT PRIMARY KEY AUTO_INCREMENT, group_id BIGINT NOT NULL, message_id BIGINT NOT NULL, user_id BIGINT NOT NULL,
		read_at DATETIME NOT NULL, UNIQUE KEY uk_message_user (message_id, user_id)
	) ENGINE=InnoDB`,
}

func setupSyncTest(t *testing.T) *syncTestEnv {
	t.Helper()
	o, _ := setupKeyAPITest(t)
	e := &syncTestEnv{o: o, now: time.Now().Truncate(time.Second), calls: make(chan selfSyncCall, 64)}
	for _, stmt := range syncTestTables {
		sessionExec(t, o, stmt)
	}
	clearCache := func() {
		for _, uid := range []int64{syncAlice, syncBob, syncCarol} {
			_, _ = redis.RDB().Del(fmt.Sprintf("user:tv:%d", uid))
			_, _ = redis.RDB().Del(fmt.Sprintf("device_sv:%d:%s", uid, syncDevice))
		}
	}
	clearCache()
	t.Cleanup(clearCache)
	for i, uid := range []int64{syncAlice, syncBob, syncCarol} {
		sessionExec(t, o, `INSERT INTO users (id, phone_number, username, created_at, updated_at) VALUES (?, ?, ?, NOW(), NOW())`,
			uid, fmt.Sprint(uid), fmt.Sprintf("u%d", uid))
		sessionExec(t, o, `INSERT INTO devices (user_id, device_id, install_id, device_type, created_at, updated_at) VALUES (?, ?, ?, 'ios', NOW(), NOW())`,
			uid, syncDevice, syncDevice)
		role := "member"
		if i == 0 {
			role = "owner"
		}
		sessionExec(t, o, `INSERT INTO group_members (group_id, user_id, role, joined_at) VALUES (?, ?, ?, NOW())`, syncGroup, uid, role)
	}
	sessionExec(t, o, `INSERT INTO conversations (id, user_1_id, user_2_id, created_at, updated_at) VALUES (?, ?, ?, NOW(), NOW())`,
		syncConv, syncAlice, syncBob)

	originalNow, originalSend := syncevent.Now, sendToUserExcept
	syncevent.Now = func() time.Time { return e.now }
	sendToUserExcept = func(userID int64, except string, msg *websocket.WebSocketMessage) (int, error) {
		if msg.Type != websocket.MessageTypeSelfSync || msg.Ciphertext != "" {
			t.Errorf("self_sync 只能带 id: %+v", msg)
		}
		e.calls <- selfSyncCall{userID, except, msg.Metadata}
		return 0, websocket.ErrHubNotImplemented // 发送失败不能影响主流程
	}
	t.Cleanup(func() { syncevent.Now, sendToUserExcept = originalNow, originalSend })

	cfg := *web.BConfig
	cfg.CopyRequestBody = true
	h := web.NewControllerRegisterWithCfg(&cfg)
	m, g, s := &MessageController{}, &GroupController{}, &SyncController{}
	for _, r := range []struct {
		path string
		c    web.ControllerInterface
		m    string
	}{
		{"/messages/send", m, "post:SendMessage"},
		{"/messages/history", m, "get:GetMessages"},
		{"/messages/conversations", m, "get:GetConversations"},
		{"/messages/status", m, "put:UpdateMessageStatus"},
		{"/messages/conversation-read", m, "put:MarkConversationRead"},
		{"/messages/delete", m, "post:DeleteMessage"},
		{"/messages/delete-conversation", m, "post:DeleteConversation"},
		{"/messages/delete-my-messages", m, "post:DeleteMyConversationMessages"},
		{"/messages/clear-conversation-for-me", m, "post:ClearConversationForMe"},
		{"/groups/messages/send", g, "post:SendGroupMessage"},
		{"/groups/messages/list", g, "get:GetGroupMessages"},
		{"/groups/messages/recall", g, "post:RecallGroupMessage"},
		{"/groups/messages/mark-read", g, "post:MarkGroupMessageAsRead"},
		{"/groups/messages/mark-all-read", g, "post:MarkAllGroupMessagesRead"},
		{"/groups/distribute-key", g, "post:DistributeGroupKey"},
		{"/sync/events", s, "get:GetEvents"},
	} {
		h.Add("/api/v1"+r.path, r.c, web.WithRouterMethods(r.c, r.m))
	}
	e.h = h
	return e
}

func (e *syncTestEnv) token(t *testing.T, uid int64) string {
	t.Helper()
	token, err := utils.GenerateToken(utils.TokenParams{UserID: uid, DeviceID: syncDevice})
	if err != nil {
		t.Fatal(err)
	}
	return token
}

func (e *syncTestEnv) get(t *testing.T, uid int64, path string) keyTestResp {
	t.Helper()
	r := doKeyTestRequest(t, e.h, httptest.NewRequest(http.MethodGet, "/api/v1"+path, nil), e.token(t, uid))
	if r.Code != conf.SUCCESS {
		t.Fatalf("GET %s: code=%d msg=%s", path, r.Code, r.Msg)
	}
	return r
}

func (e *syncTestEnv) insertMessage(t *testing.T, id, from, to int64, age time.Duration) {
	t.Helper()
	at := e.now.Add(-age)
	sessionExec(t, e.o, `INSERT INTO messages (id, conversation_id, from_user_id, to_user_id, ciphertext, message_key, created_at, updated_at)
		VALUES (?, ?, ?, ?, 'x', ?, ?, ?)`, id, syncConv, from, to, fmt.Sprintf("k%d", id), at, at)
}

func (e *syncTestEnv) insertGroupMessage(t *testing.T, id, from int64, messageType int, recalled bool, age time.Duration) {
	t.Helper()
	sessionExec(t, e.o, `INSERT INTO group_messages (id, group_id, from_user_id, message_type, ciphertext, message_key, encrypted_metadata, is_recalled, sent_at)
		VALUES (?, ?, ?, ?, 'e30=', ?, '', ?, ?)`, id, syncGroup, from, messageType, fmt.Sprintf("g%d", id), recalled, e.now.Add(-age))
}

// expectSelfSync 收齐 self_sync 调用。发送在 goroutine 里，顺序不定，所以按用户归集。
func (e *syncTestEnv) expectSelfSync(t *testing.T, want map[int64]selfSyncCall) {
	t.Helper()
	for range want {
		select {
		case got := <-e.calls:
			w, ok := want[got.UserID]
			if !ok || got.Except != w.Except || !reflect.DeepEqual(got.Metadata, w.Metadata) {
				t.Fatalf("self_sync got %+v, want %+v", got, w)
			}
		case <-time.After(3 * time.Second):
			t.Fatalf("没有收齐 self_sync，want %+v", want)
		}
	}
	e.expectNoSelfSync(t)
}

func (e *syncTestEnv) expectNoSelfSync(t *testing.T) {
	t.Helper()
	select {
	case got := <-e.calls:
		t.Fatalf("多发了 self_sync: %+v", got)
	case <-time.After(100 * time.Millisecond):
	}
}

func pageIDs(r keyTestResp, list, field string) []int64 {
	ids := []int64{}
	items, _ := r.Data[list].([]interface{})
	for _, it := range items {
		ids = append(ids, int64(it.(map[string]interface{})[field].(float64)))
	}
	return ids
}

// nextAfter 没有这个字段返回 -1
func nextAfter(r keyTestResp) int64 {
	if v, ok := r.Data["next_after_id"].(float64); ok {
		return int64(v)
	}
	return -1
}

type syncPageCase struct {
	name, query string
	ids         []int64
	next        int64
	hasMore     bool
}

func (e *syncTestEnv) checkPages(t *testing.T, base, idField string, cases []syncPageCase) {
	t.Helper()
	for _, tc := range cases {
		r := e.get(t, syncAlice, base+tc.query)
		if ids := pageIDs(r, "messages", idField); !reflect.DeepEqual(ids, tc.ids) {
			t.Errorf("%s: ids got %v, want %v", tc.name, ids, tc.ids)
		}
		if next := nextAfter(r); next != tc.next {
			t.Errorf("%s: next_after_id got %d, want %d", tc.name, next, tc.next)
		}
		if r.Data["has_more"] != tc.hasMore {
			t.Errorf("%s: has_more got %v", tc.name, r.Data["has_more"])
		}
	}
}

func TestPrivateHistory_OrderAndCursor(t *testing.T) {
	e := setupSyncTest(t)
	// 创建时间故意和 id 顺序不一致；id 4 不满 5 秒，挡住后面的 id 5
	for id, age := range map[int64]time.Duration{1: 10 * time.Second, 2: 60 * time.Second, 3: 30 * time.Second, 4: 2 * time.Second, 5: 20 * time.Second} {
		e.insertMessage(t, id, syncBob, syncAlice, age)
	}
	e.checkPages(t, "/messages/history?conversation_id=1", "message_id", []syncPageCase{
		{"游标为 0 也是增量", "&after_message_id=0", []int64{1, 2, 3, 4, 5}, 3, false},
		{"增量分页", "&after_message_id=0&limit=2", []int64{1, 2}, 2, true},
		{"第一行不满 5 秒", "&after_message_id=3", []int64{4, 5}, -1, false},
		{"没有新消息", "&after_message_id=5", []int64{}, -1, false},
		{"整页倒序", "&limit=3", []int64{5, 4, 3}, 3, true},
		{"往前翻页", "&before_message_id=4", []int64{3, 2, 1}, 3, false},
	})
	sessionExec(t, e.o, `INSERT INTO conversation_user_clears VALUES (?, ?, 2, NOW(), NOW())`, syncConv, syncAlice)
	e.checkPages(t, "/messages/history?conversation_id=1", "message_id", []syncPageCase{
		{"只为我删除的水位仍然生效", "&after_message_id=0", []int64{3, 4, 5}, 3, false},
	})
}

func TestGroupMessages_OrderAndCursor(t *testing.T) {
	e := setupSyncTest(t)
	e.insertGroupMessage(t, 1, syncBob, 1, false, 10*time.Second)
	e.insertGroupMessage(t, 2, 0, 6, false, 60*time.Second)      // 系统通知照常返回
	e.insertGroupMessage(t, 3, syncBob, 1, true, 30*time.Second) // 已撤回的不返回
	e.insertGroupMessage(t, 4, syncBob, 1, false, 30*time.Second)
	e.insertGroupMessage(t, 5, syncBob, 1, false, 2*time.Second)
	e.insertGroupMessage(t, 6, syncBob, 1, false, 20*time.Second)
	e.checkPages(t, "/groups/messages/list?group_id=1", "id", []syncPageCase{
		{"游标为 0 也是增量", "&after_message_id=0", []int64{1, 2, 4, 5, 6}, 4, false},
		{"增量分页", "&after_message_id=0&limit=2", []int64{1, 2}, 2, true},
		{"第一行不满 5 秒", "&after_message_id=4", []int64{5, 6}, -1, false},
		{"整页倒序", "&limit=3", []int64{6, 5, 4}, 4, true},
		{"偏移分页", "&limit=3&offset=3", []int64{2, 1}, 2, false},
	})
	r := e.get(t, syncAlice, "/groups/messages/list?group_id=1&after_message_id=1&limit=1")
	if n := r.Data["messages"].([]interface{})[0].(map[string]interface{}); n["system_notice"] != "{}" {
		t.Errorf("系统通知内容应照旧解码, got %v", n["system_notice"])
	}
}

// 两个事务乱序提交：id 小的后提交，按 next_after_id 推进游标不能漏掉它
func TestPrivateHistory_OutOfOrderCommit(t *testing.T) {
	e := setupSyncTest(t)
	begin := func() orm.TxOrmer {
		tx, err := orm.NewOrm().Begin()
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = tx.RollbackUnlessCommit() })
		return tx
	}
	insert := func(tx orm.TxOrmer, key string) {
		if _, err := tx.Raw(`INSERT INTO messages (conversation_id, from_user_id, to_user_id, ciphertext, message_key, created_at, updated_at)
			VALUES (?, ?, ?, 'x', ?, ?, ?)`, syncConv, syncBob, syncAlice, key, e.now, e.now).Exec(); err != nil {
			t.Fatal(err)
		}
	}
	slow, fast := begin(), begin()
	insert(slow, "slow") // id 1
	insert(fast, "fast") // id 2
	if err := fast.Commit(); err != nil {
		t.Fatal(err)
	}

	cursor, seen := int64(0), map[int64]bool{}
	pull := func() {
		r := e.get(t, syncAlice, fmt.Sprintf("/messages/history?conversation_id=1&after_message_id=%d", cursor))
		for _, id := range pageIDs(r, "messages", "message_id") {
			seen[id] = true
		}
		if next := nextAfter(r); next >= 0 {
			cursor = next
		}
	}
	pull()
	if !seen[2] || cursor != 0 {
		t.Fatalf("应先看到 id 2 且游标不动, seen=%v cursor=%d", seen, cursor)
	}
	if err := slow.Commit(); err != nil {
		t.Fatal(err)
	}
	e.now = e.now.Add(6 * time.Second)
	pull()
	if !seen[1] || cursor != 2 {
		t.Fatalf("后提交的 id 1 被漏掉, seen=%v cursor=%d", seen, cursor)
	}
}

func TestConversationList_LastMessageIDAndSender(t *testing.T) {
	e := setupSyncTest(t)
	e.insertMessage(t, 1, syncAlice, syncBob, 20*time.Second)
	e.insertMessage(t, 2, syncBob, syncAlice, 10*time.Second)
	list, _ := e.get(t, syncAlice, "/messages/conversations").Data["conversations"].([]interface{})
	if len(list) != 1 {
		t.Fatalf("应有 1 个会话, got %d", len(list))
	}
	if item := list[0].(map[string]interface{}); item["last_message_id"] != float64(2) || item["last_message_sender_id"] != float64(syncBob) {
		t.Fatalf("最后一条消息的 id 或发送者不对: %v", item)
	}
}

func TestSend_SelfSync(t *testing.T) {
	e := setupSyncTest(t)
	r := post(t, e.h, "/messages/send", e.token(t, syncAlice), map[string]interface{}{
		"recipient_user_id": syncBob, "encrypted_content": "eA==", "message_type": 1})
	if r.Code != conf.SUCCESS {
		t.Fatalf("发送失败: %d %s", r.Code, r.Msg)
	}
	e.expectSelfSync(t, map[int64]selfSyncCall{syncAlice: {syncAlice, syncDevice, map[string]interface{}{
		"kind": "private", "conversation_id": syncConv, "message_id": int64(r.Data["message_id"].(float64))}}})

	r = post(t, e.h, "/groups/messages/send", e.token(t, syncAlice), map[string]interface{}{
		"group_id": syncGroup, "encrypted_content": "eA==", "message_type": 1})
	if r.Code != conf.SUCCESS {
		t.Fatalf("群发送失败: %d %s", r.Code, r.Msg)
	}
	e.expectSelfSync(t, map[int64]selfSyncCall{syncAlice: {syncAlice, syncDevice, map[string]interface{}{
		"kind": "group", "group_id": syncGroup, "message_id": int64(r.Data["message_id"].(float64))}}})
}
