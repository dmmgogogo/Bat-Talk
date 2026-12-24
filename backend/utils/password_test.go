// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package utils

import (
	"strings"
	"testing"

	"golang.org/x/crypto/bcrypt"
)

func TestValidatePassword(t *testing.T) {
	tests := []struct {
		name     string
		password string
		phone    string
		wantErr  bool
	}{
		{"正常密码", "abc12345", "", false},
		{"刚好 8 位", "a1234567", "", false},
		{"刚好 64 位", strings.Repeat("a", 59) + "12345", "", false},
		{"7 位太短", "a123456", "", true},
		{"65 位太长", strings.Repeat("a", 60) + "12345", "", true},
		{"纯数字", "12345678", "", true},
		{"包含手机号", "13800138000abc", "+8613800138000", true},
		{"phone 非空但密码合法", "abc12345", "+8613800138000", false},
		// 后缀下限为 9 位：6~8 位数字片段不算"包含手机号"，否则大量误报
		{"仅含 6 位手机号尾号不算包含", "MyDog138000!", "+8613800138000", false},
		{"仅含 6 位手机号尾号不算包含 2", "Hello234567", "+15551234567", false},
		// 含 9 位手机号后缀（800138000）必须拒绝
		{"含 9 位手机号片段", "abc800138000x", "+8613800138000", true},
		{"中文密码 8 字 24 字节", "密码测试一二三四", "", false},
		{"中文密码 24 字 72 字节刚好到 bcrypt 上限", "密码测试一二三四五六七八九十甲乙丙丁戊己庚辛壬癸", "", false},
		{"中文密码 25 字 75 字节超 bcrypt 上限", "密码测试一二三四五六七八九十甲乙丙丁戊己庚辛壬癸子", "", true},
		{"空密码", "", "", true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := ValidatePassword(tt.password, tt.phone)
			if (err != nil) != tt.wantErr {
				t.Errorf("ValidatePassword(%q, %q) error = %v, wantErr %v", tt.password, tt.phone, err, tt.wantErr)
			}
		})
	}
}

func TestHashAndVerifyPassword(t *testing.T) {
	const password = "abc12345"

	hash, err := HashPassword(password)
	if err != nil {
		t.Fatalf("HashPassword 失败: %v", err)
	}
	if hash == password {
		t.Fatal("hash 不能等于明文")
	}

	if !VerifyPassword(hash, password) {
		t.Error("正确密码应校验通过")
	}
	if VerifyPassword(hash, "wrongpass1") {
		t.Error("错误密码不应校验通过")
	}
	if VerifyPassword("", password) {
		t.Error("空 hash 不应校验通过")
	}
}

// hash 的 cost 必须固定为 bcrypt.DefaultCost（与管理员改库时保持一致，且不能被调低）
func TestHashPasswordCost(t *testing.T) {
	hash, err := HashPassword("abc12345")
	if err != nil {
		t.Fatalf("HashPassword 失败: %v", err)
	}

	cost, err := bcrypt.Cost([]byte(hash))
	if err != nil {
		t.Fatalf("解析 hash cost 失败: %v", err)
	}
	if cost != bcrypt.DefaultCost {
		t.Errorf("hash cost = %d, 期望 bcrypt.DefaultCost = %d", cost, bcrypt.DefaultCost)
	}
}

// 同一密码两次 hash 结果必须不同（bcrypt 自带随机 salt）
func TestHashPasswordUsesSalt(t *testing.T) {
	h1, _ := HashPassword("abc12345")
	h2, _ := HashPassword("abc12345")
	if h1 == h2 {
		t.Error("两次 hash 应因随机 salt 而不同")
	}
	if !VerifyPassword(h1, "abc12345") || !VerifyPassword(h2, "abc12345") {
		t.Error("两个 hash 都应能校验通过")
	}
}
