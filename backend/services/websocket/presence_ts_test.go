// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package websocket

import "testing"

// TestNextPresenceTsStrictlyIncreasing 上下线事件时间戳必须严格递增：
// 同一毫秒内先注销再注册时，两条事件若时间戳相同，客户端分不出先后，
// 扇出协程乱序完成时就会把在线的人显示成离线。紧密循环里大量调用会落在同一毫秒。
func TestNextPresenceTsStrictlyIncreasing(t *testing.T) {
	h := &Hub{}
	prev := h.nextPresenceTs()
	for i := 0; i < 10000; i++ {
		ts := h.nextPresenceTs()
		if ts <= prev {
			t.Fatalf("第 %d 次时间戳没有严格递增: prev=%d ts=%d", i, prev, ts)
		}
		prev = ts
	}
}
