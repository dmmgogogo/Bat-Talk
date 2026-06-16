package utils

import (
	"os"
	"testing"
)

// TestInitJWTSecret_FromEnv 验证从环境变量加载密钥后 token 可正常签发/解析
func TestInitJWTSecret_FromEnv(t *testing.T) {
	os.Setenv("JWT_SECRET", "test-secret-value-at-least-32-bytes-long!!")
	defer os.Unsetenv("JWT_SECRET")

	InitJWTSecret()

	token, err := GenerateToken(123, "device-abc")
	if err != nil {
		t.Fatalf("GenerateToken 失败: %v", err)
	}

	claims, err := ParseToken(token)
	if err != nil {
		t.Fatalf("ParseToken 失败: %v", err)
	}
	if claims.UserID != 123 || claims.DeviceID != "device-abc" {
		t.Fatalf("claims 不匹配: got userID=%d deviceID=%s", claims.UserID, claims.DeviceID)
	}
}

// TestInitJWTSecret_FailClosed 验证未配置密钥时拒绝启动（panic）
func TestInitJWTSecret_FailClosed(t *testing.T) {
	os.Unsetenv("JWT_SECRET") // 无环境变量；测试环境下也无 app.conf 的 jwt_secret

	defer func() {
		if r := recover(); r == nil {
			t.Fatal("未配置 JWT 密钥时应 panic，但没有")
		}
	}()

	InitJWTSecret() // 应 panic
}

// TestInitJWTSecret_RejectPlaceholder 验证仍为占位密钥时拒绝启动
func TestInitJWTSecret_RejectPlaceholder(t *testing.T) {
	os.Setenv("JWT_SECRET", placeholderSecret)
	defer os.Unsetenv("JWT_SECRET")

	defer func() {
		if r := recover(); r == nil {
			t.Fatal("占位密钥时应 panic，但没有")
		}
	}()

	InitJWTSecret() // 应 panic
}
