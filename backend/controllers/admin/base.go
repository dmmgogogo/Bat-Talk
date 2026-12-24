// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// Package admin 管理后台的接口和页面，只给站长一个人用。说明见 docs/admin-console.md。
package admin

import (
	"net/http"
	"net/url"

	"secure-chat/conf"
	"secure-chat/controllers/api"
	"secure-chat/models/admin"
	"secure-chat/services/adminauth"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
)

const (
	sessionCookie = "admin_session"
	cookiePath    = "/admin"
	// csrfHeader 写请求必须带。全局 CORS 的允许列表里没有它，别的网站发不出来
	csrfHeader = "X-Admin-Request"
)

// BaseController 只校验来源和跨站，登录和页面用；其余接口用 SessionController。
// 不调用 api.BaseController 的 Prepare：那是普通用户的鉴权。
type BaseController struct {
	api.BaseController
	IP string
}

// Prepare 名单外的来源必须在做任何别的事之前返回，响应与不存在的路径一致
func (c *BaseController) Prepare() {
	c.Lang = "zh"
	ip, ok := api.ClientAddr(c.Ctx.Request)
	if !ok || !adminauth.Allowed(ip) {
		web.Exception(http.StatusNotFound, c.Ctx)
		c.StopRun()
	}
	c.IP = ip.String()

	h := c.Ctx.ResponseWriter.Header()
	h.Del("Access-Control-Allow-Origin")
	h.Set("Cache-Control", "no-store")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("X-Frame-Options", "DENY")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("Cross-Origin-Resource-Policy", "same-origin")
	h.Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; "+
		"base-uri 'none'; form-action 'none'; frame-ancestors 'none'")

	if m := c.Ctx.Request.Method; m != http.MethodGet && !sameOrigin(c.Ctx.Request) {
		logs.Warn("[Admin] 拒绝跨站请求: ip=%s", c.IP)
		c.Fail(http.StatusForbidden, conf.FORBIDDEN, "请求来源不正确，请刷新页面后重试")
	}
}

// sameOrigin 写请求要同时带自定义请求头和同源的 Origin。浏览器发 POST 一定带 Origin，没有就拒绝。
func sameOrigin(r *http.Request) bool {
	if r.Header.Get(csrfHeader) != "1" {
		return false
	}
	if site := r.Header.Get("Sec-Fetch-Site"); site != "" && site != "same-origin" {
		return false
	}
	// 协议以 nginx 传来的为准，没有传就当作 https。别的网站没法让浏览器带上这个请求头
	scheme := "https"
	if r.Header.Get("X-Forwarded-Proto") == "http" {
		scheme = "http"
	}
	origin, err := url.Parse(r.Header.Get("Origin"))
	return err == nil && origin.Host != "" && origin.Host == r.Host && origin.Scheme == scheme
}

// Fail 返回错误并结束请求
func (c *BaseController) Fail(status int, code int64, msg string) {
	c.Ctx.Output.SetStatus(status)
	c.Error(code, msg)
}

func (c *BaseController) serverError(what string, err error) {
	logs.Error("[Admin] %s: %v", what, err)
	c.Fail(http.StatusInternalServerError, conf.SERVER_ERROR, "服务器出错，请稍后重试")
}

// audit 写一条不在事务里的操作记录，写不进去就让请求失败
func (c *BaseController) audit(action, target string, after interface{}) {
	if err := admin.WriteAudit(orm.NewOrm(), action, c.IP, target, nil, after); err != nil {
		c.serverError("写操作记录失败", err)
	}
}

// checkPassword 校验管理员密码，不通过时记一条 failAction 并结束请求
func (c *BaseController) checkPassword(password, failAction, target string, wrongStatus int) {
	result, err := adminauth.CheckPassword(password)
	switch {
	case err != nil:
		c.serverError("校验管理员密码失败", err)
	case result == adminauth.PasswordLocked, result == adminauth.PasswordLockedFirst:
		// 锁定期间只记第一条，免得有人一直试把操作记录刷满
		if result == adminauth.PasswordLockedFirst {
			c.audit(failAction, target, map[string]string{"reason": "locked"})
		}
		logs.Warn("[Admin] 密码错误次数过多，已锁定: ip=%s", c.IP)
		c.Fail(http.StatusTooManyRequests, conf.SMS_SEND_TOO_FREQUENT, "密码错误次数过多，请 15 分钟后再试")
	case result != adminauth.PasswordOK:
		c.audit(failAction, target, map[string]string{"reason": "wrong_password"})
		c.Fail(wrongStatus, conf.PASSWORD_INCORRECT, "管理员密码错误")
	}
}

// confirmPassword 已登录时，高危操作再校验一次管理员密码
func (c *BaseController) confirmPassword(password, target string) {
	if password == "" {
		c.Fail(http.StatusBadRequest, conf.PARAMS_ERROR, "请输入管理员密码")
	}
	// 不能用 401：页面会当成会话过期而退出登录
	c.checkPassword(password, admin.ActionConfirmFailed, target, http.StatusForbidden)
}

// SessionController 要登录后台才能用的接口
type SessionController struct {
	BaseController
}

// Prepare 先过来源和跨站校验，再看会话
func (c *SessionController) Prepare() {
	c.BaseController.Prepare()
	if !adminauth.TouchSession(c.Ctx.GetCookie(sessionCookie)) {
		c.Fail(http.StatusUnauthorized, conf.UNAUTHORIZED, "请重新登录")
	}
}
