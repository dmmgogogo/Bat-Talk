// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package admin

import (
	"net/http"
	"time"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/admin"
	"secure-chat/services/adminauth"
	"secure-chat/services/ratelimit"

	"github.com/beego/beego/v2/core/logs"
)

// loginLimiter 登录限流，按来源地址。校验密码很耗 CPU，另有 adminauth 的失败锁定
var loginLimiter = ratelimit.New(10, time.Minute)

// limitedAudit 被限流的登录每分钟只记第一条，其余只打日志
var limitedAudit = ratelimit.New(1, time.Minute)

// AuthController 后台登录和登出
type AuthController struct {
	BaseController
}

// Login 登录后台
// @Title 登录后台
// @Param body body dto.AdminLoginReq true "管理员密码"
// @Success 200 {object} map[string]interface{} "会话写在 Cookie 里"
// @Failure 2702 {object} map[string]interface{} "密码错误（HTTP 401）"
// @Failure 2105 {object} map[string]interface{} "过于频繁或已锁定（HTTP 429）"
// @router /admin/api/login [post]
func (c *AuthController) Login() {
	// ⚠️ 请求体含明文密码，禁止打印
	var req dto.AdminLoginReq
	if err := c.ParseJson(&req); err != nil || req.Password == "" {
		c.Fail(http.StatusBadRequest, conf.PARAMS_ERROR, "请输入密码")
	}
	if !loginLimiter.Allow(c.IP) {
		if limitedAudit.Allow(c.IP) {
			c.audit(admin.ActionLoginFailed, "", map[string]string{"reason": "rate_limited"})
		}
		logs.Warn("[Admin] 登录过于频繁: ip=%s", c.IP)
		c.Fail(http.StatusTooManyRequests, conf.SMS_SEND_TOO_FREQUENT, "操作过于频繁，请稍后再试")
	}
	c.checkPassword(req.Password, admin.ActionLoginFailed, "", http.StatusUnauthorized)

	// 先写记录再建会话：记录写不进去就不能登录
	if req.RevokeOthers {
		c.audit(admin.ActionLoginSuccess, "", map[string]bool{"revoke_others": true})
		if _, err := adminauth.RevokeAllSessions(); err != nil {
			c.serverError("作废旧会话失败", err)
		}
	} else {
		c.audit(admin.ActionLoginSuccess, "", nil)
	}
	token, err := adminauth.NewSession()
	if err != nil {
		c.serverError("建立会话失败", err)
	}
	c.setSessionCookie(token, int(adminauth.SessionMax/time.Second))
	c.Success(nil)
}

// Logout 登出后台。会话已过期时同样返回成功
// @Title 登出后台
// @router /admin/api/logout [post]
func (c *AuthController) Logout() {
	token := c.Ctx.GetCookie(sessionCookie)
	if adminauth.TouchSession(token) {
		if err := adminauth.EndSession(token); err != nil {
			c.serverError("登出失败", err)
		}
		c.audit(admin.ActionLogout, "", nil)
	}
	c.setSessionCookie("", -1)
	c.Success(nil)
}

// LogoutAllController 要登录后才能用，所以与登录、登出分开
type LogoutAllController struct {
	SessionController
}

// LogoutAll 退出所有会话，包括当前这个
// @Title 退出所有会话
// @router /admin/api/logout-all [post]
func (c *LogoutAllController) LogoutAll() {
	// 先作废再写记录：怀疑有人登录着时，作废比记录要紧
	if _, err := adminauth.RevokeAllSessions(); err != nil {
		c.serverError("作废会话失败", err)
	}
	c.audit(admin.ActionLogoutAll, "", nil)
	c.setSessionCookie("", -1)
	c.Success(nil)
}

// setSessionCookie 固定带 Secure，没有关闭的开关：本机测试用 http://localhost，Chrome 对本机地址照样接受
func (c *BaseController) setSessionCookie(value string, maxAge int) {
	http.SetCookie(c.Ctx.ResponseWriter, &http.Cookie{
		Name: sessionCookie, Value: value, Path: cookiePath, MaxAge: maxAge,
		HttpOnly: true, Secure: true, SameSite: http.SameSiteStrictMode,
	})
}
