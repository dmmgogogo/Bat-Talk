package api

import (
	"net"
	"net/http"
	"net/netip"
	"strings"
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
	// 注册：按 IP 限流，与登录分开计数，批量注册不会占掉同一出口的登录次数。
	// 登录和注册不再要求口算题，防批量注册只靠这里：换个手机号就是新的手机号桶，拦不住。
	// 多人共用一个出口（公司、学校、蜂窝网络）时一分钟 30 次、一小时 200 次够用；
	// 每次提交都计数，包括用户名重复这类失败的。
	registerIPMaxPerMin  = 30
	registerIPMaxPerHour = 200
	// 口算题：按手机号限流（NAT-safe，避免蜂窝网络同出口 IP 误伤，与 login/verify 一致）
	mathChallengePhoneMaxPerMin = 30
	// prekey-bundle：按调用者 userID 限流。群聊初始化会对每个"缺密钥成员"连续取 bundle，
	// 群上限 500 人，阈值必须高于单次批量补发量，否则大群密钥分发被截断（成员收不到密钥）
	prekeyBundleUserMaxPerMin = 300

	rateLimitWindow = time.Minute
)

var (
	authPhoneLimiter      = ratelimit.New(authPhoneMaxPerMin, rateLimitWindow)
	authIPLimiter         = ratelimit.New(authIPMaxPerMin, rateLimitWindow)
	registerIPLimiter     = ratelimit.New(registerIPMaxPerMin, rateLimitWindow)
	registerIPHourLimiter = ratelimit.New(registerIPMaxPerHour, time.Hour)
	mathChallengeLimiter  = ratelimit.New(mathChallengePhoneMaxPerMin, rateLimitWindow)
	prekeyBundleLimiter   = ratelimit.New(prekeyBundleUserMaxPerMin, rateLimitWindow)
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

// allowRegisterByIP 注册按来源 IP 限流，分钟和小时两个窗口都不能超。
func allowRegisterByIP(ip string) bool {
	return registerIPLimiter.Allow("register:ip:"+ip) && registerIPHourLimiter.Allow("register:ip:"+ip)
}

// rateLimitIP 限流用的来源 IP。
//
// 不能用 Ctx.Input.IP()：它取 X-Forwarded-For 的第一段，而 nginx 的 $proxy_add_x_forwarded_for
// 是把真实地址追加在客户端自带的值后面，第一段由客户端随便填，每次换一个就绕过限流。
//
// 只有同机的 nginx（回环地址）转来的请求才看请求头，取 X-Forwarded-For 的最后一段，也就是 nginx 自己
// 追加的那段；直接连到后端端口的一律用连接地址。X-Real-IP 与它不一致，说明 nginx 只设了其中一个、
// 另一个是客户端伪造的，此时也用连接地址。
func rateLimitIP(r *http.Request) string {
	peer := r.RemoteAddr
	if host, _, err := net.SplitHostPort(peer); err == nil {
		peer = host
	}
	peerIP, err := netip.ParseAddr(peer)
	if err != nil {
		return peer
	}
	if !peerIP.Unmap().IsLoopback() {
		return ipBucket(peerIP)
	}

	forwarded := strings.Join(r.Header.Values("X-Forwarded-For"), ",")
	last := strings.TrimSpace(forwarded[strings.LastIndex(forwarded, ",")+1:])
	real := strings.TrimSpace(r.Header.Get("X-Real-IP"))
	if last == "" {
		last = real
	}
	client, err := netip.ParseAddr(last)
	if err != nil || (real != "" && real != last) {
		return ipBucket(peerIP)
	}
	return ipBucket(client)
}

// ipBucket IPv6 按 /64 归并：一个用户通常分到整段 /64，按单个地址限流换地址就能绕过。
func ipBucket(ip netip.Addr) string {
	ip = ip.Unmap().WithZone("")
	if ip.Is6() {
		if p, err := ip.Prefix(64); err == nil {
			return p.String()
		}
	}
	return ip.String()
}
