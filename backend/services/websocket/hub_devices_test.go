// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package websocket

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	gws "github.com/gorilla/websocket"

	"secure-chat/pkg/redis"

	"secure-chat/utils/testenv"

	"secure-chat/utils"
)

// 多设备连接、按设备收发、离线队列入队条件（规格 1.6、3.7）。
// 用到离线队列的用例要真实 Redis，未设置 TEST_REDIS_ADDR 则跳过。

func testDeviceID(i int) string { return fmt.Sprintf("%032x", i) }

func waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("等待超时: %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// startTestHub 运行 Hub 主循环，测试结束时关闭
func startTestHub(t *testing.T, q *OfflineQueue) *Hub {
	t.Helper()
	h := NewHub(DefaultConfig(), nil, q)
	go h.Run()
	t.Cleanup(h.Shutdown)
	return h
}

// dialTestHub 走生产路径（注册通道加读写协程）建立连接，返回客户端一侧
func dialTestHub(t *testing.T, h *Hub, userID int64, deviceID string) *gws.Conn {
	t.Helper()
	upgrader := gws.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	created := make(chan *Client, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			t.Errorf("升级 WebSocket 失败: %v", err)
			return
		}
		c := NewClient(h, conn, userID, deviceID)
		h.Register <- c
		go c.WritePump()
		go c.ReadPump()
		created <- c
	}))
	t.Cleanup(srv.Close)
	peer, _, err := gws.DefaultDialer.Dial("ws"+strings.TrimPrefix(srv.URL, "http"), nil)
	if err != nil {
		t.Fatalf("拨号失败: %v", err)
	}
	t.Cleanup(func() { peer.Close() })
	c := <-created
	waitFor(t, "连接登记", func() bool { return slices.Contains(h.snapshotDevices(userID), c) })
	return peer
}

func testOfflineQueue(t *testing.T, userIDs ...int64) *OfflineQueue {
	t.Helper()
	addr := os.Getenv("TEST_REDIS_ADDR")
	if addr == "" {
		t.Skip("未设置 TEST_REDIS_ADDR，跳过离线队列测试")
	}
	redis.Init(&redis.Opt{AliasName: "default", Addrs: []string{addr}, DB: testenv.RedisDB(), PoolSize: 5})
	q := NewOfflineQueue(time.Minute)
	clear := func() {
		for _, id := range userIDs {
			if _, err := redis.RDB().Del(q.queueKey(id), legacySeenKey(id)); err != nil {
				t.Fatalf("Redis 不可用: %v", err)
			}
		}
	}
	clear()
	t.Cleanup(clear)
	return q
}

func queuedKeys(q *OfflineQueue, userID int64) []string {
	keys := []string{}
	for _, m := range q.Pop(userID) {
		keys = append(keys, m.MessageKey)
	}
	return keys
}

// TestEightDevicesOnline 同一账号 8 台设备同时在线，都能收到消息，没有连接被关闭。
func TestEightDevicesOnline(t *testing.T) {
	const user = int64(990301)
	h := startTestHub(t, nil)
	var peers []*gws.Conn
	for i := 0; i < 8; i++ {
		peers = append(peers, dialTestHub(t, h, user, testDeviceID(i)))
	}
	if ids, err := h.OnlineDeviceIDs(user); err != nil || len(ids) != 8 {
		t.Fatalf("应有 8 台在线, got %d, err=%v", len(ids), err)
	}
	if !h.SendToUser(&WebSocketMessage{Type: MessageTypeText, ToUserID: user}) {
		t.Fatal("发送失败")
	}
	for _, p := range peers {
		readUntil(t, p, MessageTypeText)
	}
}

func TestSendToUserExcept(t *testing.T) {
	h := NewHub(DefaultConfig(), nil, nil)
	a, b, other := newTestClient(t, h, 1, "a"), newTestClient(t, h, 1, "b"), newTestClient(t, h, 2, "a")
	for _, c := range []*Client{a, b, other} {
		h.addClient(c)
	}
	msg := &WebSocketMessage{Type: MessageTypeSelfSync}
	if n, err := h.SendToUserExcept(1, "a", msg); n != 1 || err != nil {
		t.Fatalf("got %d %v", n, err)
	}
	if len(drainTypes(a)) != 0 || len(drainTypes(b)) != 1 || len(drainTypes(other)) != 0 {
		t.Fatal("只有 b 应收到")
	}
	if n, _ := h.SendToUserExcept(1, "", msg); n != 2 {
		t.Fatalf("不排除时应投给 2 台, got %d", n)
	}
	if n, err := h.SendToUserExcept(3, "a", msg); n != 0 || err != nil {
		t.Fatalf("不在线应返回 0 和 nil, got %d %v", n, err)
	}
}

