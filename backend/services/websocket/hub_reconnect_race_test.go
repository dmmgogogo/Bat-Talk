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

// TestCleanupStaleConnectionsDecrementsActiveCount 清理超时连接与踢最旧设备同理：
// 条目直接删除后迟到注销不再计数，活跃数必须在清理时递减。
func TestCleanupStaleConnectionsDecrementsActiveCount(t *testing.T) {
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

	if active := atomic.LoadInt64(&h.stats.ActiveConnections); active != 1 {
		t.Fatalf("清理超时连接后 ActiveConnections 应为 1, got %d", active)
	}
	if !stale.IsClosed() {
		t.Fatalf("超时连接应被关闭")
	}
	devices := h.snapshotDevices(1)
	if len(devices) != 1 || devices[0] != fresh {
		t.Fatalf("连接表中应只剩 dev-B")
	}
}

// TestCleanupStaleConnectionsNotifiesOffline 超时清理掉用户最后一个设备时必须通知好友离线：
// 条目被直接删除后，迟到的注销会被 removeClient 判为实例不匹配而忽略，unregisterClient 的收尾不会跑。
// 少这一步，好友端就收不到 offline 事件，列表里一直显示「在线」，直到客户端下一次快照对齐才纠正。
func TestCleanupStaleConnectionsNotifiesOffline(t *testing.T) {
	h := NewHub(DefaultConfig(), nil, nil)

	stale := newTestClient(t, h, 1, "dev-A")
	h.addClient(stale)

	// 将心跳时间拨到超时阈值之前
	stale.mu.Lock()
	stale.lastPing = time.Now().Add(-3 * h.config.PongWait)
	stale.mu.Unlock()

	h.cleanupStaleConnections()

	// notifyOnlineStatus 同步取事件时间戳（只有扇出是异步的），取过即说明 offline 事件已发出
	h.presenceTsMu.Lock()
	ts := h.lastPresenceTs
	h.presenceTsMu.Unlock()

	if ts == 0 {
		t.Fatalf("清理掉最后一个设备后应通知好友离线，但没有取过事件时间戳")
	}
	if h.IsUserOnline(1) {
		t.Fatalf("超时连接被清理后用户应离线")
	}
}

// TestCleanupStaleConnectionsKeepsUserOnlineWithOtherDevice 用户还有别的设备在线时，
// 清理掉其中一个超时设备不能通知好友离线（口径与 unregisterClient 的 lastDevice 一致）。
func TestCleanupStaleConnectionsKeepsUserOnlineWithOtherDevice(t *testing.T) {
	h := NewHub(DefaultConfig(), nil, nil)

	stale := newTestClient(t, h, 1, "dev-A")
	fresh := newTestClient(t, h, 1, "dev-B")
	h.addClient(stale)
	h.addClient(fresh)

	stale.mu.Lock()
	stale.lastPing = time.Now().Add(-3 * h.config.PongWait)
	stale.mu.Unlock()

	h.cleanupStaleConnections()

	h.presenceTsMu.Lock()
	ts := h.lastPresenceTs
	h.presenceTsMu.Unlock()

	if ts != 0 {
		t.Fatalf("dev-B 仍在线，不应通知好友离线")
	}
	if !h.IsUserOnline(1) {
		t.Fatalf("dev-B 仍在线，用户应在线")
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
