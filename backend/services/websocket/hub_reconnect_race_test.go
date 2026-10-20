package websocket

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	gws "github.com/gorilla/websocket"
)

// newTestClient 通过 httptest 建立一条真实的 WebSocket 连接，
// 返回用服务端侧 conn 构造的 Client（与生产路径一致，Close 可正常关闭底层连接）。
func newTestClient(t *testing.T, h *Hub, userID int64, deviceID string) *Client {
	t.Helper()

	upgrader := gws.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	connCh := make(chan *gws.Conn, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			t.Errorf("升级 WebSocket 失败: %v", err)
			return
		}
		connCh <- conn
	}))
	t.Cleanup(srv.Close)

	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http")
	peer, _, err := gws.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatalf("拨号失败: %v", err)
	}
	t.Cleanup(func() { peer.Close() })

	client := NewClient(h, <-connCh, userID, deviceID)
	t.Cleanup(client.Close)
	return client
}

// TestReplaceSameDeviceClosesOldClient 同 deviceID 重连时，被替换的旧连接必须被关闭，
// 否则旧连接成为僵尸：占着资源，其 ReadPump 迟迟不退出。
func TestReplaceSameDeviceClosesOldClient(t *testing.T) {
	h := NewHub(DefaultConfig(), nil, nil)
	old := newTestClient(t, h, 1, "dev-A")
	newer := newTestClient(t, h, 1, "dev-A")

	if replaced := h.addClient(old); replaced != nil {
		t.Fatalf("首次注册不应有被替换的客户端")
	}
	replaced := h.addClient(newer)

	if replaced != old {
		t.Fatalf("同设备重连应返回被替换的旧客户端")
	}
	if !old.IsClosed() {
		t.Fatalf("被替换的旧连接应被关闭")
	}
	if newer.IsClosed() {
		t.Fatalf("新连接不应被关闭")
	}
}

// TestStaleUnregisterKeepsNewerClient 同 deviceID 快速重连后，
// 旧连接迟到的注销（ReadPump 退出触发）不得把新连接从连接表中误删。
// 这是"用户自认为在线、服务端认为离线、实时消息静默丢失"的根因。
func TestStaleUnregisterKeepsNewerClient(t *testing.T) {
	h := NewHub(DefaultConfig(), nil, nil)
	old := newTestClient(t, h, 1, "dev-A")
	newer := newTestClient(t, h, 1, "dev-A")

	h.addClient(old)
	h.addClient(newer)

	// 模拟旧连接的 ReadPump 迟到注销
	removed, _ := h.removeClient(old)
	if removed {
		t.Fatalf("迟到注销的是旧实例，不应移除连接表中的新连接")
	}
	if !h.IsUserOnline(1) {
		t.Fatalf("新连接仍然存活，用户应在线")
	}
	devices := h.snapshotDevices(1)
	if len(devices) != 1 || devices[0] != newer {
		t.Fatalf("连接表中应只有新连接实例, got %d 个", len(devices))
	}

	// 新连接自己的注销应正常生效
	removed, lastDevice := h.removeClient(newer)
	if !removed || !lastDevice {
		t.Fatalf("新连接注销应生效且为最后一个设备, removed=%v lastDevice=%v", removed, lastDevice)
	}
	if h.IsUserOnline(1) {
		t.Fatalf("最后一个设备注销后用户应离线")
	}
}

// TestReplaceSameDeviceKeepsActiveCount 同设备替换后活跃连接数应保持不变：
// 新连接 +1、被替换的旧连接退役 -1（旧连接迟到的注销已不再计数）。
func TestReplaceSameDeviceKeepsActiveCount(t *testing.T) {
	h := NewHub(DefaultConfig(), nil, nil)
	old := newTestClient(t, h, 1, "dev-A")
	newer := newTestClient(t, h, 1, "dev-A")

	h.addClient(old)
	h.addClient(newer)
	h.removeClient(old) // 迟到注销：no-op

	if active := atomic.LoadInt64(&h.stats.ActiveConnections); active != 1 {
		t.Fatalf("同设备替换后 ActiveConnections 应为 1, got %d", active)
	}
}

// TestEvictOldestDeviceDecrementsActiveCount 超限踢掉最旧设备后活跃数应随之递减：
// 被踢设备的条目已从连接表直接删除，其迟到注销不会再计数，递减必须发生在踢出时。
func TestEvictOldestDeviceDecrementsActiveCount(t *testing.T) {
	cfg := DefaultConfig()
	cfg.MaxConnPerUser = 1
	h := NewHub(cfg, nil, nil)

	devA := newTestClient(t, h, 1, "dev-A")
	devB := newTestClient(t, h, 1, "dev-B")

	h.addClient(devA)
	h.addClient(devB) // 超限，踢掉 dev-A

	if active := atomic.LoadInt64(&h.stats.ActiveConnections); active != 1 {
		t.Fatalf("踢掉最旧设备后 ActiveConnections 应为 1, got %d", active)
	}
	if !devA.IsClosed() {
		t.Fatalf("被踢的 dev-A 应被关闭")
	}
}

