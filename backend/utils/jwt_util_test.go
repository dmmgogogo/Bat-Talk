// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package utils

import (
	"os"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v4"
)

// TestInitJWTSecret_FromEnv 验证从环境变量加载密钥后 token 可正常签发/解析
func TestInitJWTSecret_FromEnv(t *testing.T) {
	os.Setenv("JWT_SECRET", "test-secret-value-at-least-32-bytes-long!!")
	defer os.Unsetenv("JWT_SECRET")

	InitJWTSecret()

	token, err := GenerateToken(TokenParams{UserID: 123, DeviceID: "device-abc", TokenVersion: 0})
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

// TestParseToken_RejectsNonHS256 验证固定签名算法：
// 用相同密钥但非约定算法（HS384）签发的 token 必须被拒绝，防止算法混淆攻击；
// 正常的 HS256 token 仍可解析。
func TestParseToken_RejectsNonHS256(t *testing.T) {
	os.Setenv("JWT_SECRET", "test-secret-value-at-least-32-bytes-long!!")
	defer os.Unsetenv("JWT_SECRET")
	InitJWTSecret()

	// 以相同密钥用 HS384 签发（非约定的 HS256）——算法混淆场景
	forgedClaims := &Claims{
		UserID: 1,
		RegisteredClaims: jwt.RegisteredClaims{
			ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Hour)),
		},
	}
	forged := jwt.NewWithClaims(jwt.SigningMethodHS384, forgedClaims)
	forgedStr, err := forged.SignedString(jwtSecret)
	if err != nil {
		t.Fatalf("构造 HS384 token 失败: %v", err)
	}
	if _, err := ParseToken(forgedStr); err == nil {
		t.Fatal("非 HS256 算法（HS384）的 token 必须被拒绝，但被接受了")
	}

	// alg=none 的伪造 token 也必须被拒绝
	noneToken := jwt.NewWithClaims(jwt.SigningMethodNone, forgedClaims)
	noneStr, err := noneToken.SignedString(jwt.UnsafeAllowNoneSignatureType)
	if err != nil {
		t.Fatalf("构造 alg=none token 失败: %v", err)
	}
	if _, err := ParseToken(noneStr); err == nil {
		t.Fatal("alg=none 的 token 必须被拒绝，但被接受了")
	}

	// 正常 HS256 token 仍可解析
	good, err := GenerateToken(TokenParams{UserID: 42, DeviceID: "dev-1", TokenVersion: 0})
	if err != nil {
		t.Fatalf("GenerateToken 失败: %v", err)
	}
	claims, err := ParseToken(good)
	if err != nil {
		t.Fatalf("正常 HS256 token 解析失败: %v", err)
	}
	if claims.UserID != 42 {
		t.Fatalf("claims 不匹配: got userID=%d", claims.UserID)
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

// InitJWTSecretForTest 直接注入测试用签名密钥，避免依赖环境变量/配置文件。
func InitJWTSecretForTest(t *testing.T) {
	t.Helper()
	jwtSecret = []byte("test-secret-key-at-least-32-bytes-long!!")
}

// 老 token 没有 tv 字段，解析后必须是 0（与 users.token_version 默认值一致），
// 这是老用户零影响的关键保证。
func TestParseTokenWithoutTVDefaultsToZero(t *testing.T) {
	InitJWTSecretForTest(t)

	// 手工构造一个不含 tv 字段的 token，模拟改动前签发的老 token
	claims := jwt.MapClaims{
		"user_id":   float64(42),
		"device_id": "default-device",
		"exp":       time.Now().Add(time.Hour).Unix(),
		"iat":       time.Now().Unix(),
	}
	oldToken, err := jwt.NewWithClaims(jwt.SigningMethodHS256, claims).SignedString(jwtSecret)
	if err != nil {
		t.Fatalf("构造老 token 失败: %v", err)
	}

	parsed, err := ParseToken(oldToken)
	if err != nil {
		t.Fatalf("老 token 必须能正常解析: %v", err)
	}
	if parsed.TokenVersion != 0 {
		t.Errorf("老 token 的 TokenVersion 应为 0，实际 %d", parsed.TokenVersion)
	}
	if parsed.UserID != 42 {
		t.Errorf("UserID 应为 42，实际 %d", parsed.UserID)
	}
}

// TestGenerateTokenCarriesTokenVersion 验证签发的 token 会携带 token_version
func TestGenerateTokenCarriesTokenVersion(t *testing.T) {
	InitJWTSecretForTest(t)

	token, err := GenerateToken(TokenParams{UserID: 7, DeviceID: "default-device", TokenVersion: 3})
	if err != nil {
		t.Fatalf("GenerateToken 失败: %v", err)
	}

	parsed, err := ParseToken(token)
	if err != nil {
		t.Fatalf("ParseToken 失败: %v", err)
	}
	if parsed.TokenVersion != 3 {
		t.Errorf("TokenVersion 应为 3，实际 %d", parsed.TokenVersion)
	}
}

// TestParseToken_RejectsNonPositiveUserID 登录 token 必须指向真实用户：
// 即使用同一把密钥签出、未过期，user_id 为 0 或负数的 token 也必须拒绝，
// 否则声明里没有 user_id 的其它 JWT 会被当成「用户 0」通过鉴权。
func TestParseToken_RejectsNonPositiveUserID(t *testing.T) {
	InitJWTSecretForTest(t)

	for _, userID := range []int64{0, -1} {
		token, err := GenerateToken(TokenParams{UserID: userID, DeviceID: "default-device", TokenVersion: 0})
		if err != nil {
			t.Fatalf("GenerateToken(%d) 失败: %v", userID, err)
		}
		if claims, err := ParseToken(token); err == nil {
			t.Fatalf("user_id=%d 的 token 必须被拒绝，实际解析出 claims=%+v", userID, claims)
		}
	}

	// 对照：正数 user_id 照常通过
	token, err := GenerateToken(TokenParams{UserID: 1, DeviceID: "default-device", TokenVersion: 0})
	if err != nil {
		t.Fatalf("GenerateToken(1) 失败: %v", err)
	}
	if _, err := ParseToken(token); err != nil {
		t.Fatalf("user_id=1 的 token 应正常解析，实际: %v", err)
	}
}
