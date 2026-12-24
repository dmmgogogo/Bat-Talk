// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package utils

import (
	"sync/atomic"
	"testing"
	"time"
)

// TestSafeGo_RecoversPanicAndContinues 验证 SafeGo 的 panic 恢复能力：
// ① 子 goroutine panic 不会拖垮整个进程（主 goroutine 与后续 goroutine 仍存活）；
// ② panic 之后启动的 goroutine 逻辑正常执行；
// ③ 传入的 fn 确实被调用过。
func TestSafeGo_RecoversPanicAndContinues(t *testing.T) {
	// 第一个 goroutine：故意 panic。
	var firstCalled int32
	firstEntered := make(chan struct{})
	SafeGo("test-panic-goroutine", func() {
		atomic.StoreInt32(&firstCalled, 1)
		close(firstEntered) // 证明 ③ fn 被调用
		panic("intentional panic in goroutine")
	})

	select {
	case <-firstEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("第一个 SafeGo 的 fn 未在预期时间内被调用")
	}

	if atomic.LoadInt32(&firstCalled) != 1 {
		t.Fatal("SafeGo 未调用传入的 fn")
	}

	// 第二个 goroutine：若上一个 panic 未被 recover 拖垮了进程，这里根本没机会跑完。
	// 它能正常完成即同时证明 ①（进程存活）与 ②（后续逻辑正常执行）。
	secondDone := make(chan struct{})
	SafeGo("test-normal-goroutine", func() {
		close(secondDone)
	})

	select {
	case <-secondDone:
	case <-time.After(2 * time.Second):
		t.Fatal("panic 之后启动的 SafeGo 未正常执行（进程可能已被 panic 拖垮）")
	}
}

// TestSafeGoResident_RecoversPanic 验证常驻 worker 变体同样能捕获 panic 而不拖垮进程。
func TestSafeGoResident_RecoversPanic(t *testing.T) {
	entered := make(chan struct{})
	SafeGoResident("test-resident-worker", func() {
		close(entered)
		panic("resident worker boom")
	})

	select {
	case <-entered:
	case <-time.After(2 * time.Second):
		t.Fatal("SafeGoResident 的 fn 未被调用")
	}

	// 主 goroutine 能走到断言即证明未被子 goroutine 的 panic 拖垮。
	survived := make(chan struct{})
	SafeGo("after-resident-panic", func() { close(survived) })
	select {
	case <-survived:
	case <-time.After(2 * time.Second):
		t.Fatal("SafeGoResident panic 后进程未存活")
	}
}
