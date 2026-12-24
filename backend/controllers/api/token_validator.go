// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"secure-chat/conf"
	"secure-chat/models/auth"
	"secure-chat/utils"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
)

// token 校验失败的几类业务原因，调用方用 errors.Is 区分后决定日志措辞；
// 两者对外都应返回"token 无效"，不向客户端泄露具体原因。
var (
	// ErrTokenBlacklisted token 已被主动登出（命中黑名单）
	ErrTokenBlacklisted = errors.New("Token 已登出（黑名单）")
	// ErrTokenVersionMismatch token_version 与用户当前版本不一致（密码已修改）
	ErrTokenVersionMismatch = errors.New("token 已失效（密码已修改）")
	// ErrDeviceSessionInvalid 设备行不存在，或 session_version 已变（这台设备被移除）
	ErrDeviceSessionInvalid = errors.New("token 已失效（设备已下线）")
	// ErrLegacyTokenExpired 过了 legacy_token_until，default-device 的 token 全部作废
	ErrLegacyTokenExpired = errors.New("旧版 token 已过截止日")
	// ErrDeviceIDRequired require_device_id 打开后，设备号为 default-device 的 token 被拒绝。
	// 与上面几个不同，对外要返回 CLIENT_UPGRADE_REQUIRED
	ErrDeviceIDRequired = errors.New("客户端版本过低（未上报设备号）")
)

// getUserTokenVersion 测试缝：单测通过替换此变量注入桩，避免依赖真实 Redis/DB。
// 生产路径始终指向 auth.GetUserTokenVersion，不要在非测试代码中改写。
var getUserTokenVersion = auth.GetUserTokenVersion

// getDeviceSessionVersion 测试缝，用途同 getUserTokenVersion
var getDeviceSessionVersion = auth.GetDeviceSessionVersion

// ValidateTokenFully 完整校验 token：解析 → 登出黑名单 → token_version → 设备会话。
// HTTP（BaseController.Prepare）与 WebSocket 两条入口共用，避免鉴权逻辑分叉。
// 返回的 error 供调用方决定如何响应（HTTP JSON 或 WebSocket 401）。
//
// 待授权 token 在这里同样算有效，调用方自己按 claims.IsPending() 限制能做什么。
// require_device_id 的限制要按路径放行，不在这里判断，见 CheckDeviceIDRequired。
//
// 注意：查询 token_version 或设备会话出错时保守放行（只打 warn），与黑名单策略一致——
// Redis/DB 抖动时若改为拒绝，会把全部正常用户挡在门外。
func ValidateTokenFully(tokenString string) (*utils.Claims, error) {
	claims, err := utils.ParseToken(tokenString)
	if err != nil {
		return nil, err
	}

	// 已登出（在黑名单）的 token 拒绝——只影响主动登出过的 token，未登出的老 token 照常有效
	if utils.IsTokenBlacklisted(tokenString) {
		return nil, ErrTokenBlacklisted
	}

	// token_version 校验：改密码后作废该用户所有旧 token。
	// 老 token 没有 tv 字段 → 解析为 0，与 users.token_version 默认值 0 相等 → 不受影响。
	currentTV, tvErr := getUserTokenVersion(claims.UserID)
	if tvErr != nil {
		logs.Warn("[TokenValidator] 查询 token_version 失败，保守放行: userID=%d error=%v", claims.UserID, tvErr)
	} else if claims.TokenVersion != currentTV {
		return nil, fmt.Errorf("%w: userID=%d", ErrTokenVersionMismatch, claims.UserID)
	}

	if err := validateDeviceSession(claims); err != nil {
		return nil, err
	}

	return claims, nil
}

// getRevokeReason、isSessionSuperseded 测试缝，用途同 getUserTokenVersion
var (
	getRevokeReason     = auth.GetRevokeReason
	isSessionSuperseded = auth.IsSessionSuperseded
)

