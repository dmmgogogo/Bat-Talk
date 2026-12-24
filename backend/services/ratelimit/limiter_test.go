// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package ratelimit

import (
	"testing"
	"time"
)

// TestLimiterRejectsOverThreshold 同一 key 超过阈值后被拒绝。
func TestLimiterRejectsOverThreshold(t *testing.T) {
	l := New(3, time.Minute)
	for i := 0; i < 3; i++ {
		if !l.Allow("k") {
			t.Fatalf("第 %d 次应放行", i+1)
		}
	}
	if l.Allow("k") {
		t.Fatal("超过阈值后应被拒绝")
	}
}

// TestLimiterRecoversAfterWindow 窗口过后计数重置，重新放行。
func TestLimiterRecoversAfterWindow(t *testing.T) {
	l := New(1, 80*time.Millisecond)
	if !l.Allow("k") {
		t.Fatal("首次应放行")
	}
	if l.Allow("k") {
		t.Fatal("窗口内第二次应被拒绝")
	}
	time.Sleep(120 * time.Millisecond)
	if !l.Allow("k") {
		t.Fatal("窗口过后应重新放行")
	}
}

// TestLimiterKeysIndependent 不同 key 相互独立计数。
func TestLimiterKeysIndependent(t *testing.T) {
	l := New(1, time.Minute)
	if !l.Allow("a") {
		t.Fatal("key a 首次应放行")
	}
	if !l.Allow("b") {
		t.Fatal("key b 首次应放行（与 a 独立）")
	}
	if l.Allow("a") {
		t.Fatal("key a 第二次应被拒绝")
	}
}
