package api

import (
	"errors"
	"fmt"

	"secure-chat/models/auth"
	"secure-chat/utils"

	"github.com/beego/beego/v2/core/logs"
)

// token 校验失败的两类业务原因，调用方用 errors.Is 区分后决定日志措辞；
// 两者对外都应返回"token 无效"，不向客户端泄露具体原因。
var (
	// ErrTokenBlacklisted token 已被主动登出（命中黑名单）
	ErrTokenBlacklisted = errors.New("Token 已登出（黑名单）")
	// ErrTokenVersionMismatch token_version 与用户当前版本不一致（密码已修改）
	ErrTokenVersionMismatch = errors.New("token 已失效（密码已修改）")
)

// getUserTokenVersion 测试缝：单测通过替换此变量注入桩，避免依赖真实 Redis/DB。
// 生产路径始终指向 auth.GetUserTokenVersion，不要在非测试代码中改写。
var getUserTokenVersion = auth.GetUserTokenVersion

// ValidateTokenFully 完整校验 token：解析 → 登出黑名单 → token_version。
// HTTP（BaseController.Prepare）与 WebSocket 两条入口共用，避免鉴权逻辑分叉。
// 返回的 error 供调用方决定如何响应（HTTP JSON 或 WebSocket 401）。
//
// 注意：查询 token_version 出错时保守放行（只打 warn），与黑名单策略一致——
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
		return claims, nil
	}
	if claims.TokenVersion != currentTV {
		return nil, fmt.Errorf("%w: userID=%d", ErrTokenVersionMismatch, claims.UserID)
	}

	return claims, nil
}
