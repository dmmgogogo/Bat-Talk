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
	// 登录 / 验证：按 IP 的宽松兜底，两处使用：
	//   1. 手机号取不到时的降级限流（allowAuthByPhone）
	//   2. 登录端在"按手机号限流"之外再叠一层（allowAuthByIP）——手机号分桶换个号就是新桶，
	//      拦不住"轮换伪造手机号"的请求，而登录路径里有 bcrypt（约 50ms CPU），
	//      没有 IP 维度兜底就是个未鉴权的 CPU 放大器。
	// 阈值取 60（每秒 1 次）：远低于打满 CPU 所需的量，又高于 NAT 出口下正常用户的登录频次。
	authIPMaxPerMin = 60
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
	return allowAuthByIP(ip)
}

// allowAuthByIP 按来源 IP 限流，与 allowAuthByPhone 共用同一个桶（同一 key 前缀）。
// 用于给"按手机号分桶"补一层兜底：攻击者轮换伪造手机号即可绕开手机号桶。
func allowAuthByIP(ip string) bool {
	return authIPLimiter.Allow("auth:ip:" + ip)
}
