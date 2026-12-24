// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package utils

import (
	"runtime/debug"

	"github.com/beego/beego/v2/core/logs"
)

// SafeGo 启动一个带 panic 恢复的 goroutine，用于一次性后台任务，
// 如消息 fanout、离线推送、通知持久化、设备活跃时间更新等。
// goroutine 内的 panic 会被捕获并记录日志（含堆栈），不再向上传播拖垮整个进程。
// name 用于日志定位，应传入有意义的标识（如 "SendMessage.wsPush"）。
func SafeGo(name string, fn func()) {
	go func() {
		defer recoverGoroutine(name, false)
		fn()
	}()
}

// SafeGoResident 启动一个带 panic 恢复的常驻 worker goroutine，
// 如 WebSocket Hub 事件循环、统计/清理协程、限流器清理循环等。
// 与 SafeGo 的区别仅在于：panic 日志会醒目标注"常驻 worker 异常退出"，
// 因为这类协程一旦 panic 退出即意味着对应后台能力永久降级，需运维重点关注。
func SafeGoResident(name string, fn func()) {
	go func() {
		defer recoverGoroutine(name, true)
		fn()
	}()
}

// recoverGoroutine 捕获并记录 goroutine panic，供 SafeGo / SafeGoResident 复用。
func recoverGoroutine(name string, resident bool) {
	if r := recover(); r != nil {
		if resident {
			logs.Error("[SafeGo] 常驻 worker %q 异常退出（后台能力降级，请排查）: %v\n%s", name, r, debug.Stack())
		} else {
			logs.Error("[SafeGo] goroutine %q panic: %v\n%s", name, r, debug.Stack())
		}
	}
}
