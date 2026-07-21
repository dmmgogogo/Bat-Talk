package api

import "testing"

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