// TestDisconnectDevice 被移除的设备先收到 device_removed 再断开，另一台不受影响。
func TestDisconnectDevice(t *testing.T) {
	const user = int64(990302)
	h := startTestHub(t, nil)
	removed := dialTestHub(t, h, user, testDeviceID(1))
	kept := dialTestHub(t, h, user, testDeviceID(2))

	if n, err := h.DisconnectDevice(user, testDeviceID(1)); n != 1 || err != nil {
		t.Fatalf("got %d %v", n, err)
	}
	readUntil(t, removed, MessageTypeDeviceRemoved)
	if _, _, err := removed.ReadMessage(); err == nil {
		t.Fatal("通知之后连接应断开")
	}
	waitFor(t, "注销", func() bool { return len(h.snapshotDevices(user)) == 1 })
	if ids, _ := h.OnlineDeviceIDs(user); !slices.Equal(ids, []string{testDeviceID(2)}) {
		t.Fatalf("在线设备 got %v", ids)
	}
	h.SendToUser(&WebSocketMessage{Type: MessageTypeText, ToUserID: user})
	readUntil(t, kept, MessageTypeText)

	if n, err := h.DisconnectDevice(user, testDeviceID(9)); n != 0 || err != nil {
		t.Fatalf("不在线应返回 0 和 nil, got %d %v", n, err)
	}
}

// TestRevokedClientStopsImmediately 通知写出之前就不再收发，写不出去时到时强制关闭。
func TestRevokedClientStopsImmediately(t *testing.T) {
	h := NewHub(DefaultConfig(), nil, nil)
	c := newTestClient(t, h, 1, "a") // 没有 WritePump，通知一直写不出去
	h.addClient(c)
	if n, _ := h.DisconnectDevice(1, "a"); n != 1 {
		t.Fatalf("got %d", n)
	}
	if c.Send(&WebSocketMessage{Type: MessageTypeText}) {
		t.Fatal("移除后不应再收消息")
	}
	if ids, _ := h.OnlineDeviceIDs(1); len(ids) != 0 {
		t.Fatalf("移除后不应算在线, got %v", ids)
	}
	if n, _ := h.DisconnectDevice(1, "a"); n != 0 {
		t.Fatalf("重复移除不应重复计数, got %d", n)
	}
	waitFor(t, "强制关闭", c.IsClosed)
}

// TestQueueOfflineCondition 入队条件：用过旧版，且没有旧版连接在线。
func TestQueueOfflineCondition(t *testing.T) {
	const user = int64(990303)
	q := testOfflineQueue(t, user)
	h := NewHub(DefaultConfig(), nil, q)
	msg := &WebSocketMessage{Type: MessageTypeText, MessageKey: "k"}

	h.QueueOfflineNotification(user, msg)
	if n := q.Count(user); n != 0 {
		t.Fatalf("没有 legacy_seen 不应入队, got %d", n)
	}

	q.MarkLegacySeen(user)
	if ttl, err := redis.RDB().TTL(legacySeenKey(user)); err != nil || ttl < 29*24*time.Hour || ttl > legacySeenTTL {
		t.Fatalf("标记应 30 天过期, got %v %v", ttl, err)
	}
	h.addClient(newTestClient(t, h, user, testDeviceID(1)))
	h.QueueOfflineNotification(user, msg)
	if n := q.Count(user); n != 1 {
		t.Fatalf("只有新版在线时应入队, got %d", n)
	}

	legacy := newTestClient(t, h, user, utils.DefaultDeviceID)
	h.addClient(legacy)
	h.QueueOfflineNotification(user, msg)
	if n := q.Count(user); n != 1 {
		t.Fatalf("旧版在线时不应入队, got %d", n)
	}
	legacy.Close() // 已关闭但还没注销，不算在线
	h.QueueOfflineNotification(user, msg)
	if n := q.Count(user); n != 2 {
		t.Fatalf("旧版连接已关闭应入队, got %d", n)
	}
}

