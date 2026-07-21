package api

import (
	"time"

	"secure-chat/services/ratelimit"
)

// 敏感接口限流阈值（集中定义，便于调整）。
// 阈值刻意宽松，避免蜂窝网络 NAT 下大量用户共用同一出口 IP、
// 或群聊初始化连续拉取多人 prekey-bundle 时误伤正常用户。
const (
	// 登录 / 验证：优先按手机号限流
	authPhoneMaxPerMin = 10
	// 登录 / 验证：手机号取不到时，按 IP 宽松兜底
	authIPMaxPerMin = 30
	// 口算题：按手机号限流（NAT-safe，避免蜂窝网络同出口 IP 误伤，与 login/verify 一致）
	mathChallengePhoneMaxPerMin = 30
	// prekey-bundle：按调用者 userID 限流。群聊初始化会对每个"缺密钥成员"连续取 bundle，
	// 群上限 500 人，阈值必须高于单次批量补发量，否则大群密钥分发被截断（成员收不到密钥）
	prekeyBundleUserMaxPerMin = 300

	rateLimitWindow = time.Minute
)

var (
	authPhoneLimiter     = ratelimit.New(authPhoneMaxPerMin, rateLimitWindow)
	authIPLimiter        = ratelimit.New(authIPMaxPerMin, rateLimitWindow)
	mathChallengeLimiter = ratelimit.New(mathChallengePhoneMaxPerMin, rateLimitWindow)
	prekeyBundleLimiter  = ratelimit.New(prekeyBundleUserMaxPerMin, rateLimitWindow)
)

// allowAuthByPhone 按手机号限流；手机号为空时退回按 IP 兜底。
func allowAuthByPhone(phone, ip string) bool {
	if phone != "" {
		return authPhoneLimiter.Allow("auth:phone:" + phone)
	}
	return authIPLimiter.Allow("auth:ip:" + ip)
}