// TestCleanupStaleConnectionsHandsOffToUnregister 清理超时连接只关连接、交给 Run 协程走正常注销，不自己删条目：
// 删条目、减活跃数、通知好友离线都由 unregisterClient 统一完成，上下线事件的时间戳因此只在 Run 协程里按顺序取。
// 清理若自己删条目再在锁外补发 offline，Run 在间隙处理同一用户的重新注册会先取到更小的 online 时间戳，
// 好友端会把在线的人显示成离线。
func TestCleanupStaleConnectionsHandsOffToUnregister(t *testing.T) {
	h := NewHub(DefaultConfig(), nil, nil)

	stale := newTestClient(t, h, 1, "dev-A")
	fresh := newTestClient(t, h, 1, "dev-B")

	h.addClient(stale)
	h.addClient(fresh)

	// 将 dev-A 的心跳时间拨到超时阈值之前
	stale.mu.Lock()
	stale.lastPing = time.Now().Add(-3 * h.config.PongWait)
	stale.mu.Unlock()

	h.cleanupStaleConnections()

	if !stale.IsClosed() {
		t.Fatalf("超时连接应被关闭")
	}
	if fresh.IsClosed() {
		t.Fatalf("未超时的连接不应被关闭")
	}
	if n := len(h.Unregister); n != 1 {
		t.Fatalf("应只把超时连接交给注销, got %d 个", n)
	}
	if got := <-h.Unregister; got != stale {
		t.Fatalf("交给注销的应是超时的 dev-A")
	}

	// 模拟 Run 协程处理这次注销：dev-B 仍在线，不是最后一台设备
	removed, lastDevice := h.removeClient(stale)
	if !removed || lastDevice {
		t.Fatalf("应移除 dev-A 且用户仍有设备在线, removed=%v lastDevice=%v", removed, lastDevice)
	}
	if active := atomic.LoadInt64(&h.stats.ActiveConnections); active != 1 {
		t.Fatalf("注销后 ActiveConnections 应为 1, got %d", active)
	}
	devices := h.snapshotDevices(1)
	if len(devices) != 1 || devices[0] != fresh {
		t.Fatalf("连接表中应只剩 dev-B")
	}

	// 被清理连接的 ReadPump 退出时还会再投一次注销，必须是空操作
	if removed, _ := h.removeClient(stale); removed {
		t.Fatalf("迟到的重复注销不应再移除任何连接")
	}
	if active := atomic.LoadInt64(&h.stats.ActiveConnections); active != 1 {
		t.Fatalf("重复注销不应再递减, got %d", active)
	}
}

// TestCleanupStaleConnectionsLastDeviceGoesOffline 清理掉用户最后一台设备时，交给注销后
// removeClient 应报告 lastDevice=true——这正是 unregisterClient 通知好友离线的门控。
// 清理若自己先删了条目，迟到的注销会被判为实例不匹配而忽略，好友端永远收不到 offline。
func TestCleanupStaleConnectionsLastDeviceGoesOffline(t *testing.T) {
	h := NewHub(DefaultConfig(), nil, nil)

	stale := newTestClient(t, h, 1, "dev-A")
	h.addClient(stale)

	stale.mu.Lock()
	stale.lastPing = time.Now().Add(-3 * h.config.PongWait)
	stale.mu.Unlock()

	h.cleanupStaleConnections()

	// 清理本身不改连接表，条目留给注销路径删
	if !h.IsUserOnline(1) {
		t.Fatalf("清理不应自己删条目")
	}
	if n := len(h.Unregister); n != 1 {
		t.Fatalf("应把超时连接交给注销, got %d 个", n)
	}

	removed, lastDevice := h.removeClient(<-h.Unregister)
	if !removed || !lastDevice {
		t.Fatalf("注销应移除最后一台设备, removed=%v lastDevice=%v", removed, lastDevice)
	}
	if h.IsUserOnline(1) {
		t.Fatalf("最后一台设备注销后用户应离线")
	}
}

// TestReplaceAtDeviceLimitDoesNotEvictOtherDevice 设备数达到上限时，
// 同 deviceID 重连是原地替换、不增加设备数，不应误踢其他设备。
func TestReplaceAtDeviceLimitDoesNotEvictOtherDevice(t *testing.T) {
	cfg := DefaultConfig()
	cfg.MaxConnPerUser = 2
	h := NewHub(cfg, nil, nil)

	devA := newTestClient(t, h, 1, "dev-A")
	devB := newTestClient(t, h, 1, "dev-B")
	devA2 := newTestClient(t, h, 1, "dev-A")

	h.addClient(devA)
	h.addClient(devB)
	h.addClient(devA2) // 已达上限，但这是同设备替换

	devices := h.snapshotDevices(1)
	if len(devices) != 2 {
		t.Fatalf("同设备替换不应改变设备数, got %d", len(devices))
	}
	foundB := false
	for _, c := range devices {
		if c == devB {
			foundB = true
		}
	}
	if !foundB {
		t.Fatalf("同设备替换不应踢掉其他设备 dev-B")
	}
	if devB.IsClosed() {
		t.Fatalf("dev-B 不应被关闭")
	}
}