// TestOnlyLegacyDrainsQueue 新版连接不取也不删队列，旧版连接取走。
func TestOnlyLegacyDrainsQueue(t *testing.T) {
	const user = int64(990304)
	stubIsBlocked(t, func(int64, int64) bool { return false })
	q := testOfflineQueue(t, user)
	h := NewHub(DefaultConfig(), nil, q)
	if err := q.Push(user, &WebSocketMessage{Type: MessageTypeText}); err != nil {
		t.Fatal(err)
	}

	modern := newTestClient(t, h, user, testDeviceID(1))
	h.pushOfflineMessages(modern)
	if got := drainTypes(modern); len(got) != 0 || q.Count(user) != 1 || q.LegacySeen(user) {
		t.Fatalf("新版连接不应动队列和标记, 收到 %v, 队列 %d", got, q.Count(user))
	}
	legacy := newTestClient(t, h, user, utils.DefaultDeviceID)
	h.pushOfflineMessages(legacy)
	if got := drainTypes(legacy); len(got) != 1 || q.Count(user) != 0 || !q.LegacySeen(user) {
		t.Fatalf("旧版连接应取走队列并写标记, 收到 %v, 队列 %d", got, q.Count(user))
	}
}

// TestHandleMessageQueuesForOfflineLegacy 新版设备收到了，离线的旧版手机仍要有一份。
func TestHandleMessageQueuesForOfflineLegacy(t *testing.T) {
	const from, to = int64(990305), int64(990306)
	stubIsBlocked(t, func(int64, int64) bool { return false })
	q := testOfflineQueue(t, to)
	h := NewHub(DefaultConfig(), nil, q)
	sender, modern := newTestClient(t, h, from, testDeviceID(1)), newTestClient(t, h, to, testDeviceID(2))
	h.addClient(sender)
	h.addClient(modern)
	q.MarkLegacySeen(to)

	h.handleMessage(sender, &WebSocketMessage{Type: MessageTypeText, ToUserID: to, Ciphertext: "x", MessageKey: "k1"})
	h.handleMessage(sender, &WebSocketMessage{Type: MessageTypeText, ToUserID: to, ToDeviceID: testDeviceID(2), Ciphertext: "x", MessageKey: "k2"})
	if got := drainTypes(modern); len(got) != 2 {
		t.Fatalf("新版设备应收到两条, got %v", got)
	}
	if got := queuedKeys(q, to); !slices.Equal(got, []string{"k1"}) {
		t.Fatalf("只有没指定设备的那条应入队, got %v", got)
	}
}

// TestRequeueOnWriteFailure 写失败的那条和缓冲里剩下的都要回到队列，不能因为连接还没注销就当作在线。
func TestRequeueOnWriteFailure(t *testing.T) {
	const user = int64(990307)
	q := testOfflineQueue(t, user)
	q.MarkLegacySeen(user)
	h := NewHub(DefaultConfig(), nil, q)

	legacy := newTestClient(t, h, user, utils.DefaultDeviceID)
	h.addClient(legacy)
	legacy.Send(&WebSocketMessage{Type: MessageTypeText, MessageKey: "a"})
	legacy.Send(&WebSocketMessage{Type: MessageTypeText, MessageKey: "b"})
	legacy.conn.Close() // 只断底层连接，下一次写必然失败
	legacy.WritePump()
	got := queuedKeys(q, user)
	slices.Sort(got)
	if !slices.Equal(got, []string{"a", "b"}) {
		t.Fatalf("应回退 a、b, got %v", got)
	}

	// 新版连接断开时不回退：它自己会增量拉取
	modern := newTestClient(t, h, user, testDeviceID(1))
	modern.Send(&WebSocketMessage{Type: MessageTypeText, MessageKey: "c"})
	modern.Close()
	modern.WritePump()
	if n := q.Count(user); n != 0 {
		t.Fatalf("新版连接不应回退, got %d", n)
	}
}

