// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"secure-chat/conf"
	"secure-chat/models/social"
	syncevent "secure-chat/models/sync"
	"secure-chat/services/ratelimit"
	"secure-chat/services/websocket"
	"secure-chat/utils"

	"secure-chat/pkg/redis"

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
	badSync atomic.Bool // 发过不合规的 self_sync
	o       orm.Ormer
	h       http.Handler
	now     time.Time
	calls   chan selfSyncCall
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
	`DROP TABLE IF EXISTS sync_events`,
	// 与 022 迁移一致，迁移原文在 models/sync 的测试里执行
	`CREATE TABLE sync_events (
		id BIGINT AUTO_INCREMENT PRIMARY KEY, user_id BIGINT NOT NULL, type VARCHAR(32) NOT NULL, payload VARCHAR(1000) NOT NULL,
		created_at DATETIME(3) NOT NULL, KEY idx_sync_events_user (user_id, id), KEY idx_sync_events_created (created_at)
	) ENGINE=InnoDB`,
	`DROP TABLE IF EXISTS tx_test_gek_blocker`, // models/social 的事务测试留下的外键表
	`DROP TABLE IF EXISTS group_encrypted_keys`,
	`CREATE TABLE group_encrypted_keys (
		id BIGINT AUTO_INCREMENT PRIMARY KEY, group_id BIGINT NOT NULL, user_id BIGINT NOT NULL, encrypted_key TEXT NOT NULL,
		distributor_user_id BIGINT NOT NULL, key_version INT NOT NULL DEFAULT 1, created_at DATETIME NOT NULL,
		UNIQUE KEY uk_group_user_version (group_id, user_id, key_version)
	) ENGINE=InnoDB`,
}

// self_sync 在后台发，用例结束时可能还没发完。两个测试缝只在 init 里各换一次，
// 用例只改 currentSyncEnv，后台协程读到的始终是同一个函数。
var currentSyncEnv atomic.Pointer[syncTestEnv]

