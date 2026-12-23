// Package adminauth 管理后台的访问控制：来源名单、管理员密码、失败锁定和会话。
// 与普通用户的 JWT 完全分开：会话是存在 Redis 里的随机令牌，只从 Cookie 读取。
package adminauth

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"net/netip"
	"strconv"
	"strings"
	"time"

	"secure-chat/utils"

	"std-library-slim/redis"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
	"golang.org/x/crypto/bcrypt"
)

const (
	// SessionIdle 多久不操作就要重新登录
	SessionIdle = 30 * time.Minute
	// SessionMax 登录后最长有效时间，一直在操作也要重新登录
	SessionMax = 12 * time.Hour

	// 密码连续错 maxFailures 次后锁定 lockWindow，登录和高危操作的确认合并计数
	maxFailures = 5
	lockWindow  = 15 * time.Minute

	sessionKeyPrefix = "admin:session:"
	failureKey       = "admin:failures"
)

// passwordHash 配置里的管理员密码哈希，没有配置或不是 bcrypt 哈希时返回空串
func passwordHash() string {
	hash := strings.TrimSpace(web.AppConfig.DefaultString("admin::password_hash", ""))
	if _, err := bcrypt.Cost([]byte(hash)); err != nil {
		return ""
	}
	return hash
}

// Allowed 来源地址能不能访问后台。名单为空、没有配置密码哈希时一律不能。
func Allowed(ip netip.Addr) bool {
	if passwordHash() == "" {
		return false
	}
	ip = ip.Unmap().WithZone("")
	for _, item := range strings.Split(web.AppConfig.DefaultString("admin::allowed_ips", ""), ",") {
		if item = strings.TrimSpace(item); item == "" {
			continue
		}
		prefix, err := parseAllowed(item)
		if err != nil {
			logs.Error("[Admin] allowed_ips 里有无效的一项，已忽略: %v", err)
			continue
		}
		if prefix.Contains(ip) {
			return true
		}
	}
	return false
}

func parseAllowed(item string) (netip.Prefix, error) {
	if !strings.Contains(item, "/") {
		ip, err := netip.ParseAddr(item)
		if err != nil {
			return netip.Prefix{}, err
		}
		ip = ip.Unmap()
		return netip.PrefixFrom(ip, ip.BitLen()), nil
	}
	prefix, err := netip.ParsePrefix(item)
	if err == nil && prefix.Bits() == 0 {
		return netip.Prefix{}, fmt.Errorf("%s 等于对所有人开放", item)
	}
	return prefix, err
}

// countScript 失败计数。超过上限后不再延长时间，所以锁定从最后一次真正比对密码算起
const countScript = `
local n = redis.call('INCR', KEYS[1])
if n <= tonumber(ARGV[2]) then redis.call('PEXPIRE', KEYS[1], ARGV[1]) end
return n`

// PasswordResult 校验管理员密码的结果
type PasswordResult int

const (
	PasswordOK PasswordResult = iota
	PasswordWrong
	PasswordLocked // 失败次数过多，没有比对
)

// CheckPassword 校验管理员密码。Redis 出错时返回 error，调用方必须拒绝。
// 先计数再比对，成功后清零：先比对再计数的话，并发请求能超过次数上限。
func CheckPassword(password string) (PasswordResult, error) {
	n, err := redis.RDB().Cli().Eval(context.Background(), countScript, []string{failureKey},
		lockWindow.Milliseconds(), maxFailures).Int64()
	if err != nil {
		return PasswordWrong, err
	}
	if n > maxFailures {
		return PasswordLocked, nil
	}
	if !utils.VerifyPassword(passwordHash(), password) {
		return PasswordWrong, nil
	}
	if _, err := redis.RDB().Del(failureKey); err != nil {
		logs.Warn("[Admin] 清除失败计数出错: %v", err)
	}
	return PasswordOK, nil
}

// sessionKey Redis 里只存令牌的哈希
func sessionKey(token string) string {
	sum := sha256.Sum256([]byte(token))
	return sessionKeyPrefix + hex.EncodeToString(sum[:])
}

// passwordMark 会话绑定当时的密码哈希，换了密码旧会话就失效
func passwordMark() string {
	sum := sha256.Sum256([]byte(passwordHash()))
	return hex.EncodeToString(sum[:8])
}

// NewSession 建立会话，返回要写进 Cookie 的令牌
func NewSession() (string, error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	token := base64.RawURLEncoding.EncodeToString(b)
	value := strconv.FormatInt(time.Now().Unix(), 10) + ":" + passwordMark()
	if err := redis.RDB().Set(sessionKey(token), value, SessionIdle); err != nil {
		return "", err
	}
	return token, nil
}

// TouchSession 会话是否有效，有效就顺延空闲时间。Redis 出错按无效处理。
func TouchSession(token string) bool {
	if token == "" {
		return false
	}
	key := sessionKey(token)
	value, err := redis.RDB().Get(key)
	if err != nil {
		return false
	}
	created, mark, _ := strings.Cut(value, ":")
	at, err := strconv.ParseInt(created, 10, 64)
	left := SessionMax - time.Since(time.Unix(at, 0))
	if err != nil || mark != passwordMark() || left <= 0 {
		_ = EndSession(token)
		return false
	}
	// 只延长、不重写：登出之后不会被并发的请求写回来
	ok, err := redis.RDB().Expire(key, min(SessionIdle, left), true)
	return err == nil && ok
}

// EndSession 登出
func EndSession(token string) error {
	_, err := redis.RDB().Del(sessionKey(token))
	return err
}
