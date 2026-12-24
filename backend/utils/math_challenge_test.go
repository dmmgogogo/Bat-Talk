// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package utils

import (
	"encoding/base64"
	"errors"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v4"
)

// TestMathToken_DoesNotLeakAnswer token 载荷（base64 可直接解码）里不能出现答案字段。
func TestMathToken_DoesNotLeakAnswer(t *testing.T) {
	jwtSecret = []byte("test-secret-value-at-least-32-bytes-long!!")
	tok, err := SignMathToken(57, "+12025550100")
	if err != nil {
		t.Fatalf("SignMathToken 失败: %v", err)
	}
	payload, err := base64.RawURLEncoding.DecodeString(strings.Split(tok, ".")[1])
	if err != nil {
		t.Fatalf("解码载荷失败: %v", err)
	}
	if strings.Contains(string(payload), "answer") || strings.Contains(string(payload), ":"+strconv.Itoa(57)) {
		t.Fatalf("token 载荷泄露了答案: %s", payload)
	}
}

// TestVerifyMathAnswer 正确答案通过；答案错、换手机号、篡改 token 都拒绝。
func TestVerifyMathAnswer(t *testing.T) {
	jwtSecret = []byte("test-secret-value-at-least-32-bytes-long!!")
	const phone = "+12025550100"
	tok, err := SignMathToken(12, phone)
	if err != nil {
		t.Fatalf("SignMathToken 失败: %v", err)
	}
	if err := VerifyMathAnswer(tok, phone, 12); err != nil {
		t.Fatalf("正确答案应通过，得到: %v", err)
	}
	if err := VerifyMathAnswer(tok, phone, 13); !errors.Is(err, ErrMathAnswerWrong) {
		t.Fatalf("错误答案应返回 ErrMathAnswerWrong，得到: %v", err)
	}
	if err := VerifyMathAnswer(tok, "+12025550199", 12); !errors.Is(err, ErrMathAnswerWrong) {
		t.Fatalf("换手机号使用 token 应被拒绝，得到: %v", err)
	}
	if err := VerifyMathAnswer(tok+"x", phone, 12); err == nil || errors.Is(err, ErrMathAnswerWrong) {
		t.Fatalf("篡改过的 token 应判为无效，得到: %v", err)
	}
}

// TestMathToken_NotAcceptedAsLoginToken 口算题接口免登录，签出的 token 不能通过登录 token 的解析。
func TestMathToken_NotAcceptedAsLoginToken(t *testing.T) {
	jwtSecret = []byte("test-secret-value-at-least-32-bytes-long!!")
	tok, err := SignMathToken(7, "+12025550100")
	if err != nil {
		t.Fatalf("SignMathToken 失败: %v", err)
	}
	if claims, err := ParseToken(tok); err == nil {
		t.Fatalf("口算 token 不应被 ParseToken 接受，实际解析出 claims=%+v", claims)
	}
}

// TestVerifyMathAnswer_RejectsTokenSignedWithLoginKey 口算 token 用专用的派生密钥：
// 用登录 token 那把密钥签出来的、形状和答案都对的 token 也必须判为无效（而不是「答案正确」）。
func TestVerifyMathAnswer_RejectsTokenSignedWithLoginKey(t *testing.T) {
	jwtSecret = []byte("test-secret-value-at-least-32-bytes-long!!")
	const phone = "+12025550100"
	const answer = 12
	const id = "0123456789abcdef0123456789abcdef"
	claims := &MathClaims{
		AnswerMAC: mathAnswerMAC(id, phone, answer),
		RegisteredClaims: jwt.RegisteredClaims{
			ID:        id,
			ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Minute)),
			IssuedAt:  jwt.NewNumericDate(time.Now()),
		},
	}
	forged, err := jwt.NewWithClaims(jwt.SigningMethodHS256, claims).SignedString(jwtSecret)
	if err != nil {
		t.Fatalf("构造 token 失败: %v", err)
	}
	if err := VerifyMathAnswer(forged, phone, answer); err == nil || errors.Is(err, ErrMathAnswerWrong) {
		t.Fatalf("用登录密钥签的口算 token 应判为无效，得到: %v", err)
	}
}

// TestSignMathToken_RequiresSecret 密钥未初始化时拒绝签发，不能用空密钥签出 token。
func TestSignMathToken_RequiresSecret(t *testing.T) {
	saved := jwtSecret
	t.Cleanup(func() { jwtSecret = saved })
	jwtSecret = nil

	if tok, err := SignMathToken(1, "+12025550100"); err == nil {
		t.Fatalf("密钥未初始化时不应签发成功，实际得到 token 长度 %d", len(tok))
	}
}
