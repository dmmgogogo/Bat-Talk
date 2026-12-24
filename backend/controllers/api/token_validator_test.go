// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"context"
	"errors"
	"net"
	"os"
	"sync"
	"testing"

	"secure-chat/utils"

	"secure-chat/pkg/redis"
)

// errNoRedisInTest 单测不连真实 Redis：拨号直接失败，
// IsTokenBlacklisted 走"查询失败保守放行"分支，从而只考察 token_version 逻辑。
var errNoRedisInTest = errors.New("test: redis 不可用")

var initTokenValidatorDepsOnce sync.Once

// initTokenValidatorDeps 初始化单测依赖：JWT 签名密钥 + 一个永远拨号失败的 Redis 客户端。
// 全程不连任何真实服务（DB 由 getUserTokenVersion 测试缝打桩绕开）。
func initTokenValidatorDeps(t *testing.T) {
	t.Helper()
	initTokenValidatorDepsOnce.Do(func() {
		os.Setenv("JWT_SECRET", "test-secret-value-at-least-32-bytes-long!!")
		utils.InitJWTSecret()

		redis.Init(&redis.Opt{
			AliasName: "default",
			Addrs:     []string{"127.0.0.1:6379"},
			PoolSize:  1,
			Dialer: func(ctx context.Context, network, addr string) (net.Conn, error) {
				return nil, errNoRedisInTest
			},
		})
	})
}

// stubTokenVersion 替换 getUserTokenVersion 测试缝，测试结束自动还原
func stubTokenVersion(t *testing.T, fn func(int64) (int, error)) {
	t.Helper()
	original := getUserTokenVersion
	getUserTokenVersion = fn
	t.Cleanup(func() { getUserTokenVersion = original })
}

// newTestToken 签发一个携带指定 token_version 的合法 token
func newTestToken(t *testing.T, userID int64, tokenVersion int) string {
	t.Helper()
	token, err := utils.GenerateToken(utils.TokenParams{UserID: userID, DeviceID: utils.DefaultDeviceID, TokenVersion: tokenVersion})
	if err != nil {
		t.Fatalf("GenerateToken 失败: %v", err)
	}
	return token
}

// TestValidateTokenFully_TokenVersionMatch tv 相等 → 放行并返回 claims
func TestValidateTokenFully_TokenVersionMatch(t *testing.T) {
	initTokenValidatorDeps(t)
	stubTokenVersion(t, func(userID int64) (int, error) { return 3, nil })

	claims, err := ValidateTokenFully(newTestToken(t, 1001, 3))
	if err != nil {
		t.Fatalf("tv 相等时应放行，实际返回错误: %v", err)
	}
	if claims == nil {
		t.Fatal("tv 相等时应返回 claims，实际为 nil")
	}
	if claims.UserID != 1001 || claims.TokenVersion != 3 {
		t.Errorf("claims 不匹配: userID=%d tv=%d", claims.UserID, claims.TokenVersion)
	}
}

// TestValidateTokenFully_TokenVersionMismatch tv 不等（改过密码）→ 拒绝
func TestValidateTokenFully_TokenVersionMismatch(t *testing.T) {
	initTokenValidatorDeps(t)
	// 用户当前 tv=5，token 里还是旧的 4
	stubTokenVersion(t, func(userID int64) (int, error) { return 5, nil })

	claims, err := ValidateTokenFully(newTestToken(t, 1002, 4))
	if err == nil {
		t.Fatal("tv 不等时必须拒绝，实际放行了")
	}
	if !errors.Is(err, ErrTokenVersionMismatch) {
		t.Fatalf("错误应可被 errors.Is(ErrTokenVersionMismatch) 识别，实际: %v", err)
	}
	if claims != nil {
		t.Error("拒绝时不应返回 claims")
	}
}

// TestValidateTokenFully_QueryErrorFailsOpen 查询 token_version 出错 → 必须保守放行。
// 这条锁死策略：Redis/DB 抖动时不能把全部正常用户挡在门外。
// 桩返回的 tv(0) 与 token 里的 tv(7) 故意不同，确保放行来自"出错分支"而非"恰好相等"。
func TestValidateTokenFully_QueryErrorFailsOpen(t *testing.T) {
	initTokenValidatorDeps(t)
	stubTokenVersion(t, func(userID int64) (int, error) {
		return 0, errors.New("模拟 DB 抖动")
	})

	claims, err := ValidateTokenFully(newTestToken(t, 1003, 7))
	if err != nil {
		t.Fatalf("查询 token_version 失败时必须保守放行，实际返回错误: %v", err)
	}
	if claims == nil {
		t.Fatal("保守放行时必须返回 claims，实际为 nil")
	}
	if claims.UserID != 1003 {
		t.Errorf("claims.UserID 应为 1003，实际 %d", claims.UserID)
	}
}

// TestValidateTokenFully_LegacyTokenZeroVersion 老 token 零影响：
// 改动前签发的 token 没有 tv 字段（解析为 0），与 users.token_version 默认值 0 相等 → 放行。
func TestValidateTokenFully_LegacyTokenZeroVersion(t *testing.T) {
	initTokenValidatorDeps(t)
	stubTokenVersion(t, func(userID int64) (int, error) { return 0, nil })

	claims, err := ValidateTokenFully(newTestToken(t, 1004, 0))
	if err != nil {
		t.Fatalf("老 token（tv=0）必须放行，实际返回错误: %v", err)
	}
	if claims == nil || claims.TokenVersion != 0 {
		t.Fatal("老 token 应返回 tv=0 的 claims")
	}
}

// TestValidateTokenFully_RejectsMathToken 口算题接口免登录，它签出的 token 不能通过登录鉴权。
// 桩故意返回错误：用户 0 在库里查不到行，走的正是"查询失败保守放行"分支，
// 所以必须在解析阶段就拒绝，不能指望 token_version 比对来挡。
func TestValidateTokenFully_RejectsMathToken(t *testing.T) {
	initTokenValidatorDeps(t)
	queried := false
	stubTokenVersion(t, func(userID int64) (int, error) {
		queried = true
		return 0, errors.New("模拟查不到用户行")
	})

	mathToken, err := utils.SignMathToken(7, "+12025550100")
	if err != nil {
		t.Fatalf("SignMathToken 失败: %v", err)
	}

	claims, err := ValidateTokenFully(mathToken)
	if err == nil {
		t.Fatalf("口算 token 不应通过登录鉴权，实际返回 claims=%+v", claims)
	}
	if queried {
		t.Error("口算 token 应在解析阶段被拒绝，不应走到 token_version 查询")
	}
}

// TestValidateTokenFully_RejectsZeroUserToken user_id 为 0 的 token 即使签名有效也不能放行，
// 同样不能依赖 token_version 查询（查不到行时是保守放行）。
func TestValidateTokenFully_RejectsZeroUserToken(t *testing.T) {
	initTokenValidatorDeps(t)
	stubTokenVersion(t, func(userID int64) (int, error) {
		return 0, errors.New("模拟查不到用户行")
	})

	claims, err := ValidateTokenFully(newTestToken(t, 0, 0))
	if err == nil {
		t.Fatalf("user_id=0 的 token 不应通过鉴权，实际返回 claims=%+v", claims)
	}
}
