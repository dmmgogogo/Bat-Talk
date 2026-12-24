// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"regexp"
	"secure-chat/conf"
	"slices"
	"strings"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
	"github.com/beego/i18n"
)

type BaseController struct {
	web.Controller
	i18n.Locale
	Code   int64
	Msg    string
	Result interface{}
	Token  string
	UserId int64
	// TokenDeviceID 当前 token 的 claims 里的设备号，重新签发 token 时沿用
	TokenDeviceID string
	// TokenVersion 当前 token 的 claims 里的 token_version，写入前需要持锁复核时用
	TokenVersion int
	// UserInfo *apiModel.User
}

func (c *BaseController) Prepare() {
	// accept-language = zh-CN, zh-SG, zh-HK, en-US, en-GB, ja-JP 等，默认zh
	// ⚠️ 必须先设置语言，否则 Error() 方法中的 c.Tr() 无法正确翻译
	acceptLanguage := c.Ctx.Input.Header("Accept-Language")
	c.Lang = "zh" // 默认中文
	if acceptLanguage != "" {
		// 取第一个语言（优先级最高）
		firstLang := strings.Split(acceptLanguage, ",")[0]
		// 去除权重标识（如 ;q=0.9）
		firstLang = strings.Split(firstLang, ";")[0]
		firstLang = strings.TrimSpace(firstLang)

		// 判断语言类型：所有 zh-* 归为 zh，所有 en-* 归为 en，所有 ja-* 归为 ja
		if strings.HasPrefix(firstLang, "zh") {
			c.Lang = "zh"
		} else if strings.HasPrefix(firstLang, "en") {
			c.Lang = "en"
		} else if strings.HasPrefix(firstLang, "ja") {
			c.Lang = "ja"
		}
	}
	logs.Debug("[BaseController][Prepare] acceptLanguage: %s, Lang: %s", acceptLanguage, c.Lang)

	// 排除登录注册接口
	path := c.Ctx.Request.URL.Path
	if slices.Contains(conf.NonLoginPathsBackend, path) {
		return
	}

	// 解析 JWT Token
	authHeader := c.Ctx.Input.Header("Authorization")
	if authHeader == "" {
		logs.Error("[BaseController] 缺少 Authorization 请求头")
		c.Error(conf.UNAUTHORIZED, c.Tr("api.unauthorized"))
		return
	}

	// 验证 Bearer 格式
	tokenString := strings.TrimPrefix(authHeader, "Bearer ")
	if tokenString == authHeader {
		logs.Error("[BaseController] Authorization 格式错误")
		c.Error(conf.UNAUTHORIZED, c.Tr("api.invalid_token"))
		return
	}

	// 完整校验 Token：解析 + 登出黑名单 + token_version（与 WebSocket 入口共用同一套逻辑）
	claims, err := ValidateTokenFully(tokenString)
	if err != nil {
		switch {
		case errors.Is(err, ErrTokenBlacklisted):
			logs.Warn("[BaseController] Token 已登出（黑名单）")
		case errors.Is(err, ErrTokenVersionMismatch):
			logs.Warn("[BaseController] %v", err) // 错误信息中已带 userID
		default:
			logs.Error("[BaseController] Token 解析失败: %v", err)
		}
		if code := revokedTokenCode(err, tokenString); code != conf.TOKEN_INVALID {
			c.Error(code)
			return
		}
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	}

	if err := CheckDeviceIDRequired(claims, path); err != nil {
		logs.Warn("[BaseController] %v: userID=%d", err, claims.UserID)
		c.Error(conf.CLIENT_UPGRADE_REQUIRED)
		return
	}
	if claims.MustChangePassword {
		// 能调用的几个接口对待授权的设备同样放行，所以下面不再按待授权判断
		if !mustChangePasswordRoutes[c.Ctx.Request.Method+" "+path] {
			logs.Warn("[BaseController] 要先修改一次性密码: userID=%d", claims.UserID)
			c.errorMustChangePassword()
			return
		}
	} else if claims.IsPending() && !isPendingAllowed(c.Ctx.Request.Method, path) {
		logs.Warn("[BaseController] 待授权设备不能调用该接口: userID=%d", claims.UserID)
		c.Error(conf.DEVICE_NOT_AUTHORIZED)
		return
	}

	// 设置用户 ID
	c.UserId = claims.UserID
	c.TokenDeviceID = claims.DeviceID
	c.TokenVersion = claims.TokenVersion
	logs.Debug("[BaseController] 解析 Token 成功, UserID: %d", c.UserId)
}

