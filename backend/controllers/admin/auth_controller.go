package admin

import (
	"net/http"
	"time"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/admin"
	"secure-chat/services/adminauth"
	"secure-chat/services/ratelimit"
)

// loginLimiter 登录限流，按来源地址。校验密码很耗 CPU，另有 adminauth 的失败锁定
var loginLimiter = ratelimit.New(10, time.Minute)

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
		c.audit(admin.ActionLoginFailed, "", map[string]string{"reason": "rate_limited"})
		c.Fail(http.StatusTooManyRequests, conf.SMS_SEND_TOO_FREQUENT, "操作过于频繁，请稍后再试")
	}
	c.checkPassword(req.Password, admin.ActionLoginFailed, "", http.StatusUnauthorized)

	// 先写记录再建会话：记录写不进去就不能登录
	c.audit(admin.ActionLoginSuccess, "", nil)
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

// setSessionCookie 固定带 Secure，没有关闭的开关：本机测试用 http://localhost，Chrome 对本机地址照样接受
func (c *AuthController) setSessionCookie(value string, maxAge int) {
	http.SetCookie(c.Ctx.ResponseWriter, &http.Cookie{
		Name: sessionCookie, Value: value, Path: cookiePath, MaxAge: maxAge,
		HttpOnly: true, Secure: true, SameSite: http.SameSiteStrictMode,
	})
}
