// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// Package ratelimit 提供一个通用的内存固定窗口限流器，
// 独立于 WebSocket 的 per-userID 限流，可用任意字符串作为 key（IP / 手机号 / userID）。
package ratelimit

import (
	"sync"
	"time"

	"secure-chat/utils"
)

// Limiter 固定窗口限流器：限制单个 key 在一个时间窗口内的请求次数。
// 并发安全；内部有后台定时清理过期 key，避免内存无限增长。
type Limiter struct {
	mu       sync.Mutex
	max      int
	window   time.Duration
	counters map[string]*counter
}

type counter struct {
	count       int
	windowStart time.Time
}

// New 创建一个限流器：每个 key 在 window 内最多 max 次。
func New(max int, window time.Duration) *Limiter {
	l := &Limiter{
		max:      max,
		window:   window,
		counters: make(map[string]*counter),
	}
	utils.SafeGoResident("ratelimit.Limiter.cleanupLoop", l.cleanupLoop)
	return l
}

// Allow 记录一次 key 的访问；未超过窗口内上限返回 true，否则 false。
func (l *Limiter) Allow(key string) bool {
	now := time.Now()

	l.mu.Lock()
	defer l.mu.Unlock()

	c, ok := l.counters[key]
	if !ok || now.Sub(c.windowStart) >= l.window {
		// 新 key 或窗口已过期：开启新窗口
		l.counters[key] = &counter{count: 1, windowStart: now}
		return true
	}
	if c.count >= l.max {
		return false
	}
	c.count++
	return true
}

// cleanupLoop 定期清理已过期窗口的 key。
func (l *Limiter) cleanupLoop() {
	ticker := time.NewTicker(l.window)
	defer ticker.Stop()
	for range ticker.C {
		now := time.Now()
		l.mu.Lock()
		for k, c := range l.counters {
			if now.Sub(c.windowStart) >= l.window {
				delete(l.counters, k)
			}
		}
		l.mu.Unlock()
	}
}
