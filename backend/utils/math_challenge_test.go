package utils

import (
	"encoding/base64"
	"errors"
	"strconv"
	"strings"
	"testing"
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
