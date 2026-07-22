package utils

import (
	"crypto/sha256"
	"encoding/hex"
	"time"

	"std-library-slim/redis"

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
