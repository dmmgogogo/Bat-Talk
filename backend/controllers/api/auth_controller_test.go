// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"testing"

	"golang.org/x/crypto/bcrypt"
)

// TestDummyPasswordHash 守住登录接口抹平时序侧信道的前提：
// dummyPasswordHash 必须是 cost 与 utils.HashPassword 一致（DefaultCost=10）的合法 bcrypt hash，
// 否则 Login() 里"用户不存在"分支的耗时补齐会失效（cost 不同 → 耗时不同 → 手机号可被枚举）。
func TestDummyPasswordHash(t *testing.T) {
	cost, err := bcrypt.Cost([]byte(dummyPasswordHash))
	if err != nil {
		t.Fatalf("dummyPasswordHash 不是合法 bcrypt hash: %v", err)
	}
	if cost != bcrypt.DefaultCost {
		t.Fatalf("dummyPasswordHash cost = %d, want %d（须与 utils.HashPassword 一致）", cost, bcrypt.DefaultCost)
	}
	// 不得匹配任何可被用户提交的输入（空串是登录端未带 password 时的实际入参）
	for _, pwd := range []string{"", "password"} {
		if bcrypt.CompareHashAndPassword([]byte(dummyPasswordHash), []byte(pwd)) == nil {
			t.Fatalf("dummyPasswordHash 匹配上了 %q，必须由随机串生成且不对应任何真实密码", pwd)
		}
	}
}

// TestMaskPhone 验证手机号脱敏：正常11位保留前3后4、短串/空串安全处理。
func TestMaskPhone(t *testing.T) {
	cases := []struct {
		in   string
		want string
	}{
		{"", ""},
		{"1", "*"},
		{"1234", "****"},
		{"12345", "1***5"},
		{"1234567", "1*****7"},
		{"13812345678", "138****5678"},
		{"8613812345678", "861******5678"},
	}
	for _, c := range cases {
		if got := maskPhone(c.in); got != c.want {
			t.Errorf("maskPhone(%q) = %q, want %q", c.in, got, c.want)
		}
	}

	// 脱敏后不得包含完整原号码（长号码场景）
	full := "13800001234"
	if masked := maskPhone(full); masked == full {
		t.Errorf("maskPhone 未脱敏: %q", masked)
	}
}
