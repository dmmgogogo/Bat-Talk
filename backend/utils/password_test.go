package utils

import (
	"strings"
	"testing"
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
		{"中文密码 8 字 24 字节", "密码测试一二三四", "", false},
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