// revokedCode token 失效时回给客户端的业务码，err 是 ValidateTokenFully 或 validateDeviceSession 返回的。
// 只在失效后查库，正常请求不多一次查询；查不出来按 TOKEN_INVALID。
// 旧版客户端不认识新码，会既不退出也不续期，default-device 的 token 除了封禁一律 TOKEN_INVALID。
func revokedCode(err error, claims *utils.Claims) int64 {
	switch {
	case claims == nil:
		return conf.TOKEN_INVALID
	case errors.Is(err, ErrTokenVersionMismatch):
		reason, dbErr := getRevokeReason(claims.UserID, claims.TokenVersion)
		if dbErr != nil {
			logs.Warn("[TokenValidator] 查询失效原因失败，按 token 失效处理: userID=%d error=%v", claims.UserID, dbErr)
			return conf.TOKEN_INVALID
		}
		if reason == auth.RevokedBanned {
			return conf.ACCOUNT_BANNED
		}
		if claims.IsLegacyDevice() {
			return conf.TOKEN_INVALID
		}
		switch reason {
		case auth.RevokedByBan:
			return conf.REVOKED_BY_BAN
		case auth.RevokedByReset:
			return conf.REVOKED_BY_RESET
		}
	case errors.Is(err, ErrDeviceSessionInvalid):
		superseded, dbErr := isSessionSuperseded(claims.UserID, claims.DeviceID, claims.DeviceVersion)
		if dbErr != nil {
			logs.Warn("[TokenValidator] 查询设备会话失效原因失败，按 token 失效处理: userID=%d error=%v", claims.UserID, dbErr)
		} else if superseded {
			return conf.SESSION_SUPERSEDED
		}
	}
	return conf.TOKEN_INVALID
}

// revokedTokenCode 同 revokedCode，只有 token 串时用。解析不了的按 TOKEN_INVALID。
func revokedTokenCode(err error, tokenString string) int64 {
	claims, parseErr := utils.ParseToken(tokenString)
	if parseErr != nil {
		return conf.TOKEN_INVALID
	}
	return revokedCode(err, claims)
}

// validateDeviceSession 校验设备会话：设备行必须存在，且 dv 等于行里的 session_version。
// default-device 的 token（旧版客户端）没有自己的设备行，只看截止日。
func validateDeviceSession(claims *utils.Claims) error {
	if claims.IsLegacyDevice() {
		if legacyTokenExpired(time.Now()) {
			return fmt.Errorf("%w: userID=%d", ErrLegacyTokenExpired, claims.UserID)
		}
		return nil
	}
	current, err := getDeviceSessionVersion(claims.UserID, claims.DeviceID)
	if errors.Is(err, auth.ErrDeviceNotFound) {
		// 行不存在是确定的结果，不属于查询出错，不能放行
		return fmt.Errorf("%w: userID=%d", ErrDeviceSessionInvalid, claims.UserID)
	}
	if err != nil {
		logs.Warn("[TokenValidator] 查询设备会话失败，保守放行: userID=%d error=%v", claims.UserID, err)
		return nil
	}
	if claims.DeviceVersion != current {
		return fmt.Errorf("%w: userID=%d", ErrDeviceSessionInvalid, claims.UserID)
	}
	return nil
}

// deviceIDOptionalPaths require_device_id 打开后，default-device 的 token 仍能调用的接口：
// 换成带设备号的 token，以及登出。续期接口不走 Prepare，也不拦，见 AuthController.RefreshToken。
var deviceIDOptionalPaths = []string{
	"/api/v1/auth/device-session",
	"/api/v1/auth/logout",
}

// legacyTokenExpired 是否已过 legacy_token_until（YYYY-MM-DD，当天仍有效，按服务器时区）。
// 留空不设截止日；写错了也当作没设，并记错误日志，不能因为一个错字把所有人踢下线。
func legacyTokenExpired(now time.Time) bool {
	until := strings.TrimSpace(web.AppConfig.DefaultString("legacy_token_until", ""))
	if until == "" {
		return false
	}
	day, err := time.ParseInLocation(time.DateOnly, until, now.Location())
	if err != nil {
		logs.Error("[TokenValidator] legacy_token_until 格式不对，要写成 YYYY-MM-DD，本项没有生效")
		return false
	}
	return !now.Before(day.AddDate(0, 0, 1))
}

// requireDeviceID 读配置 require_device_id，默认 true
func requireDeviceID() bool {
	return web.AppConfig.DefaultBool("require_device_id", true)
}

// CheckDeviceIDRequired 开关 require_device_id 打开时，拒绝 default-device 的 token（返回 ErrDeviceIDRequired）。
// path 是请求的完整路径（c.Ctx.Request.URL.Path）。各鉴权入口在 ValidateTokenFully 通过之后调用，
// HTTP 入口对该错误回 conf.CLIENT_UPGRADE_REQUIRED。
func CheckDeviceIDRequired(claims *utils.Claims, path string) error {
	if !claims.IsLegacyDevice() || !requireDeviceID() || slices.Contains(deviceIDOptionalPaths, path) {
		return nil
	}
	return ErrDeviceIDRequired
}
