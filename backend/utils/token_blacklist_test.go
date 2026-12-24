// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package utils

import (
	"strings"
	"testing"
	"time"
)

// TestTokenBlacklistKey key 由 token 的 sha256 决定：同 token 一致、不同 token 不同、带固定前缀。
func TestTokenBlacklistKey(t *testing.T) {
	k1 := tokenBlacklistKey("aaa.bbb.ccc")
	k2 := tokenBlacklistKey("aaa.bbb.ccc")
	k3 := tokenBlacklistKey("xxx.yyy.zzz")

	if k1 != k2 {
		t.Fatalf("同 token 应生成相同 key: %s vs %s", k1, k2)
	}
	if k1 == k3 {
		t.Fatalf("不同 token 应生成不同 key")
	}
	if !strings.HasPrefix(k1, "jwt:blacklist:") {
		t.Fatalf("key 应带前缀 jwt:blacklist:, got %s", k1)
	}
	// 不应包含原始 token（只存哈希）
	if strings.Contains(k1, "aaa.bbb.ccc") {
		t.Fatalf("黑名单 key 不应含原始 token 明文")
	}
}

// TestBlacklistTokenSkipsExpired ttl<=0（token 已过期）时应跳过、不触达 Redis，返回 nil。
func TestBlacklistTokenSkipsExpired(t *testing.T) {
	if err := BlacklistToken("tok", 0); err != nil {
		t.Fatalf("ttl=0 应跳过、返回 nil, got %v", err)
	}
	if err := BlacklistToken("tok", -time.Second); err != nil {
		t.Fatalf("ttl<0 应跳过、返回 nil, got %v", err)
	}
}
