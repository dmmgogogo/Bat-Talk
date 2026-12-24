// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"time"

	"github.com/beego/beego/v2/server/web"

	"secure-chat/services/ratelimit"
)

// 敏感接口限流阈值（集中定义，便于调整）。
// 阈值刻意宽松，避免蜂窝网络 NAT 下大量用户共用同一出口 IP、
// 或群聊初始化连续拉取多人 prekey-bundle 时误伤正常用户。
const (
	// 校验密码的入口（登录、注册、重置身份、改密码）共用下面几组桶，判断顺序见 allowAuthAttempt。
	//
	// 同一来源对同一号码：防撞库。小时上限不能省：只限每分钟 10 次的话，一个来源 20 分钟
	// 就能占满号码每小时的总桶，让号码主人登录不了。
	authPhoneIPMaxPerMin  = 10
	authPhoneIPMaxPerHour = 40
	// 一个号码所有来源合计：防换着 IP 撞同一个号码。取单个来源上限的 3 倍和 5 倍，
	// 至少 3 个来源才能占满一分钟、5 个来源才能占满一小时；一天最多试 4800 次密码。
	authPhoneMaxPerMin  = 30
	authPhoneMaxPerHour = 200
	// 同一来源不分号码合计。换个号码就是新的号码桶，而登录要跑 bcrypt（约 50ms CPU），
	// 没有这一层就是个未鉴权的 CPU 放大器。每秒 1 次，高于共用出口下正常用户的登录频次。
	authIPMaxPerMin = 60
	// 显式关掉 reject_login_without_password 时：没有密码的老账号，同一来源每小时最多放行登录 5 次、
	// 首次设密码 5 次，两者分开计数。这时两步都不需要凭据，只能靠限流拖慢批量夺号。
	passwordlessIPMaxPerHour = 5
	// 默认（拒绝无密码登录）时的首次设密码：必须持有有效登录，按账号限；来源只留一个宽松的总上限，
	// 老账号大多没有密码，会在同一出口集中升级。
	firstPasswordUserMaxPerHour = 5
	firstPasswordIPMaxPerHour   = 100
	// 注册：按 IP 限流，与登录分开计数，批量注册不会占掉同一出口的登录次数。
	// 登录和注册不再要求口算题，防批量注册只靠这里：换个手机号就是新的手机号桶，拦不住。
	// 每次提交都计数，包括用户名重复这类失败的。它也是探测「手机号是否已注册」的唯一上限，所以取得较低；
	// 代价是多人共用一个出口（公司、学校、蜂窝网络）集中注册时，超过 30 次的要等下一小时。
	registerIPMaxPerHour = 30
	// 口算题：按「手机号+IP」限流，只按手机号的话别人能让旧版客户端取不到题、登录不了
	mathChallengePhoneMaxPerMin = 30
	// prekey-bundle：按调用者 userID 限流。群聊初始化会对每个"缺密钥成员"连续取 bundle，
	// 群上限 500 人，阈值必须高于单次批量补发量，否则大群密钥分发被截断（成员收不到密钥）
	prekeyBundleUserMaxPerMin = 300

	rateLimitWindow = time.Minute
)

var (
	authIPLimiter            = ratelimit.New(authIPMaxPerMin, rateLimitWindow)
	authPhoneIPLimiter       = ratelimit.New(authPhoneIPMaxPerMin, rateLimitWindow)
	authPhoneIPHourLimiter   = ratelimit.New(authPhoneIPMaxPerHour, time.Hour)
	authPhoneLimiter         = ratelimit.New(authPhoneMaxPerMin, rateLimitWindow)
	authPhoneHourLimiter     = ratelimit.New(authPhoneMaxPerHour, time.Hour)
	registerIPLimiter        = ratelimit.New(registerIPMaxPerHour, time.Hour)
	passwordlessLoginLimiter = ratelimit.New(passwordlessIPMaxPerHour, time.Hour)
	firstPasswordLimiter     = ratelimit.New(passwordlessIPMaxPerHour, time.Hour)
	firstPasswordUserLimiter = ratelimit.New(firstPasswordUserMaxPerHour, time.Hour)
	firstPasswordIPLimiter   = ratelimit.New(firstPasswordIPMaxPerHour, time.Hour)
	mathChallengeLimiter     = ratelimit.New(mathChallengePhoneMaxPerMin, rateLimitWindow)
	prekeyBundleLimiter      = ratelimit.New(prekeyBundleUserMaxPerMin, rateLimitWindow)
)

// allowAuthAttempt 校验密码前的限流，不通过就不能再去比对密码。
// ⚠️ 顺序不能换：前一级拒绝的请求不计入后一级，否则一个来源被拒后继续发，仍会占满别人号码的总桶。
// ⚠️ 登录要在查用户之前调用：只对存在的用户限流，限流本身就成了枚举手机号的途径。
func allowAuthAttempt(phone, ip string) bool {
	return authIPLimiter.Allow("auth:ip:"+ip) && allowAuthByPhone(phone, ip)
}

// rejectPasswordlessLogin 读配置 reject_login_without_password，默认 true
func rejectPasswordlessLogin() bool {
	return web.AppConfig.DefaultBool("reject_login_without_password", true)
}

// allowFirstPassword 首次设密码的限流。先判断账号：单个账号被拒后继续发，不会占掉同一出口别人的次数。
func allowFirstPassword(userID int64, ip string) bool {
	if !rejectPasswordlessLogin() {
		return firstPasswordLimiter.Allow(ip)
	}
	return firstPasswordUserLimiter.Allow(strconv.FormatInt(userID, 10)) && firstPasswordIPLimiter.Allow(ip)
}

// allowRegister 注册的限流，来源另用一个桶，号码的桶与登录共用。
func allowRegister(phone, ip string) bool {
	return registerIPLimiter.Allow("register:ip:"+ip) && allowAuthByPhone(phone, ip)
}

// allowAuthByPhone 按号码限流，只由上面两个函数在来源通过之后调用。
func allowAuthByPhone(phone, ip string) bool {
	source := "auth:phone:" + phone + "|" + ip
	return authPhoneIPLimiter.Allow(source) && authPhoneIPHourLimiter.Allow(source) &&
		authPhoneLimiter.Allow("auth:phone:"+phone) && authPhoneHourLimiter.Allow("auth:phone:"+phone)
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

// ClientAddr 请求的真实来源地址，给按 IP 放行的地方用，比 rateLimitIP 严格：
// 同机转来的请求必须同时带 X-Real-IP 和 X-Forwarded-For，且后者最后一段与前者相同，否则返回 false，
// 调用方必须拒绝。不能退回成「来自本机」，那样 nginx 漏设请求头时所有人都成了本机。
func ClientAddr(r *http.Request) (netip.Addr, bool) {
	peer, err := netip.ParseAddrPort(r.RemoteAddr)
	if err != nil {
		return netip.Addr{}, false
	}
	peerIP := peer.Addr().Unmap().WithZone("")
	if !peerIP.IsLoopback() {
		return peerIP, true
	}
	forwarded := strings.Join(r.Header.Values("X-Forwarded-For"), ",")
	last, err := netip.ParseAddr(strings.TrimSpace(forwarded[strings.LastIndex(forwarded, ",")+1:]))
	if err != nil {
		return netip.Addr{}, false
	}
	realValues := r.Header.Values("X-Real-IP")
	if len(realValues) != 1 {
		return netip.Addr{}, false
	}
	real, err := netip.ParseAddr(strings.TrimSpace(realValues[0]))
	if err != nil || real != last {
		return netip.Addr{}, false
	}
	return last.Unmap().WithZone(""), true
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
