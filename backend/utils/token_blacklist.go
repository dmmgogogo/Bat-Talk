// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package utils

import (
	"crypto/sha256"
	"encoding/hex"
	"strings"
	"time"

	"secure-chat/pkg/redis"

	"github.com/beego/beego/v2/core/logs"
)

const tokenBlacklistPrefix = "jwt:blacklist:"

// tokenBlacklistKey 用 token 的 sha256 哈希作黑名单 key（不存原始 token 明文）。
func tokenBlacklistKey(token string) string {
	sum := sha256.Sum256([]byte(token))
	return tokenBlacklistPrefix + hex.EncodeToString(sum[:])
}

// BlacklistToken 将 token 加入黑名单（登出用）。ttl 为该 token 的剩余有效期，
// 到期后 Redis 自动清理；ttl<=0（token 已过期）则无需拉黑，直接返回。
// 只有主动登出的 token 才会进入黑名单，未登出的老 token 不受影响。
func BlacklistToken(token string, ttl time.Duration) error {
	if ttl <= 0 {
		return nil
	}
	return redis.RDB().Set(tokenBlacklistKey(token), "1", ttl)
}

// RevokeToken 作废一个 token（登出用）：解析出剩余有效期后把它加入黑名单。
//
// best-effort——下面几种情况都只是"无需作废"，不是错误：
//   - token 为空：老客户端登出时不带 refresh_token，是正常路径；
//   - 解析失败：token 已过期或签名不对，本身就过不了鉴权，拉黑没有意义；
//   - 剩余有效期 <= 0：同上（BlacklistToken 内部还会再挡一次）。
//
// 不校验"两个 token 是不是同一个账号的"：登出端点不鉴权，省掉 Authorization 头就能绕过
// 这种校验，它挡不住任何人；反过来，客户端送上来一个别的账号的 token 时（换账号后本地残留），
// 校验会拒绝作废一个仍然有效的凭据，而那恰恰是最该作废的东西。
// 作废请求方自己已经拿在手上的 token 只会收紧权限，不需要防。
//
// Redis 写入失败只打 Error 日志、不返回错误：登出不能因为缓存故障卡在半路，
// 客户端那边本地凭据已经清掉了，让接口失败也换不回来。代价是这种情况下旧 token
// 会一直有效到自然过期——这是真实的安全降级，所以日志给 Error 级别便于告警发现。
func RevokeToken(kind, token string) {
	token = strings.TrimSpace(token)
	if token == "" {
		return
	}

	claims, err := ParseToken(token)
	if err != nil {
		logs.Info("[TokenBlacklist] %s token 无需作废（已过期或非法）: error=%v", kind, err)
		return
	}

	var ttl time.Duration
	if claims.ExpiresAt != nil {
		ttl = time.Until(claims.ExpiresAt.Time)
	}
	if err := BlacklistToken(token, ttl); err != nil {
		logs.Error("[TokenBlacklist] %s token 加入黑名单失败，它将继续有效到自然过期: userID=%d error=%v",
			kind, claims.UserID, err)
		return
	}

	logs.Info("[TokenBlacklist] %s token 已作废: userID=%d 剩余有效期=%s", kind, claims.UserID, ttl.Round(time.Second))
}

// RevokeSessionTokens 作废一次登录持有的两个 token：Authorization 头里的 access token，
// 和客户端在登出请求体里送上来的 refresh token。authHeader 原样传入（带不带 "Bearer " 前缀都行）。
//
// 两个都要作废，缺一个登出就等于没做：二者签名方式和 Claims 结构完全一致，
// refresh token 本身就能当 Bearer token 直接鉴权，还能走 /auth/refresh-token
// 换出全新的 access token，而它有 180 天有效期（access 只有 30 天）。
//
// 没有返回值：登出是 best-effort，任何一个作废不掉都不该让登出失败，
// 调用方不需要、也不应该根据结果改变响应。失败情况由 RevokeToken 打日志。
func RevokeSessionTokens(authHeader, refreshToken string) {
	// 两个各自独立作废：access token 解析不出来（已过期 / 根本没带）时仍要作废 refresh token，
	// 那正是"只剩 refresh token 还活着"的场景，也是最该堵的那个。
	RevokeToken("access", strings.TrimPrefix(strings.TrimSpace(authHeader), "Bearer "))
	RevokeToken("refresh", refreshToken)
}

// IsTokenBlacklisted 查 token 是否已被登出拉黑。
// Redis 异常时保守返回 false（放行），避免因缓存故障误杀正常已登录用户。
func IsTokenBlacklisted(token string) bool {
	ok, err := redis.RDB().Exists(tokenBlacklistKey(token))
	if err != nil {
		logs.Warn("[TokenBlacklist] 查询黑名单失败，保守放行: error=%v", err)
		return false
	}
	return ok
}