// mustChangePasswordRoutes 用一次性密码登录后、改密码之前能调用的接口，键是「方法 完整路径」，必须整串匹配。
// 登出、升级检查（/api/health）在 conf.NonLoginPathsBackend 里，不经过这里。
var mustChangePasswordRoutes = map[string]bool{
	"POST /api/v1/auth/password": true,
	"GET /api/v1/auth/profile":   true,
}

// errorMustChangePassword 约定的响应：HTTP 403，业务码 2711
func (c *BaseController) errorMustChangePassword() {
	c.Ctx.Output.SetStatus(http.StatusForbidden)
	c.Error(conf.MUST_CHANGE_PASSWORD)
}

// pendingAllowedRoutes 待授权 token 能调用的接口，键是「方法 完整路径」。
// /auth/logout 和 /auth/refresh-token 在 conf.NonLoginPathsBackend 里，不经过这里。
// /keys/identity 只允许重置身份，/auth/password 只允许账号没有密码时设置，由各自的控制器判断。
var pendingAllowedRoutes = map[string]bool{
	"POST /api/v1/auth/activate/challenge": true,
	"POST /api/v1/auth/activate":           true,
	"GET /api/v1/keys/status":              true,
	"GET /api/v1/auth/profile":             true, // 要知道有没有密码，才能让没有密码的先设一个
	"POST /api/v1/keys/identity":           true,
	"POST /api/v1/auth/password":           true,
	"POST /api/v1/pairing/sessions":        true,
}

// pendingAllowedPairing 扫码授权里新设备一侧带会话号的接口；peer、payload 属于已登录设备一侧，不在其中。
var pendingAllowedPairing = regexp.MustCompile(
	`^(GET /api/v1/pairing/sessions/[0-9a-f]{32}|POST /api/v1/pairing/sessions/[0-9a-f]{32}/(received|complete|cancel))$`)

// isPendingAllowed 待授权 token 能否调用该接口。
// ⚠️ 必须整串匹配，不能改成前缀判断：路由匹配前会先整理路径，
// /pairing/sessions/x/../../friends/list 这样的请求会落到好友列表上。
func isPendingAllowed(method, path string) bool {
	route := method + " " + path
	return pendingAllowedRoutes[route] || pendingAllowedPairing.MatchString(route)
}

// GetCurrentUserID 获取当前用户ID
func (c *BaseController) GetCurrentUserID() int64 {
	// if c.UserInfo != nil {
	// 	return c.UserInfo.ID
	// }
	return c.UserId
}

// TraceJson
func (c *BaseController) TraceJson() {
	res := map[string]interface{}{"code": c.Code, "msg": c.Msg, "data": c.Result}
	c.Data["json"] = res
	c.ServeJSON()
	c.StopRun()
}

func (c *BaseController) Success(obj interface{}) {
	c.Code = 200
	c.Msg = "success"
	c.Result = obj
	c.TraceJson()
}

// 调用此函数，会终止当前函数内其他的逻辑处理（跳出）
func (c *BaseController) Error(code int64, msg ...string) {
	if code < 1 {
		code = 500
	}
	c.Code = code
	if len(msg) > 0 {
		// 优先返回调用方传入的业务错误信息，避免出现“参数错误(具体原因)”这类通用包裹文案。
		c.Msg = strings.Join(msg, ",")
	} else if c.Code > 0 {
		c.Msg = c.Tr("error." + fmt.Sprintf("%d", c.Code))
	}

	logs.Error("[Error] Code: %d, Message: %s", code, c.Msg)
	c.TraceJson()
}

// ParseJson 解析 JSON 请求体
func (c *BaseController) ParseJson(r interface{}) error {
	err := json.Unmarshal(c.Ctx.Input.RequestBody, r)
	if err != nil {
		logs.Error("[ParseJson]Failed to parse: %v", err)
	}
	return err
}
