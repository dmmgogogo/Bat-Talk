// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package websocket

import (
	"fmt"
	"sync"
	"testing"
)

// TestSnapshotDevicesNoRace 验证 snapshotDevices 在与 register/unregister 等价的
// 并发写操作同时进行时不触发 "concurrent map iteration and map write"。
// 用 `go test -race` 运行：旧实现（解锁后遍历共享 map）会被 race detector / runtime 抓到，
// 新实现（持读锁复制为切片，锁外遍历切片）应干净通过。
func TestSnapshotDevicesNoRace(t *testing.T) {
	h := &Hub{
		clients: make(map[int64]map[string]*Client),
	}
	const uid = int64(1)
	h.clients[uid] = make(map[string]*Client)

	var wg sync.WaitGroup
	stop := make(chan struct{})

	// 写者：持写锁并发增删设备（模拟 registerClient / unregisterClient）
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 0; i < 50000; i++ {
			h.clientsMu.Lock()
			devID := fmt.Sprintf("d%d", i%8)
			if i%2 == 0 {
				h.clients[uid][devID] = &Client{deviceID: devID}
			} else {
				delete(h.clients[uid], devID)
			}
			h.clientsMu.Unlock()
		}
		close(stop)
	}()

	// 读者：快照 + 锁外遍历（被测的修复路径）
	wg.Add(1)
	go func() {
		defer wg.Done()
		for {
			select {
			case <-stop:
				return
			default:
				for _, c := range h.snapshotDevices(uid) {
					_ = c.deviceID
				}
			}
		}
	}()

	wg.Wait()
}