// TestRequeueToReplacingClient 旧版连接被顶替时，没写出去的消息转给新连接。
func TestRequeueToReplacingClient(t *testing.T) {
	const user = int64(990308)
	q := testOfflineQueue(t, user)
	q.MarkLegacySeen(user)
	h := NewHub(DefaultConfig(), nil, q)
	old, newer := newTestClient(t, h, user, utils.DefaultDeviceID), newTestClient(t, h, user, utils.DefaultDeviceID)
	h.addClient(old)
	old.Send(&WebSocketMessage{Type: MessageTypeText, MessageKey: "a"})
	h.addClient(newer)
	old.WritePump()
	if got := drainTypes(newer); len(got) != 1 || q.Count(user) != 0 {
		t.Fatalf("应转给新连接, got %v, 队列 %d", got, q.Count(user))
	}
}

// 复核会查库，不能堵住 Hub 主循环；失效的断开，有效的保留。
func TestSessionRecheck_OutsideRunLoop(t *testing.T) {
	const user = int64(990302)
	h := startTestHub(t, nil)
	release := make(chan struct{})
	slow := newTestClient(t, h, user, testDeviceID(1))
	slow.SetSessionCheck(func() bool { <-release; return false })
	h.Register <- slow
	valid := newTestClient(t, h, user, testDeviceID(2))
	valid.SetSessionCheck(func() bool { return true })
	h.Register <- valid
	waitFor(t, "复核没返回时另一台仍能登记", func() bool { return slices.Contains(h.snapshotDevices(user), valid) })
	if !slow.isOpen() {
		t.Error("复核没有结果前不应断开")
	}
	close(release)
	waitFor(t, "失效的连接断开", slow.IsClosed)
	if !valid.isOpen() {
		t.Error("有效的连接不应断开")
	}
}

// 群发时一次查出谁用过旧版，结果要和逐个判断一致；Redis 出错按用过处理
func TestQueueOfflineBatch(t *testing.T) {
	const seen1, seen2, never = int64(990311), int64(990312), int64(990313)
	q := testOfflineQueue(t, seen1, seen2, never)
	h := NewHub(DefaultConfig(), nil, q)
	q.MarkLegacySeen(seen1)
	q.MarkLegacySeen(seen2)
	msgs := map[int64]*WebSocketMessage{}
	for _, id := range []int64{seen1, seen2, never} {
		msgs[id] = &WebSocketMessage{Type: MessageTypeGroupMessage, MessageKey: fmt.Sprint(id)}
	}
	h.QueueOfflineBatch(msgs)
	for id, want := range map[int64][]string{seen1: {fmt.Sprint(seen1)}, seen2: {fmt.Sprint(seen2)}, never: {}} {
		if got := queuedKeys(q, id); !slices.Equal(got, want) {
			t.Errorf("用户 %d got %v, want %v", id, got, want)
		}
	}

	redis.Init(&redis.Opt{AliasName: "broken", Addrs: []string{"127.0.0.1:1"}, PoolSize: 1})
	broken := &OfflineQueue{rdb: redis.RDB("broken"), expiration: time.Minute}
	if got := broken.LegacySeenUsers([]int64{seen1, never}); !got[seen1] || !got[never] {
		t.Errorf("出错应按用过处理, got %v", got)
	}
	if _, err := broken.CountLegacySeen([]int64{seen1}); err == nil {
		t.Error("上线前的统计出错必须报错")
	}
}

// 上线前预写标记：没有的写 30 天，已有的不动
func TestSeedLegacySeen(t *testing.T) {
	const fresh, marked = int64(990314), int64(990315)
	q := testOfflineQueue(t, fresh, marked)
	if err := redis.RDB().Set(legacySeenKey(marked), 1, time.Hour); err != nil {
		t.Fatal(err)
	}
	for id, want := range map[int64]bool{fresh: true, marked: false} {
		if ok, err := q.SeedLegacySeen(id); err != nil || ok != want {
			t.Fatalf("用户 %d got %v %v, want %v", id, ok, err, want)
		}
	}
	if ttl, err := redis.RDB().TTL(legacySeenKey(fresh)); err != nil || ttl < 29*24*time.Hour || ttl > legacySeenTTL {
		t.Errorf("新写的应 30 天过期, got %v %v", ttl, err)
	}
	if ttl, err := redis.RDB().TTL(legacySeenKey(marked)); err != nil || ttl <= 0 || ttl > time.Hour {
		t.Errorf("已有的不应改动, got %v %v", ttl, err)
	}
	if n, err := q.CountLegacySeen([]int64{fresh, marked, 990316}); err != nil || n != 2 {
		t.Errorf("统计 got %d %v", n, err)
	}
}
