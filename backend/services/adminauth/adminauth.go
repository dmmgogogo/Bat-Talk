// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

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
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"secure-chat/utils"

	"secure-chat/pkg/redis"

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
)

// 变量只为了测试时换成别的键，不与 controllers/admin 的用例互相影响
var (
	epochKey   = "admin:epoch" // 当前的会话批次号，见 RevokeAllSessions
	failureKey = "admin:failures"
)

type settings struct {
	allowed      []netip.Prefix
	passwordHash string // 没有配置或不是 bcrypt 哈希时为空
}

var current atomic.Pointer[settings]

// Load 启动时读一次配置并缓存，写错的项在这时报一次；改了配置要重启。没有调用过时后台关闭。
func Load() {
	s := &settings{}
	hash := strings.TrimSpace(web.AppConfig.DefaultString("admin::password_hash", ""))
	if _, err := bcrypt.Cost([]byte(hash)); err == nil {
		s.passwordHash = hash
	} else if hash != "" {
		logs.Error("[Admin] password_hash 不是有效的哈希，后台关闭，请用 cmd/adminpw 重新生成")
	}
	for _, item := range strings.Split(web.AppConfig.DefaultString("admin::allowed_ips", ""), ",") {
		if item = strings.TrimSpace(item); item == "" {
			continue
		}
		prefix, err := parseAllowed(item)
		if err != nil {
			logs.Error("[Admin] allowed_ips 里有无效的一项，已忽略: %v", err)
			continue
		}
		s.allowed = append(s.allowed, prefix)
	}
	current.Store(s)
	if s.passwordHash == "" || len(s.allowed) == 0 {
		logs.Info("[Admin] 管理后台没有打开")
	} else {
		logs.Info("[Admin] 管理后台已打开，名单有 %d 项", len(s.allowed))
	}
}

func passwordHash() string {
	if s := current.Load(); s != nil {
		return s.passwordHash
	}
	return ""
}

// Allowed 来源地址能不能访问后台。名单为空、没有有效的密码哈希时一律不能。
func Allowed(ip netip.Addr) bool {
	if passwordHash() == "" {
		return false
	}
	ip = ip.Unmap().WithZone("")
	return slices.ContainsFunc(current.Load().allowed, func(p netip.Prefix) bool { return p.Contains(ip) })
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
	// PasswordLockedFirst 同上，且是这次锁定里的第一次，只有它要写操作记录
	PasswordLockedFirst
)

// CheckPassword 校验管理员密码。Redis 出错时返回 error，调用方必须拒绝。
// 先计数再比对，成功后清零：先比对再计数的话，并发请求能超过次数上限。
func CheckPassword(password string) (PasswordResult, error) {
	n, err := redis.RDB().Cli().Eval(context.Background(), countScript, []string{failureKey},
		lockWindow.Milliseconds(), maxFailures).Int64()
	if err != nil {
		return PasswordWrong, err
	}
	if n == maxFailures+1 {
		return PasswordLockedFirst, nil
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

func randomToken() (string, error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(b), nil
}

// getScript 键不存在时返回空串，与出错区分开
const getScript = `return redis.call('GET', KEYS[1]) or ''`

func get(key string) (string, error) {
	return redis.RDB().Cli().Eval(context.Background(), getScript, []string{key}).Text()
}

// NewSession 建立会话，返回要写进 Cookie 的令牌
func NewSession() (string, error) {
	token, err := randomToken()
	if err != nil {
		return "", err
	}
	epoch, err := get(epochKey)
	if err != nil {
		return "", err
	}
	if epoch == "" {
		// 第一次使用。两个请求同时到这里时，输的一方会话无效，重新登录即可
		if epoch, err = RevokeAllSessions(); err != nil {
			return "", err
		}
	}
	value := strings.Join([]string{strconv.FormatInt(time.Now().Unix(), 10), passwordMark(), epoch}, ":")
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
	value, err := get(key)
	if err != nil || value == "" {
		return false
	}
	epoch, err := get(epochKey)
	if err != nil {
		return false
	}
	parts := strings.Split(value, ":")
	if len(parts) != 3 {
		return false
	}
	at, err := strconv.ParseInt(parts[0], 10, 64)
	left := SessionMax - time.Since(time.Unix(at, 0))
	if err != nil || parts[1] != passwordMark() || epoch == "" || parts[2] != epoch || left <= 0 {
		_ = EndSession(token)
		return false
	}
	// 只延长、不重写：登出之后不会被并发的请求写回来
	ok, err := redis.RDB().PExpire(key, min(SessionIdle, left))
	return err == nil && ok
}

// RevokeAllSessions 让所有会话失效：每个会话都记着建立时的批次号，换掉批次号即可，不用逐个找出来删。
func RevokeAllSessions() (epoch string, err error) {
	if epoch, err = randomToken(); err != nil {
		return "", err
	}
	return epoch, redis.RDB().Set(epochKey, epoch)
}

// EndSession 登出
func EndSession(token string) error {
	_, err := redis.RDB().Del(sessionKey(token))
	return err
}