func init() {
	originalNow, originalSend := syncevent.Now, sendToUserExcept
	syncevent.Now = func() time.Time {
		if e := currentSyncEnv.Load(); e != nil {
			return e.now
		}
		return originalNow()
	}
	sendToUserExcept = func(userID int64, except string, msg *websocket.WebSocketMessage) (int, error) {
		e := currentSyncEnv.Load()
		if e == nil {
			return originalSend(userID, except, msg)
		}
		if msg.Type != websocket.MessageTypeSelfSync || msg.Ciphertext != "" {
			e.badSync.Store(true)
		}
		e.calls <- selfSyncCall{userID, except, msg.Metadata}
		return 0, errors.New("test: 发送失败") // 发送失败不能影响主流程
	}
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

	currentSyncEnv.Store(e)
	t.Cleanup(func() {
		currentSyncEnv.Store(nil)
		if e.badSync.Load() {
			t.Error("self_sync 只能带 id")
		}
	})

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
		{"/groups/update-role", g, "post:UpdateMemberRole"},
		{"/groups/rerequest-key", g, "post:RerequestGroupKey"},
		{"/groups/key-status", g, "get:GetGroupKeyStatus"},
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

// 消息的时间只存到秒，最多比实际早 1 秒。存成 6 秒前的消息实际可能刚过 5 秒，游标不能越过它
func TestHistory_SecondPrecisionMargin(t *testing.T) {
	e := setupSyncTest(t)
	for id, age := range map[int64]time.Duration{1: 7 * time.Second, 2: 6 * time.Second} {
		e.insertMessage(t, id, syncBob, syncAlice, age)
		e.insertGroupMessage(t, id, syncBob, 1, false, age)
	}
	e.checkPages(t, "/messages/history?conversation_id=1", "message_id", []syncPageCase{{"私聊", "&after_message_id=0", []int64{1, 2}, 1, false}})
	e.checkPages(t, "/groups/messages/list?group_id=1", "id", []syncPageCase{{"群聊", "&after_message_id=0", []int64{1, 2}, 1, false}})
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
	e.now = e.now.Add(7 * time.Second)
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

// 响应丢失后重发：同一个 client_msg_id 只入库一条、只通知一次；别人用同样的值互不影响
func TestSend_ClientMsgID(t *testing.T) {
	e := setupSyncTest(t)
	const id = "0123456789abcdef0123456789abcdef"
	for _, tc := range []struct {
		name, path, table string
		target            map[string]interface{}
		other             int64
	}{
		{"私聊", "/messages/send", "messages", map[string]interface{}{"recipient_user_id": syncCarol}, syncBob},
		{"群聊", "/groups/messages/send", "group_messages", map[string]interface{}{"group_id": syncGroup}, syncBob},
	} {
		t.Run(tc.name, func(t *testing.T) {
			send := func(uid int64, clientID, content string) keyTestResp {
				body := map[string]interface{}{"encrypted_content": content, "message_type": 1}
				for k, v := range tc.target {
					body[k] = v
				}
				if clientID != "" {
					body["client_msg_id"] = clientID
				}
				return e.call(t, uid, http.MethodPost, tc.path, body)
			}
			ok := func(r keyTestResp) keyTestResp {
				t.Helper()
				if r.Code != conf.SUCCESS {
					t.Fatalf("发送失败: %d %s", r.Code, r.Msg)
				}
				return r
			}
			count := func(want int) {
				t.Helper()
				var n int
				if err := e.o.Raw("SELECT COUNT(*) FROM " + tc.table).QueryRow(&n); err != nil || n != want {
					t.Fatalf("消息数 got %d, want %d, err=%v", n, want, err)
				}
			}
			drain := func(n int) {
				t.Helper()
				for i := 0; i < n; i++ {
					select {
					case <-e.calls:
					case <-time.After(3 * time.Second):
						t.Fatal("没有收到 self_sync")
					}
				}
				e.expectNoSelfSync(t)
			}

			first := ok(send(syncAlice, id, "eA=="))
			drain(1)
			again := ok(send(syncAlice, id, "eQ=="))
			drain(0)
			for _, k := range []string{"message_id", "message_key", "conversation_id"} {
				if first.Data[k] != again.Data[k] {
					t.Errorf("%s 重发 got %v, want %v", k, again.Data[k], first.Data[k])
				}
			}
			count(1)
			var content string
			if err := e.o.Raw("SELECT ciphertext FROM " + tc.table).QueryRow(&content); err != nil || content != "eA==" {
				t.Fatalf("重发不能改动原来的内容: %q %v", content, err)
			}

			other := ok(send(tc.other, id, "eA=="))
			drain(1)
			if other.Data["message_id"] == first.Data["message_id"] {
				t.Error("别人用同样的 client_msg_id 拿到了我的消息")
			}
			count(2)

			ok(send(syncAlice, "", "eA=="))
			ok(send(syncAlice, "", "eA=="))
			drain(2)
			count(4)

			for _, bad := range []string{"x", strings.ToUpper(id), id + "0"} {
				if r := send(syncAlice, bad, "eA=="); r.Code != conf.PARAMS_ERROR {
					t.Errorf("client_msg_id %q got code %d", bad, r.Code)
				}
			}

			// 同时到达
			const parallel = 8
			concurrentID := strings.Repeat("ab", 16)
			var wg sync.WaitGroup
			results := make([]keyTestResp, parallel)
			for i := range results {
				wg.Add(1)
				go func() {
					defer wg.Done()
					results[i] = send(syncAlice, concurrentID, "eA==")
				}()
			}
			wg.Wait()
			for _, r := range results {
				if r.Code != conf.SUCCESS || r.Data["message_id"] != results[0].Data["message_id"] {
					t.Errorf("并发重发结果不一致: %d %s %v", r.Code, r.Msg, r.Data["message_id"])
				}
			}
			drain(1)
			count(5)
		})
	}
}

// 重发命中的原消息已撤回时返回失败；私聊的原消息删掉后，重发要能重新入库
func TestSend_ClientMsgID_OriginalGone(t *testing.T) {
	e := setupSyncTest(t)
	const id = "0123456789abcdef0123456789abcdef"
	send := func(path string, body map[string]interface{}) keyTestResp {
		body["encrypted_content"], body["message_type"], body["client_msg_id"] = "eA==", 1, id
		return e.call(t, syncAlice, http.MethodPost, path, body)
	}
	group := map[string]interface{}{"group_id": syncGroup}
	if r := send("/groups/messages/send", group); r.Code != conf.SUCCESS {
		t.Fatalf("发送失败: %d %s", r.Code, r.Msg)
	}
	sessionExec(t, e.o, `UPDATE group_messages SET is_recalled = 1`)
	if r := send("/groups/messages/send", group); r.Code != conf.GROUP_MESSAGE_RECALLED {
		t.Fatalf("已撤回的重发 got code %d", r.Code)
	}

	private := map[string]interface{}{"recipient_user_id": syncBob}
	first := send("/messages/send", private)
	if r := e.call(t, syncAlice, http.MethodPost, "/messages/delete", map[string]interface{}{"message_id": first.Data["message_id"]}); r.Code != conf.SUCCESS {
		t.Fatalf("删除失败: %d %s", r.Code, r.Msg)
	}
	again := send("/messages/send", private)
	if again.Code != conf.SUCCESS || again.Data["message_id"] == first.Data["message_id"] {
		t.Fatalf("删除后重发应重新入库: %d %v", again.Code, again.Data["message_id"])
	}
}

func (e *syncTestEnv) call(t *testing.T, uid int64, method, path string, body map[string]interface{}) keyTestResp {
	t.Helper()
	b, err := json.Marshal(body)
	if err != nil {
		t.Fatal(err)
	}
	return doKeyTestRequest(t, e.h, httptest.NewRequest(method, "/api/v1"+path, strings.NewReader(string(b))), e.token(t, uid))
}

// dump 把一条查询的结果拼成字符串，用来比较前后有没有变化
func (e *syncTestEnv) dump(t *testing.T, query string) string {
	t.Helper()
	var rows []string
	if _, err := e.o.Raw(query).QueryRows(&rows); err != nil {
		t.Fatal(err)
	}
	return strings.Join(rows, "\n")
}

func (e *syncTestEnv) events(t *testing.T) string {
	return e.dump(t, `SELECT CONCAT(user_id, ' ', type, ' ', payload) FROM sync_events ORDER BY user_id, id`)
}

// data 业务表的全部内容
func (e *syncTestEnv) data(t *testing.T) string {
	return e.dump(t, `
		SELECT CONCAT('m', id, ' ', IFNULL(read_at, '-')) FROM messages
		UNION ALL SELECT CONCAT('c', conversation_id, ' ', user_id, ' ', cleared_up_to_message_id) FROM conversation_user_clears
		UNION ALL SELECT CONCAT('g', id, ' ', is_recalled) FROM group_messages
		UNION ALL SELECT CONCAT('r', message_id, ' ', user_id) FROM group_message_read_status`)
}

func (e *syncTestEnv) seedEventData(t *testing.T) {
	t.Helper()
	e.insertMessage(t, 1, syncAlice, syncBob, time.Minute)
	e.insertMessage(t, 2, syncBob, syncAlice, time.Minute)
	e.insertMessage(t, 3, syncBob, syncAlice, time.Minute)
	e.insertMessage(t, 4, syncBob, syncAlice, time.Minute)
	e.insertMessage(t, 5, syncAlice, syncBob, time.Minute)
	sessionExec(t, e.o, `UPDATE messages SET read_at = '2026-01-01 00:00:00' WHERE id = 2`)
	// 别人的会话，id 更大，不能影响事件范围
	sessionExec(t, e.o, `INSERT INTO messages (id, conversation_id, from_user_id, to_user_id, message_key, created_at, updated_at) VALUES (9, 2, ?, ?, 'k9', NOW(), NOW())`, syncBob, syncCarol)
	e.insertGroupMessage(t, 1, syncAlice, 1, false, time.Minute)
	e.insertGroupMessage(t, 2, syncBob, 1, false, time.Minute)
	e.insertGroupMessage(t, 3, syncAlice, 1, false, time.Minute)
}

type eventOp struct {
	name, method, path string
	body               map[string]interface{}
	users              []int64 // 谁收到事件
	event              string
	repeatNoEvent      bool // 再做一次没有改动，不能再写事件
}

func eventOps() []eventOp {
	conv, group := map[string]interface{}{"conversation_id": syncConv}, map[string]interface{}{"group_id": syncGroup}
	me, both := []int64{syncAlice}, []int64{syncAlice, syncBob}
	return []eventOp{
		{"删除一条", "POST", "/messages/delete", map[string]interface{}{"message_id": 2}, both, `message_deleted {"conversation_id":1,"message_id":2}`, true},
		{"删除整段", "POST", "/messages/delete-conversation", conv, both, `conversation_deleted {"conversation_id":1,"from_user_id":0,"up_to_message_id":5}`, true},
		{"旧版只删自己发的", "POST", "/messages/delete-my-messages", conv, both, `conversation_deleted {"conversation_id":1,"from_user_id":990401,"up_to_message_id":5}`, true},
		{"只为我清空", "POST", "/messages/clear-conversation-for-me", conv, me, `conversation_cleared {"conversation_id":1,"up_to_message_id":5}`, false},
		{"会话已读，上限是这次标记的最大 id", "PUT", "/messages/conversation-read", conv, me, `conversation_read {"conversation_id":1,"up_to_message_id":4}`, true},
		{"按 id 已读，只含真正改动的", "PUT", "/messages/status", map[string]interface{}{"status": "read", "message_ids": []int64{1, 2, 3, 9}}, me, `messages_read {"message_ids":[3]}`, true},
		{"撤回群消息", "POST", "/groups/messages/recall", map[string]interface{}{"message_id": 1}, []int64{syncAlice, syncBob, syncCarol}, `group_message_recalled {"group_id":1,"message_id":1}`, true},
		{"群全部已读", "POST", "/groups/messages/mark-all-read", group, me, `group_read {"group_id":1,"up_to_message_id":3}`, true},
		{"群单条已读", "POST", "/groups/messages/mark-read", map[string]interface{}{"group_id": syncGroup, "message_id": 2}, me, `group_message_read {"group_id":1,"message_id":2}`, true},
	}
}

func TestSyncEvents_WrittenWithData(t *testing.T) {
	for _, op := range eventOps() {
		t.Run(op.name, func(t *testing.T) {
			e := setupSyncTest(t)
			e.seedEventData(t)
			before := e.data(t)
			if r := e.call(t, syncAlice, op.method, op.path, op.body); r.Code != conf.SUCCESS {
				t.Fatalf("code=%d msg=%s", r.Code, r.Msg)
			}
			var want []string
			calls := map[int64]selfSyncCall{}
			for _, uid := range op.users {
				want = append(want, fmt.Sprintf("%d %s", uid, op.event))
				except := ""
				if uid == syncAlice {
					except = syncDevice
				}
				calls[uid] = selfSyncCall{uid, except, map[string]interface{}{"kind": "events"}}
			}
			if got := e.events(t); got != strings.Join(want, "\n") {
				t.Fatalf("事件 got:\n%s\nwant:\n%s", got, strings.Join(want, "\n"))
			}
			if e.data(t) == before {
				t.Fatal("数据没有变化")
			}
			e.expectSelfSync(t, calls)
			if op.repeatNoEvent {
				e.call(t, syncAlice, op.method, op.path, op.body)
				if got := e.events(t); got != strings.Join(want, "\n") {
					t.Fatalf("没有改动不应再写事件:\n%s", got)
				}
			}
			// 接收者能从接口拉到
			r := e.get(t, op.users[len(op.users)-1], "/sync/events?after_id=0")
			if items := r.Data["events"].([]interface{}); len(items) != 1 {
				t.Fatalf("应拉到 1 条事件, got %v", items)
			}
		})
	}
}

// 写事件失败时，数据修改必须一起回滚，接口返回错误
func TestSyncEvents_RollBackTogether(t *testing.T) {
	for _, op := range eventOps() {
		t.Run(op.name, func(t *testing.T) {
			e := setupSyncTest(t)
			e.seedEventData(t)
			before := e.data(t)
			sessionExec(t, e.o, `DROP TABLE sync_events`)
			if r := e.call(t, syncAlice, op.method, op.path, op.body); r.Code == conf.SUCCESS {
				t.Error("应返回错误")
			}
			if after := e.data(t); after != before {
				t.Errorf("数据没有回滚:\n%s\n原来:\n%s", after, before)
			}
			e.expectNoSelfSync(t)
		})
	}
}

func TestMarkMessagesRead_SplitsEvents(t *testing.T) {
	e := setupSyncTest(t)
	ids := []int64{}
	for id := int64(1); id <= 120; id++ {
		e.insertMessage(t, id, syncBob, syncAlice, time.Minute)
		ids = append(ids, id)
	}
	r := e.call(t, syncAlice, "PUT", "/messages/status", map[string]interface{}{"status": "read", "message_ids": ids})
	if r.Code != conf.SUCCESS || r.Data["updated_count"] != float64(120) {
		t.Fatalf("code=%d data=%v", r.Code, r.Data)
	}
	var sizes []int
	for _, it := range e.get(t, syncAlice, "/sync/events?after_id=0").Data["events"].([]interface{}) {
		sizes = append(sizes, len(it.(map[string]interface{})["payload"].(map[string]interface{})["message_ids"].([]interface{})))
	}
	if !reflect.DeepEqual(sizes, []int{50, 50, 20}) {
		t.Fatalf("每条事件最多 50 个, got %v", sizes)
	}
}

func TestSyncEventsAPI_AfterID(t *testing.T) {
	e := setupSyncTest(t)
	sessionExec(t, e.o, `INSERT INTO sync_events VALUES (7, ?, 'group_read', '{"group_id":1}', ?)`, syncAlice, e.now.Add(-time.Minute))
	r := e.get(t, syncAlice, "/sync/events")
	if n := len(r.Data["events"].([]interface{})); n != 0 || nextAfter(r) != 7 || r.Data["min_available_id"] != float64(7) {
		t.Fatalf("不带 after_id: %v", r.Data)
	}
	r = e.get(t, syncAlice, "/sync/events?after_id=0&limit=9999")
	if n := len(r.Data["events"].([]interface{})); n != 1 || nextAfter(r) != 7 {
		t.Fatalf("after_id=0 应返回事件: %v", r.Data)
	}
	for _, bad := range []string{"abc", "-1"} {
		if r := e.call(t, syncAlice, "GET", "/sync/events?after_id="+bad, nil); r.Code != conf.PARAMS_ERROR {
			t.Errorf("after_id=%s: code got %d", bad, r.Code)
		}
	}
}

func (e *syncTestEnv) distribute(t *testing.T, from int64, version int, targets ...int64) keyTestResp {
	t.Helper()
	keys := []map[string]interface{}{}
	for _, uid := range targets {
		keys = append(keys, map[string]interface{}{"user_id": uid, "encrypted_key": fmt.Sprintf("by-%d", from)})
	}
	return e.call(t, from, "POST", "/groups/distribute-key", map[string]interface{}{"group_id": syncGroup, "key_version": version, "keys": keys})
}

func (e *syncTestEnv) packages(t *testing.T) string {
	return e.dump(t, `SELECT CONCAT(user_id, ' ', encrypted_key, ' ', distributor_user_id) FROM group_encrypted_keys ORDER BY user_id`)
}

func TestDistributeGroupKey_Checks(t *testing.T) {
	const (
		admin    = int64(990404)
		member   = int64(990405)
		stranger = int64(990406)
	)
	setup := func(t *testing.T) *syncTestEnv {
		e := setupSyncTest(t)
		for uid, role := range map[int64]string{admin: "admin", member: "member", stranger: ""} {
			sessionExec(t, e.o, `INSERT INTO users (id, phone_number, username, created_at, updated_at) VALUES (?, ?, ?, NOW(), NOW())`, uid, fmt.Sprint(uid), fmt.Sprint(uid))
			sessionExec(t, e.o, `INSERT INTO devices (user_id, device_id, install_id, device_type, created_at, updated_at) VALUES (?, ?, ?, 'ios', NOW(), NOW())`, uid, syncDevice, syncDevice)
			if role != "" {
				sessionExec(t, e.o, `INSERT INTO group_members (group_id, user_id, role, joined_at) VALUES (?, ?, ?, NOW())`, syncGroup, uid, role)
			}
		}
		// Carol 已有 Bob 分发的包裹
		sessionExec(t, e.o, `INSERT INTO group_encrypted_keys (group_id, user_id, encrypted_key, distributor_user_id, key_version, created_at) VALUES (?, ?, 'old', ?, 1, NOW())`, syncGroup, syncCarol, syncBob)
		return e
	}

	t.Run("版本不是 1 整个请求拒绝", func(t *testing.T) {
		e := setup(t)
		before := e.packages(t)
		for _, v := range []int{0, 2, -1} {
			if r := e.distribute(t, syncAlice, v, syncAlice, member); r.Code != conf.PARAMS_ERROR {
				t.Errorf("version=%d: code got %d", v, r.Code)
			}
		}
		if e.packages(t) != before {
			t.Error("不应写入任何包裹")
		}
	})

	t.Run("逐条跳过，其余照常保存", func(t *testing.T) {
		e := setup(t)
		r := e.distribute(t, member, 1, syncAlice, syncCarol, stranger, admin, member)
		want := map[string]interface{}{
			"saved":             []interface{}{float64(admin), float64(member)},
			"distributed_count": float64(2),
			"rejected": []interface{}{
				map[string]interface{}{"user_id": float64(syncAlice), "reason": "owner_only"},
				map[string]interface{}{"user_id": float64(syncCarol), "reason": "overwrite_forbidden"},
				map[string]interface{}{"user_id": float64(stranger), "reason": "not_member"},
			},
		}
		if r.Code != conf.SUCCESS || !reflect.DeepEqual(r.Data, want) {
			t.Fatalf("code=%d data=%v", r.Code, r.Data)
		}
		if got := e.packages(t); got != fmt.Sprintf("%d old %d\n%d by-%d %d\n%d by-%d %d", syncCarol, syncBob, admin, member, member, member, member, member) {
			t.Fatalf("包裹:\n%s", got)
		}
		// 给自己写的，通知自己的其他设备
		e.expectSelfSync(t, map[int64]selfSyncCall{member: {member, syncDevice, map[string]interface{}{"kind": "group_key", "group_id": syncGroup}}})
	})

	t.Run("只分发给别人，也通知自己的其他设备", func(t *testing.T) {
		e := setup(t)
		if r := e.distribute(t, admin, 1, member); r.Code != conf.SUCCESS {
			t.Fatalf("code got %d", r.Code)
		}
		e.expectSelfSync(t, map[int64]selfSyncCall{admin: {admin, syncDevice, map[string]interface{}{"kind": "group_key", "group_id": syncGroup}}})
	})

	t.Run("全部被拒才报错", func(t *testing.T) {
		e := setup(t)
		for _, from := range []int64{admin, member} { // 管理员也不能写群主的包裹
			if r := e.distribute(t, from, 1, syncAlice); r.Code != conf.GROUP_KEY_FORBIDDEN {
				t.Errorf("from=%d: code got %d", from, r.Code)
			}
		}
		e.expectNoSelfSync(t)
	})

	t.Run("群主自包和有权覆盖的人", func(t *testing.T) {
		e := setup(t)
		for i := 0; i < 2; i++ { // 重复上传是覆盖自己的
			if r := e.distribute(t, syncAlice, 1, syncAlice); r.Code != conf.SUCCESS {
				t.Fatalf("群主给自己写: code=%d", r.Code)
			}
		}
		for _, from := range []int64{syncBob, admin, syncAlice} { // 原分发者、管理员、群主
			if r := e.distribute(t, from, 1, syncCarol); r.Code != conf.SUCCESS {
				t.Errorf("from=%d 应能覆盖: code=%d", from, r.Code)
			}
		}
		// 覆盖之后原分发者变成群主，Bob 不能再覆盖
		if r := e.distribute(t, syncBob, 1, syncCarol); r.Code != conf.GROUP_KEY_FORBIDDEN {
			t.Errorf("Bob 不再是分发者: code=%d", r.Code)
		}
	})

	t.Run("并发分发只有一个人写成", func(t *testing.T) {
		e := setup(t)
		for i := 0; i < 20; i++ {
			sessionExec(t, e.o, `DELETE FROM group_encrypted_keys`)
			var wg sync.WaitGroup
			errs := make([]error, 2)
			for j, from := range []int64{syncBob, member} {
				wg.Add(1)
				go func() {
					defer wg.Done()
					errs[j] = social.SaveGroupEncryptedKey(syncGroup, syncCarol, from, "x", social.GroupKeyVersion)
				}()
			}
			wg.Wait()
			if (errs[0] == nil) == (errs[1] == nil) || (errs[0] != social.ErrGroupKeyNoOverwrite && errs[1] != social.ErrGroupKeyNoOverwrite) {
				t.Fatalf("第 %d 轮: %v", i, errs)
			}
		}
	})
}

func TestUpdateMemberRole_OnlyAdminOrMember(t *testing.T) {
	e := setupSyncTest(t)
	for _, tc := range []struct {
		role string
		code int64
		want string // 之后 Bob 的角色
	}{
		{"owner", conf.PARAMS_ERROR, "member"},
		{"", conf.PARAMS_ERROR, "member"},
		{"Owner", conf.PARAMS_ERROR, "member"},
		{"admin", conf.SUCCESS, "admin"},
		{"member", conf.SUCCESS, "member"},
	} {
		r := e.call(t, syncAlice, "POST", "/groups/update-role", map[string]interface{}{"group_id": syncGroup, "user_id": syncBob, "role": tc.role})
		got := e.dump(t, fmt.Sprintf(`SELECT role FROM group_members WHERE user_id = %d`, syncBob))
		if r.Code != tc.code || got != tc.want {
			t.Errorf("role=%q: code got %d, 角色 got %s", tc.role, r.Code, got)
		}
	}
	// 群主不能把自己降级
	for _, role := range []string{"admin", "member"} {
		r := e.call(t, syncAlice, "POST", "/groups/update-role", map[string]interface{}{"group_id": syncGroup, "user_id": syncAlice, "role": role})
		if got := e.dump(t, fmt.Sprintf(`SELECT role FROM group_members WHERE user_id = %d`, syncAlice)); r.Code != conf.FORBIDDEN || got != "owner" {
			t.Errorf("群主改自己为 %s: code got %d, 角色 got %s", role, r.Code, got)
		}
	}
}

func TestMarkGroupMessageAsRead_MembersOnly(t *testing.T) {
	e := setupSyncTest(t)
	e.insertGroupMessage(t, 1, syncAlice, 1, false, time.Minute)
	sessionExec(t, e.o, `DELETE FROM group_members WHERE user_id = ?`, syncCarol)
	before := e.data(t)
	body := map[string]interface{}{"group_id": syncGroup, "message_id": 1}
	if r := e.call(t, syncCarol, "POST", "/groups/messages/mark-read", body); r.Code != conf.FORBIDDEN {
		t.Errorf("非成员: code got %d", r.Code)
	}
	if e.data(t) != before || e.events(t) != "" {
		t.Error("非成员不应写入已读记录或事件")
	}
	if r := e.call(t, syncBob, "POST", "/groups/messages/mark-read", body); r.Code != conf.SUCCESS {
		t.Errorf("成员: code got %d", r.Code)
	}
	// 通知在后台协程里发，要等它发完再结束，否则它会和测试缝的还原竞争
	e.expectSelfSync(t, map[int64]selfSyncCall{syncBob: {syncBob, syncDevice, map[string]interface{}{"kind": "events"}}})
}

func TestRerequestGroupKey(t *testing.T) {
	setup := func(t *testing.T) *syncTestEnv {
		e := setupSyncTest(t)
		original := rerequestKeyLimiter
		rerequestKeyLimiter = ratelimit.New(rerequestKeyMaxPerHour, time.Hour)
		t.Cleanup(func() { rerequestKeyLimiter = original })
		for _, uid := range []int64{syncAlice, syncBob, syncCarol} {
			sessionExec(t, e.o, `INSERT INTO group_encrypted_keys (group_id, user_id, encrypted_key, distributor_user_id, key_version, created_at) VALUES (?, ?, 'x', ?, 1, NOW())`, syncGroup, uid, syncAlice)
		}
		// Bob 在别的群的包裹不能被删
		sessionExec(t, e.o, `INSERT INTO group_encrypted_keys (group_id, user_id, encrypted_key, distributor_user_id, key_version, created_at) VALUES (2, ?, 'x', ?, 1, NOW())`, syncBob, syncAlice)
		return e
	}
	rows := func(t *testing.T, e *syncTestEnv) string {
		return strings.ReplaceAll(e.dump(t, `SELECT CONCAT(group_id, ':', user_id) FROM group_encrypted_keys ORDER BY group_id, user_id`), "\n", " ")
	}
	const all = "1:990401 1:990402 1:990403 2:990402"
	body := map[string]interface{}{"group_id": syncGroup}

	t.Run("只删自己在这个群的，重新出现在缺密钥成员里", func(t *testing.T) {
		e := setup(t)
		for i := 0; i < 2; i++ { // 第二次已经没有行，也要成功
			if r := e.call(t, syncBob, "POST", "/groups/rerequest-key", body); r.Code != conf.SUCCESS {
				t.Fatalf("第 %d 次: code=%d", i+1, r.Code)
			}
		}
		if got := rows(t, e); got != "1:990401 1:990403 2:990402" {
			t.Fatalf("剩下的包裹: %s", got)
		}
		missing := e.get(t, syncAlice, "/groups/key-status?group_id=1").Data["members_without_key"]
		if !reflect.DeepEqual(missing, []interface{}{float64(syncBob)}) {
			t.Fatalf("缺密钥成员 got %v", missing)
		}
		// 确认后能重新分发
		if r := e.distribute(t, syncAlice, 1, syncBob); r.Code != conf.SUCCESS || rows(t, e) != all {
			t.Fatalf("重新分发: code=%d 包裹=%s", r.Code, rows(t, e))
		}
	})

	t.Run("无权的调用不删任何行", func(t *testing.T) {
		e := setup(t)
		sessionExec(t, e.o, `DELETE FROM group_members WHERE user_id = ?`, syncCarol)
		pending, err := utils.GenerateToken(utils.TokenParams{UserID: syncBob, DeviceID: syncDevice, State: utils.TokenStatePending})
		if err != nil {
			t.Fatal(err)
		}
		for _, tc := range []struct {
			name, token string
			body        map[string]interface{}
			want        int64
		}{
			{"群主", e.token(t, syncAlice), body, conf.GROUP_KEY_FORBIDDEN},
			{"非成员", e.token(t, syncCarol), body, conf.FORBIDDEN},
			{"待授权 token", pending, body, conf.DEVICE_NOT_AUTHORIZED},
			{"没有 group_id", e.token(t, syncBob), map[string]interface{}{}, conf.PARAMS_ERROR},
		} {
			if r := post(t, e.h, "/groups/rerequest-key", tc.token, tc.body); r.Code != tc.want {
				t.Errorf("%s: code got %d, want %d", tc.name, r.Code, tc.want)
			}
		}
		if got := rows(t, e); got != all {
			t.Errorf("包裹被删了: %s", got)
		}
	})

	t.Run("每个账号每小时 20 次", func(t *testing.T) {
		e := setup(t)
		for i := 1; i <= 21; i++ {
			want := conf.SUCCESS
			if i == 21 {
				want = conf.SMS_SEND_TOO_FREQUENT
			}
			if r := e.call(t, syncBob, "POST", "/groups/rerequest-key", body); r.Code != want {
				t.Fatalf("第 %d 次: code got %d, want %d", i, r.Code, want)
			}
		}
		if r := e.call(t, syncCarol, "POST", "/groups/rerequest-key", body); r.Code != conf.SUCCESS {
			t.Fatalf("别的账号不受影响: code=%d", r.Code)
		}
	})
}

// 已读时间都由程序传入，私聊、群单条、群全部三种写法存的是同一个时区。
// 数据库会话时区和本机不同时才测得出来，所以先确认它们不同。
func TestReadAtUsesAppClock(t *testing.T) {
	e := setupSyncTest(t)
	e.insertMessage(t, 1, syncBob, syncAlice, time.Minute)
	e.insertGroupMessage(t, 1, syncBob, 1, false, time.Minute)
	e.insertGroupMessage(t, 2, syncBob, 1, false, time.Minute)

	var dbNow time.Time
	if err := e.o.Raw("SELECT NOW()").QueryRow(&dbNow); err != nil {
		t.Fatal(err)
	}
	if d := time.Since(dbNow).Abs(); d < 10*time.Minute {
		t.Skip("数据库时区和本机相同，测不出差别")
	}

	for _, c := range []struct {
		method, path string
		body         map[string]interface{}
	}{
		{"PUT", "/messages/status", map[string]interface{}{"status": "read", "message_ids": []int64{1}}},
		{"POST", "/groups/messages/mark-read", map[string]interface{}{"group_id": syncGroup, "message_id": 1}},
		{"POST", "/groups/messages/mark-all-read", map[string]interface{}{"group_id": syncGroup}},
	} {
		if r := e.call(t, syncAlice, c.method, c.path, c.body); r.Code != conf.SUCCESS {
			t.Fatalf("%s: code=%d msg=%s", c.path, r.Code, r.Msg)
		}
	}
	for name, query := range map[string]string{
		"私聊":  "SELECT read_at FROM messages WHERE id = 1",
		"群单条": "SELECT read_at FROM group_message_read_status WHERE message_id = 1",
		"群全部": "SELECT read_at FROM group_message_read_status WHERE message_id = 2",
	} {
		var at time.Time
		if err := e.o.Raw(query).QueryRow(&at); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if d := time.Since(at).Abs(); d > time.Minute {
			t.Errorf("%s已读时间和现在差 %v", name, d)
		}
	}
	if n, err := social.GetUnreadGroupMessagesCount(syncGroup, syncAlice); err != nil || n != 0 {
		t.Errorf("群未读数 got %d, %v", n, err)
	}
}
