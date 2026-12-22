package api

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	mrand "math/rand"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	jsonx "std-library-slim/json"
	"strings"
	"time"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
	"secure-chat/models/key"
	"secure-chat/services/websocket"
	"secure-chat/utils"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
)

// AuthController 认证控制器
type AuthController struct {
	BaseController
}

// dummyPasswordHash 仅用于抹平登录接口的时序侧信道，不对应任何真实密码。
// 由一段随机字符串以 bcrypt.DefaultCost（cost=10，与 utils.HashPassword 一致）生成，
// 源串生成后即丢弃，因此没有任何输入能与它匹配。
// ⚠️ 用途见 Login() 中 orm.ErrNoRows 分支的注释，不是无用常量，请勿删除。
const dummyPasswordHash = "$2a$10$B6WWXbQRzp2UMmX6RFdEtu6UfxpP44FqkL2UfHoWbdvHojXeujdO."

func stripAllWhitespaces(s string) string {
	return strings.Join(strings.Fields(s), "")
}

// maskPhone 手机号脱敏，用于日志：保留前 3 位与后 4 位，中间以 * 掩码（如 138****5678）。
// 过短的号码降级为部分/整体掩码，避免在日志中泄露完整手机号。空串返回空。
func maskPhone(phone string) string {
	n := len(phone)
	switch {
	case n == 0:
		return ""
	case n <= 4:
		return strings.Repeat("*", n)
	case n < 8:
		// 5-7 位：保留首尾各 1 位
		return phone[:1] + strings.Repeat("*", n-2) + phone[n-1:]
	default:
		// >=8 位：保留前 3、后 4
		return phone[:3] + strings.Repeat("*", n-7) + phone[n-4:]
	}
}

// MathChallenge 获取口算题（替代发送短信验证码）
// @Title 获取口算题
// @Description 返回一道 10 以内加减乘除题与 math_token，提交注册/登录时带 answer + math_token
// @Param body body dto.MathChallengeReq true "请求参数"
// @Success 200 {object} dto.MathChallengeResp "口算题"
// @router /api/v1/auth/math-challenge [post]
func (c *AuthController) MathChallenge() {
	var req dto.MathChallengeReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}
	req.PhoneNumber = stripAllWhitespaces(req.PhoneNumber)
	normalizedPhone, err := utils.NormalizeInternationalPhone(req.PhoneNumber)
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "手机号格式错误（需8-15位数字）")
		return
	}
	req.PhoneNumber = normalizedPhone

	// 按手机号限流（NAT-safe），须在手机号归一化之后
	if !mathChallengeLimiter.Allow("math:phone:" + req.PhoneNumber) {
		c.Error(conf.SMS_SEND_TOO_FREQUENT, "操作过于频繁，请稍后再试")
		return
	}
	if req.Scene == "" {
		req.Scene = "login"
	}
	problem, answer := utils.GenerateMathChallenge()
	mathToken, err := utils.SignMathToken(answer, req.PhoneNumber)
	if err != nil {
		logs.Error("[MathChallenge] SignMathToken: %v", err)
		c.Error(conf.SERVER_ERROR)
		return
	}
	c.Success(dto.MathChallengeResp{
		Problem:   problem,
		MathToken: mathToken,
	})
}

// SendSMS 发送短信验证码
// @Title 发送短信验证码
// @Description 发送短信验证码到手机号
// @Param body body dto.SendSMSReq true "请求参数"
// @Success 200 {object} dto.SendSMSResp "成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 2104 {object} map[string]interface{} "短信发送失败"
// @router /api/v1/auth/send-sms [post]
func (c *AuthController) SendSMS() {
	var req dto.SendSMSReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}
	req.PhoneNumber = stripAllWhitespaces(req.PhoneNumber)
	normalizedPhone, err := utils.NormalizeInternationalPhone(req.PhoneNumber)
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "手机号格式错误（需8-15位数字）")
		return
	}
	req.PhoneNumber = normalizedPhone

	// 固定验证码为 111111 (开发环境)
	// TODO: 生产环境接入短信服务商后改为随机生成
	code := "111111"
	expiresAt := time.Now().Add(5 * time.Minute)

	// 使用 Model 方法保存验证码
	codeType := "register"
	if req.CodeType != "" {
		codeType = req.CodeType
	}

	smsCode, err := auth.CreateSMSCode(req.PhoneNumber, code, codeType, expiresAt)
	if err != nil {
		logs.Error("[SendSMS] Failed to save SMS code: %v", err)
		c.Error(conf.SMS_SEND_FAILED)
		return
	}

	// TODO: 接入短信服务商（阿里云、腾讯云等）
	// 当前为开发环境，模拟发送成功
	logs.Info("[SendSMS] 验证码已保存: phone=%s type=%s (Mock Success)", maskPhone(req.PhoneNumber), codeType)

	c.Success(dto.SendSMSResp{
		SMSID:     smsCode.ID,
		ExpiresAt: expiresAt.Unix(),
		Message:   fmt.Sprintf("验证码已发送，5分钟内有效。(开发环境验证码：%s)", code),
	})
}

// Register 用户注册（第一步：发送验证码）
// @Title 用户注册
// @Description 发送短信验证码到手机号
// @Param body body dto.RegisterReq true "请求参数"
// @Success 200 {object} dto.RegisterResp "成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 2104 {object} map[string]interface{} "短信发送失败"
// @router /api/v1/auth/register [post]
func (c *AuthController) Register() {
	var req dto.RegisterReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}
	req.PhoneNumber = stripAllWhitespaces(req.PhoneNumber)
	normalizedPhone, err := utils.NormalizeInternationalPhone(req.PhoneNumber)
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "手机号格式错误（需8-15位数字）")
		return
	}
	req.PhoneNumber = normalizedPhone

	// 固定验证码为 111111 (开发环境)
	// TODO: 生产环境接入短信服务商后改为随机生成
	code := "111111"
	expiresAt := time.Now().Add(5 * time.Minute)

	// 使用 Model 方法保存验证码
	smsCode, err := auth.CreateSMSCode(req.PhoneNumber, code, "register", expiresAt)
	if err != nil {
		logs.Error("[Register] Failed to save SMS code: %v", err)
		c.Error(conf.SMS_SEND_FAILED)
		return
	}

	// TODO: 接入短信服务商（阿里云、腾讯云等）
	// 当前为开发环境，模拟发送成功
	logs.Info("[Register] 验证码已保存: phone=%s (Mock Success)", maskPhone(req.PhoneNumber))

	c.Success(dto.RegisterResp{
		VerificationID: smsCode.ID,
		ExpiresIn:      300, // 5 分钟
		Message:        fmt.Sprintf("验证码已发送 (开发环境验证码：%s)", code),
	})
}

// VerifySMS 验证口算答案并完成注册
// @Title 验证并完成注册
// @Description 校验 math_token 与口算答案，通过则创建用户并返回 token
// @Param body body dto.VerifySMSReq true "请求参数"
// @Success 200 {object} dto.VerifySMSResp "注册成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 2101 {object} map[string]interface{} "口算答案错误或 token 无效"
// @Failure 2003 {object} map[string]interface{} "手机号已被注册"
// @Failure 2703 {object} map[string]interface{} "密码强度不足"
// @Failure 2704 {object} map[string]interface{} "未提供密码（reject_register_without_password 开启时）"
// @Failure 2305 {object} map[string]interface{} "未传 device_id（require_device_id 开启时）"
// @router /api/v1/auth/verify-sms [post]
func (c *AuthController) VerifySMS() {
	var req dto.VerifySMSReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}
	req.PhoneNumber = stripAllWhitespaces(req.PhoneNumber)
	normalizedPhone, err := utils.NormalizeInternationalPhone(req.PhoneNumber)
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "手机号格式错误（需8-15位数字）")
		return
	}
	req.PhoneNumber = normalizedPhone

	if !c.checkDeviceInfo(&req.DeviceInfoReq) {
		return
	}

	if !allowAuthByPhone(req.PhoneNumber, c.Ctx.Input.IP()) {
		c.Error(conf.SMS_SEND_TOO_FREQUENT, "操作过于频繁，请稍后再试")
		return
	}

	if err := utils.VerifyMathAnswer(req.MathToken, req.PhoneNumber, req.Answer); err != nil {
		if errors.Is(err, utils.ErrMathAnswerWrong) {
			c.Error(conf.SMS_CODE_INVALID, "答案错误")
		} else {
			c.Error(conf.SMS_CODE_INVALID, "验证已过期或无效，请重新获取题目")
		}
		return
	}

	req.Username = stripAllWhitespaces(req.Username)
	if req.Username == "" {
		c.Error(conf.PARAMS_ERROR, "用户名不能为空")
		return
	}
	if len([]rune(req.Username)) < 6 {
		c.Error(conf.PARAMS_ERROR, "用户名长度必须大于等于6位")
		return
	}

	// 密码校验（口算题与用户名校验通过之后）。
	// 只回错误码不带自定义 msg，由 BaseController 走 i18n 翻译；
	// ValidatePassword 返回的是中文 error，透传会让英文客户端收到中文文案。
	withPassword := req.Password != ""
	if !withPassword {
		// 过渡期开关：后端必须先于新版客户端上线（否则新版 App 传的 password 会被老后端
		// 静默忽略，用户以为设了密码其实没有），而后端上线后老客户端注册不带 password。
		// 开关为 false 时放行，创建无密码账号（客户端后续读到 has_password=false 会弹强制设置密码页）；
		// 老用户设置率达标后改为 true，恢复"不再产生新的无密码账号"的目标状态。
		if web.AppConfig.DefaultBool("reject_register_without_password", false) {
			c.Error(conf.PASSWORD_REQUIRED)
			return
		}
	} else if err := utils.ValidatePassword(req.Password, req.PhoneNumber); err != nil {
		c.Error(conf.PASSWORD_WEAK)
		return
	}

	// 使用 Model 方法检查手机号是否已注册
	_, err = auth.GetUserByPhoneNumber(req.PhoneNumber)
	if err == nil {
		c.Error(conf.PHONE_ALREADY_EXISTS)
		return
	}

	// 使用 Model 方法检查用户名是否已占用
	_, err = auth.GetUserByUsername(req.Username)
	if err == nil {
		c.Error(conf.USERNAME_TAKEN)
		return
	}

	// 使用 Model 方法创建用户
	var user *auth.User
	if withPassword {
		// bcrypt 必须放在"手机号/用户名是否已占用"检查之后：它每次约 50ms CPU，
		// 而 math_token 是无状态 JWT、不绑手机号、有效期内可反复复用，限流又只按手机号分桶（换号即换桶），
		// 放在前面等于给了攻击者一个可稳定利用的 CPU 放大器（重复请求已注册手机号即可）。
		// 位置换到这里对外行为不变：ValidatePassword 仍在原位（决定错误返回优先级），
		// 且它已挡掉 >72 字节，HashPassword 的失败分支实际不可达。
		passwordHash, hashErr := utils.HashPassword(req.Password)
		if hashErr != nil {
			// 注意：此处不得打印 req / req.Password，避免明文密码进日志
			// 只回错误码不带自定义 msg，与其它密码类错误一致，由 i18n 按客户端语言出文案
			logs.Error("[VerifySMS] 密码加密失败: %v", hashErr)
			c.Error(conf.SERVER_ERROR)
			return
		}
		user, err = auth.CreateUser(req.PhoneNumber, req.Username, passwordHash)
	} else {
		// 过渡期分支：开关关闭时放行的老客户端，创建无密码账号
		logs.Info("[VerifySMS] 老客户端无密码注册（过渡期放行）: phone=%s", maskPhone(req.PhoneNumber))
		user, err = auth.CreateLegacyUserWithoutPassword(req.PhoneNumber, req.Username)
	}
	if err != nil {
		// 并发场景下，依赖数据库唯一约束兜底
		if auth.IsDuplicatePhoneError(err) {
			c.Error(conf.PHONE_ALREADY_EXISTS)
			return
		}
		if auth.IsDuplicateUsernameError(err) {
			c.Error(conf.USERNAME_TAKEN)
			return
		}
		logs.Error("[VerifySMS] Failed to create user: %v", err)
		c.Error(conf.SERVER_ERROR, "创建用户失败")
		return
	}

	// 设置首次登录时间
	now := time.Now()
	user.LastLoginAt = &now
	if _, err := orm.NewOrm().Update(user, "LastLoginAt"); err != nil {
		logs.Warn("[VerifySMS] 更新最后登录时间失败: %v", err)
	}

	// 写设备行并生成 token（新用户 token_version 恒为 0）
	session, err := openLoginSession(user, req.DeviceInfoReq)
	if err != nil {
		logs.Error("[VerifySMS] 创建登录会话失败: userID=%d error=%v", user.ID, err)
		c.Error(conf.SERVER_ERROR, "账号已创建，请直接登录")
		return
	}

	c.Success(dto.VerifySMSResp{
		UserID:       user.ID,
		Token:        session.Token,
		RefreshToken: session.RefreshToken,
		DeviceID:     session.DeviceID,
		AuthState:    session.AuthState,
		ExpiresIn:    utils.AccessTokenExpiresInSeconds(),
		// 如实反映：过渡期无密码注册的账号必须返回 false，客户端据此弹强制设置密码页
		HasPassword: withPassword,
	})
}

// Login 用户登录（口算答案 + math_token）
// @Title 用户登录
// @Description 用户通过手机号与口算答案登录
// @Param body body dto.LoginReq true "请求参数"
// @Success 200 {object} dto.LoginResp "登录成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 2101 {object} map[string]interface{} "口算答案错误或 token 无效"
// @Failure 2701 {object} map[string]interface{} "账号未设置密码（开关开启时）"
// @Failure 2702 {object} map[string]interface{} "手机号或密码错误（含未注册、未提供密码、密码错误，三者不可区分）"
// @Failure 2305 {object} map[string]interface{} "未传 device_id（require_device_id 开启时）"
// @router /api/v1/auth/login [post]
func (c *AuthController) Login() {
	var req dto.LoginReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}
	req.PhoneNumber = stripAllWhitespaces(req.PhoneNumber)
	normalizedPhone, err := utils.NormalizeInternationalPhone(req.PhoneNumber)
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "手机号格式错误（需8-15位数字）")
		return
	}
	req.PhoneNumber = normalizedPhone

	if !c.checkDeviceInfo(&req.DeviceInfoReq) {
		return
	}

	if !allowAuthByPhone(req.PhoneNumber, c.Ctx.Input.IP()) {
		c.Error(conf.SMS_SEND_TOO_FREQUENT, "操作过于频繁，请稍后再试")
		return
	}

	// IP 维度兜底限流。手机号桶（上一段）换个号就是新桶，而 math_token 是无状态 JWT、
	// 不绑手机号、5 分钟内可反复复用：攻击者取一次口算题后轮换伪造手机号，
	// 就能让每个请求都跑一次 bcrypt（约 50ms CPU，见下方"用户不存在"分支的时序补齐），
	// 约 20-30 req/s 即可打满一台小 VPS。
	// ⚠️ 必须放在"用户是否存在"分支之前、对所有请求一视同仁：
	// 若只对"用户不存在"限流，限流的触发时机本身就成了新的枚举侧信道，防枚举等于白做。
	if !allowAuthByIP(c.Ctx.Input.IP()) {
		c.Error(conf.SMS_SEND_TOO_FREQUENT, "操作过于频繁，请稍后再试")
		return
	}

	if err := utils.VerifyMathAnswer(req.MathToken, req.PhoneNumber, req.Answer); err != nil {
		if errors.Is(err, utils.ErrMathAnswerWrong) {
			c.Error(conf.SMS_CODE_INVALID, "答案错误")
		} else {
			c.Error(conf.SMS_CODE_INVALID, "验证已过期或无效，请重新获取题目")
		}
		return
	}

	user, err := auth.GetUserByPhoneNumber(req.PhoneNumber)
	if err == orm.ErrNoRows {
		// ⚠️ 这一行不是无用代码，删除会重新引入手机号枚举漏洞，请勿"顺手清理"。
		// 用户存在且已设密码时下方会跑一次 bcrypt（cost=10，约 50ms）；用户不存在时若直接返回，
		// 两者的响应耗时差远大于网络抖动，攻击者远程即可稳定判断某手机号是否已注册。
		// 这里对一个假 hash 跑一次同 cost 的 bcrypt，把耗时补齐。
		_ = utils.VerifyPassword(dummyPasswordHash, req.Password)
		// 与密码错误返回完全相同的错误码和文案（都不带自定义 msg），
		// 避免通过响应差异枚举出哪些手机号已注册
		c.Error(conf.PASSWORD_INCORRECT)
		return
	}
	if err != nil {
		logs.Error("[Login] Failed to get user: %v", err)
		c.Error(conf.SERVER_ERROR)
		return
	}

	// 密码校验。password_hash 为空表示老用户尚未设置密码。
	// 判断一律用 Go 侧 user.PasswordHash == ""，历史行里该列可能是 NULL 也可能是 ''。
	if user.PasswordHash == "" {
		// 过渡期开关：为 false 时放行老用户（此时请求里带的 password 无从比对，直接忽略），
		// 客户端会读到 has_password=false 并弹出强制设置密码页。
		// 老用户设置率达标后把配置改为 true，开始拒绝无密码账号登录。
		if web.AppConfig.DefaultBool("reject_login_without_password", false) {
			c.Error(conf.PASSWORD_NOT_SET)
			return
		}
		logs.Info("[Login] 老用户无密码登录（过渡期放行）: userID=%d", user.ID)
	} else {
		// 请求未带 password 时不单独返回 PASSWORD_REQUIRED(2704)：那会让登录接口出现三种可区分的结果
		// （2702=手机号未注册 / 2704=已注册且已设密码 / 200=已注册但未设密码），
		// 攻击者只要发一个 password:"" 就能据此枚举出哪些手机号已注册。
		// 因此空密码不做前置判断，直接交给 VerifyPassword（bcrypt 对空串同样跑满 cost，
		// 且注册/改密都经 ValidatePassword 强制 >=8 位，不存在能被空串匹配上的 hash），
		// 与"用户不存在"、"密码错误"三者返回完全一致的 PASSWORD_INCORRECT。
		// 2704 只保留给注册端（VerifySMS）使用。
		// 客户端不受影响：登录成功的响应里已带 has_password，无需靠 2704 判断是否已设密码。
		if !utils.VerifyPassword(user.PasswordHash, req.Password) {
			logs.Warn("[Login] 密码错误: phone=%s", maskPhone(req.PhoneNumber))
			c.Error(conf.PASSWORD_INCORRECT)
			return
		}
	}

	// 更新最后登录时间
	now := time.Now()
	user.LastLoginAt = &now
	if _, err := orm.NewOrm().Update(user, "LastLoginAt"); err != nil {
		logs.Warn("[Login] 更新最后登录时间失败: %v", err)
	}

	// 写设备行、判断授权状态并生成 token
	session, err := openLoginSession(user, req.DeviceInfoReq)
	if err != nil {
		logs.Error("[Login] 创建登录会话失败: userID=%d error=%v", user.ID, err)
		c.Error(conf.SERVER_ERROR)
		return
	}

	c.Success(dto.LoginResp{
		UserID:       user.ID,
		Token:        session.Token,
		RefreshToken: session.RefreshToken,
		DeviceID:     session.DeviceID,
		AuthState:    session.AuthState,
		ExpiresIn:    utils.AccessTokenExpiresInSeconds(),
		HasPassword:  user.PasswordHash != "",
	})
}

// RefreshToken 刷新访问 token
// @Title 刷新 Token
// @Description 使用 refresh_token 换取新的 access token
// @Param body body dto.RefreshTokenReq true "请求参数"
// @Success 200 {object} dto.RefreshTokenResp "刷新成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 2201 {object} map[string]interface{} "refresh token 无效或过期"
// @Failure 2206 {object} map[string]interface{} "这台桌面设备已被移除"
// @Failure 2305 {object} map[string]interface{} "token 没有设备号（require_device_id 开启时）"
// @router /api/v1/auth/refresh-token [post]
func (c *AuthController) RefreshToken() {
	var req dto.RefreshTokenReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}
	req.RefreshToken = strings.TrimSpace(req.RefreshToken)
	if req.RefreshToken == "" {
		c.Error(conf.PARAMS_ERROR, "refresh_token 不能为空")
		return
	}

	claims, err := utils.ParseToken(req.RefreshToken)
	if err != nil {
		c.Error(conf.TOKEN_INVALID, "refresh token 无效或已过期")
		return
	}

	// 登出黑名单校验。本端点在 conf.NonLoginPathsBackend 白名单里，
	// BaseController.Prepare() 直接 return，不会走 ValidateTokenFully，所以必须在这里单独查一次。
	// 漏掉的话登出功能实质失效，有两层后果：
	//   1. 登出后旧 refresh token（TTL 180 天）仍能换出全新 access token；
	//   2. 更直接的绕过——被拉黑的 access token 本身也能 POST 到本端点（两者签名/结构一致），
	//      换出一个全新的、不在黑名单里的 access token。
	if utils.IsTokenBlacklisted(req.RefreshToken) {
		logs.Warn("[RefreshToken] token 已登出（黑名单）: userID=%d", claims.UserID)
		c.Error(conf.TOKEN_INVALID, "登录已失效，请重新登录")
		return
	}

	// 用户存在性兜底校验
	user, err := auth.GetUserByID(claims.UserID)
	if err != nil || user == nil {
		c.Error(conf.USER_NOT_EXIST, "用户不存在")
		return
	}

	// refresh-token 在免登录白名单里，不走 BaseController.Prepare() 的 token_version 校验，
	// 必须在此单独比对，否则改密码后旧 refresh token 仍能换出新 access token。
	if claims.TokenVersion != user.TokenVersion {
		logs.Warn("[RefreshToken] refresh token 已失效（密码已修改）: userID=%d", claims.UserID)
		c.rejectRefresh(claims)
		return
	}

	// 同样因为不走 Prepare()，设备会话和 require_device_id 也要在这里查，
	// 否则被移除的设备能靠 refresh token 一直续期。
	if err := validateDeviceSession(claims); err != nil {
		logs.Warn("[RefreshToken] %v", err)
		c.rejectRefresh(claims)
		return
	}
	if err := CheckDeviceIDRequired(claims, c.Ctx.Request.URL.Path); err != nil {
		c.Error(conf.CLIENT_UPGRADE_REQUIRED)
		return
	}

	// dv、st 必须从旧 token 原样复制，不能查库取新值：
	// 取新值会让被移除的设备靠刷新复活，漏掉 st 会把待授权变成正式。
	token, err := utils.GenerateToken(utils.TokenParams{
		UserID:        claims.UserID,
		DeviceID:      claims.DeviceID,
		TokenVersion:  user.TokenVersion,
		DeviceVersion: claims.DeviceVersion,
		State:         claims.State,
	})
	if err != nil {
		logs.Error("[RefreshToken] 生成 token 失败: %v", err)
		c.Error(conf.SERVER_ERROR, "刷新 token 失败")
		return
	}

	c.Success(dto.RefreshTokenResp{
		Token:     token,
		ExpiresIn: utils.AccessTokenExpiresInSeconds(),
	})
}

// rejectRefresh 拒绝续期。桌面设备被移除时单独给一个错误码，客户端据此清掉本机密钥。
// 手机一律返回 TOKEN_INVALID：装出去的旧版不认识新错误码，会当成暂时无法续期而不退出。
func (c *AuthController) rejectRefresh(claims *utils.Claims) {
	if !claims.IsLegacyDevice() {
		removed, err := auth.IsDesktopDeviceRemoved(claims.UserID, claims.DeviceID, claims.DeviceVersion)
		if err != nil {
			logs.Warn("[RefreshToken] 查询设备是否被移除失败: userID=%d error=%v", claims.UserID, err)
		} else if removed {
			c.Error(conf.DEVICE_REMOVED)
			return
		}
	}
	c.Error(conf.TOKEN_INVALID, "登录已失效，请重新登录")
}

// Logout 登出：作废本次登录的 access token 和 refresh token，让它们立即失效。
//
// 两个 token 都要作废，缺一个登出就等于没做：二者签名方式和 Claims 结构完全一致，
// refresh token 本身就能当 Bearer token 直接鉴权，还能走 /auth/refresh-token
// 换出全新的 access token，而它的有效期是 180 天（access 只有 30 天）。
//
// 作废粒度是"token 串"，所以只踢掉发起登出的这台设备：该用户其他设备手上是另一对
// token 串，不受影响。刻意不走 users.token_version 自增那条路——那会把该用户
// 所有设备一起踢下线，不是登出该有的语义。
//
// 本端点在 conf.NonLoginPathsBackend 白名单里，不经 BaseController.Prepare() 鉴权：
//  1. access token 已过期（30 天）而 refresh token 仍有效（180 天）时也要能登出——
//     这恰恰是最该堵的场景，此时 refresh token 是唯一还活着的凭据；
//  2. 重复调用要幂等：第一次登出后 token 已在黑名单里，再经 Prepare() 会被判 2201；
//  3. 客户端拿到 2201 会触发拦截器的"自动续期 + 跳登录页"，和调用方自己的登出清理撞车。
//
// 不鉴权不会放大权限：能作废的只有请求方自己带上来、且签名校验通过的 token，
// 而持有 token 本来就等于能用它鉴权，把它作废只会收紧权限。
//
// 恒返回成功（best-effort）：客户端那边本地凭据无论如何都要清掉，接口报错也换不回来，
// 返回失败只会让用户卡在登出页。Redis 故障等真实降级在服务端打 Error 日志。
// @Title 登出
// @Description 登出并作废本设备的 access / refresh token（best-effort，恒返回成功）
// @Param body body dto.LogoutReq false "请求参数（老客户端可不带）"
// @Success 200 {object} map[string]interface{} "已登出"
// @router /api/v1/auth/logout [post]
func (c *AuthController) Logout() {
	// 老客户端不带 body。空 body 直接喂给 ParseJson 会报 unexpected end of JSON input
	// 并打一条 error 日志，所以先判长度。解析失败也不能让登出失败，按"没带 refresh_token"处理。
	var req dto.LogoutReq
	if len(c.Ctx.Input.RequestBody) > 0 {
		if err := c.ParseJson(&req); err != nil {
			logs.Warn("[Logout] 请求体解析失败，按不带 refresh_token 处理")
		}
	}

	accessToken := strings.TrimPrefix(strings.TrimSpace(c.Ctx.Input.Header("Authorization")), "Bearer ")
	// 先算好要停用哪些设备：作废之后 token 进了黑名单，就认不出来了
	devices := logoutDevices(accessToken, req.RefreshToken)

	utils.RevokeSessionTokens(accessToken, req.RefreshToken)

	for _, d := range devices {
		deactivated, err := auth.DeactivateInstallDevice(d.UserID, d.DeviceID, d.DeviceVersion, req.ForgetIdentity)
		if err != nil {
			logs.Error("[Logout] 停用设备失败，该设备可能继续收到推送: userID=%d error=%v", d.UserID, err)
		}
		// WebSocket 只在握手时校验 token，要主动断开。没有停用说明设备已经重新登录，
		// 而断开是按设备号的，不能把新会话的连接断掉
		if !deactivated {
			continue
		}
		if _, err := disconnectDevice(d.UserID, d.DeviceID); err != nil {
			logs.Warn("[Logout] 断开连接失败: userID=%d error=%v", d.UserID, err)
		}
	}

	c.Success(map[string]interface{}{"message": "已登出"})
}

// logoutDevices 登出时要一并停用的设备，按请求带来的两个 token 判断（通常是同一台）。
// 待授权 token 和 default-device 的 token 不停用任何设备：客户端换到新 token 后会用旧的一对调登出，
// 停用的话刚建好的设备行就收不到推送了。
// 只认仍然有效的 token：迟到的重复登出不能停用重新登录后的设备。
func logoutDevices(tokens ...string) []*utils.Claims {
	var devices []*utils.Claims
	for _, token := range tokens {
		token = strings.TrimSpace(token)
		if token == "" {
			continue
		}
		claims, err := ValidateTokenFully(token)
		if err != nil || claims.IsPending() || claims.IsLegacyDevice() {
			continue
		}
		if !slices.ContainsFunc(devices, func(d *utils.Claims) bool {
			return d.UserID == claims.UserID && d.DeviceID == claims.DeviceID && d.DeviceVersion == claims.DeviceVersion
		}) {
			devices = append(devices, claims)
		}
	}
	return devices
}

// checkDeviceInfo 校验登录、注册请求里的设备信息。不通过时已写好错误响应，返回 false。
// 没传 device_id 视为旧版客户端，此时忽略另外两个字段。
func (c *AuthController) checkDeviceInfo(info *dto.DeviceInfoReq) bool {
	if info.DeviceID == "" {
		if requireDeviceID() {
			c.Error(conf.CLIENT_UPGRADE_REQUIRED)
			return false
		}
		return true
	}
	if !auth.IsValidInstallID(info.DeviceID) {
		c.Error(conf.PARAMS_ERROR, "设备号格式错误")
		return false
	}
	if !auth.IsValidInstallDeviceType(info.DeviceType) {
		c.Error(conf.PARAMS_ERROR, "设备类型错误")
		return false
	}
	return true
}

// loginSession 一次登录签发的凭据
type loginSession struct {
	Token        string
	RefreshToken string
	DeviceID     string
	AuthState    string
}

// openLoginSession 登录、注册通过校验后写设备行、判断授权状态并签发 token。
// info 必须先经 checkDeviceInfo 校验。
func openLoginSession(user *auth.User, info dto.DeviceInfoReq) (*loginSession, error) {
	params := utils.TokenParams{UserID: user.ID, DeviceID: utils.DefaultDeviceID, TokenVersion: user.TokenVersion}
	authState := dto.AuthStateFull

	if info.DeviceID != "" {
		device, err := auth.UpsertInstallDevice(user.ID, info.DeviceID, info.DeviceName, info.DeviceType)
		if err != nil {
			return nil, fmt.Errorf("写设备行: %w", err)
		}
		// 查询出错必须让登录失败，不能当成「没有公钥」，那会直接给出正式 token
		serverFP, err := key.GetActiveIdentityKeyFingerprint(user.ID, key.DefaultDeviceID)
		if err != nil {
			return nil, fmt.Errorf("查身份公钥指纹: %w", err)
		}
		params.DeviceID = info.DeviceID
		params.DeviceVersion = device.SessionVersion
		authState = decideAuthState(serverFP, device.IdentityFP)
		if authState == dto.AuthStatePending {
			params.State = utils.TokenStatePending
		}
	}
	return issueSession(params, authState)
}

// decideAuthState 带设备号登录时的授权状态。
// serverFP 是服务器当前身份公钥指纹（空表示账号还没有公钥），deviceFP 是设备行的 identity_fp。
func decideAuthState(serverFP, deviceFP string) string {
	if serverFP == "" || serverFP == deviceFP {
		return dto.AuthStateFull
	}
	return dto.AuthStatePending
}

func issueSession(params utils.TokenParams, authState string) (*loginSession, error) {
	token, err := utils.GenerateToken(params)
	if err != nil {
		return nil, fmt.Errorf("生成 token: %w", err)
	}
	refreshToken, err := utils.GenerateRefreshToken(params)
	if err != nil {
		return nil, fmt.Errorf("生成 refresh token: %w", err)
	}
	return &loginSession{Token: token, RefreshToken: refreshToken, DeviceID: params.DeviceID, AuthState: authState}, nil
}

// currentClaims 当前请求 access token 的声明，用于重签 token 时沿用 dv、st。
// 只在 Prepare 校验通过之后调用；解析不出来返回 nil。
func (c *BaseController) currentClaims() *utils.Claims {
	claims, err := utils.ParseToken(strings.TrimPrefix(c.Ctx.Input.Header("Authorization"), "Bearer "))
	if err != nil {
		return nil
	}
	return claims
}

// DeviceSession 旧版 token 换成带设备号的 token
// 不作废旧 token：客户端保存新 token 成功后自己用旧的一对调 /auth/logout，
// 响应丢失时旧 token 还能用，下次启动重试。可以重复调用。
// @Title 换设备号
// @Description 设备号为 default-device 的正式 token 调用，写设备行并签发带设备号的正式 token
// @Param body body dto.DeviceSessionReq true "请求参数，device_id 和 device_type 必填"
// @Success 200 {object} dto.DeviceSessionResp "新 token"
// @Failure 400 {object} map[string]interface{} "参数错误，或 token 已有设备号"
// @Failure 2201 {object} map[string]interface{} "token 已失效"
// @router /api/v1/auth/device-session [post]
func (c *AuthController) DeviceSession() {
	claims := c.currentClaims()
	if claims == nil {
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	}
	var req dto.DeviceSessionReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}
	if !claims.IsLegacyDevice() || claims.IsPending() {
		c.Error(conf.PARAMS_ERROR, "当前登录已有设备号")
		return
	}
	if req.DeviceID == "" {
		c.Error(conf.PARAMS_ERROR, "设备号不能为空")
		return
	}
	if !c.checkDeviceInfo(&req.DeviceInfoReq) {
		return
	}

	// 指纹要在 BindInstallDevice 之前查，它会在锁内确认这期间没有重置过身份
	identityFP, err := key.GetActiveIdentityKeyFingerprint(claims.UserID, key.DefaultDeviceID)
	if err != nil {
		logs.Error("[DeviceSession] 查身份公钥指纹失败: userID=%d error=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR)
		return
	}
	device, err := auth.BindInstallDevice(claims.UserID, claims.TokenVersion, req.DeviceID, req.DeviceName, req.DeviceType, identityFP)
	if errors.Is(err, auth.ErrTokenVersionChanged) {
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	}
	if err != nil {
		logs.Error("[DeviceSession] 写设备行失败: userID=%d error=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR)
		return
	}

	session, err := issueSession(utils.TokenParams{
		UserID:        claims.UserID,
		DeviceID:      req.DeviceID,
		TokenVersion:  claims.TokenVersion,
		DeviceVersion: device.SessionVersion,
	}, dto.AuthStateFull)
	if err != nil {
		logs.Error("[DeviceSession] %v: userID=%d", err, claims.UserID)
		c.Error(conf.SERVER_ERROR)
		return
	}
	logs.Info("[DeviceSession] 已换成带设备号的 token: userID=%d type=%s", claims.UserID, req.DeviceType)
	c.Success(dto.DeviceSessionResp{
		Token:        session.Token,
		RefreshToken: session.RefreshToken,
		ExpiresIn:    utils.AccessTokenExpiresInSeconds(),
		DeviceID:     session.DeviceID,
		AuthState:    session.AuthState,
	})
}

// SetPassword 设置或修改登录密码
// @Title 设置/修改密码
// @Description 账号未设密码时（老用户）凭 token 直接设置；已有密码时必须校验旧密码
// @Param body body dto.SetPasswordReq true "请求参数"
// @Success 200 {object} dto.SetPasswordResp "设置成功，返回新 token"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @Failure 2204 {object} map[string]interface{} "待授权设备不能修改已有的密码"
// @Failure 2702 {object} map[string]interface{} "当前密码错误"
// @Failure 2703 {object} map[string]interface{} "新密码强度不足"
// @Failure 2704 {object} map[string]interface{} "未提供密码"
// @router /api/v1/auth/password [post]
func (c *AuthController) SetPassword() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 后面重签 token 要沿用这个 token 的设备号、dv 和 st
	claims := c.currentClaims()
	if claims == nil {
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	}

	// ⚠️ 请求体含明文密码，本方法内禁止打印 req（含 jsonx.String(req) / %+v）
	var req dto.SetPasswordReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	user, err := auth.GetUserByID(userID)
	if err != nil {
		logs.Error("[SetPassword] 获取用户失败: userID=%d error=%v", userID, err)
		c.Error(conf.SERVER_ERROR, "获取用户信息失败")
		return
	}

	// 待授权设备只能给没有密码的账号设密码：重置身份和扫码授权都要密码，不放行的话这类账号重装后无路可走。
	if claims.IsPending() && user.PasswordHash != "" {
		c.Error(conf.DEVICE_NOT_AUTHORIZED)
		return
	}

	// 已有密码 → 必须校验旧密码；未设密码（老用户首次设置）→ 忽略 old_password，凭 token 直接设置。
	// 判断一律用 Go 侧 PasswordHash == ""，历史行里该列可能是 NULL 也可能是 ''。
	if user.PasswordHash != "" {
		if req.OldPassword == "" {
			c.Error(conf.PASSWORD_REQUIRED)
			return
		}
		if !utils.VerifyPassword(user.PasswordHash, req.OldPassword) {
			logs.Warn("[SetPassword] 当前密码错误: userID=%d", userID)
			c.Error(conf.PASSWORD_INCORRECT)
			return
		}
	}

	if req.NewPassword == "" {
		c.Error(conf.PASSWORD_REQUIRED)
		return
	}
	// 密码类错误只回错误码不带 msg，由 i18n 按客户端语言出文案
	// （ValidatePassword 的 error 是中文，透传会让英文客户端收到中文），
	// 具体不合规原因只记服务端日志，err 文案里不含密码本身。
	if err := utils.ValidatePassword(req.NewPassword, user.PhoneNumber); err != nil {
		logs.Warn("[SetPassword] 新密码不合规: userID=%d reason=%v", userID, err)
		c.Error(conf.PASSWORD_WEAK)
		return
	}

	newHash, err := utils.HashPassword(req.NewPassword)
	if err != nil {
		logs.Error("[SetPassword] 密码加密失败: userID=%d error=%v", userID, err)
		c.Error(conf.SERVER_ERROR, "设置密码失败")
		return
	}

	newTV, err := auth.SetUserPassword(userID, newHash)
	if err != nil {
		if errors.Is(err, auth.ErrTokenVersionCacheNotInvalidated) {
			// 密码与 token_version 已落库，仅缓存没删掉：旧 token 的作废会延迟最多一个缓存 TTL。
			// 此时不能当作失败——密码已经改了，回滚不了，且返回错误会让用户拿不到新 token。
			logs.Warn("[SetPassword] token_version 缓存未失效，旧 token 短时间内仍可能有效: userID=%d", userID)
		} else {
			logs.Error("[SetPassword] 写入密码失败: userID=%d error=%v", userID, err)
			c.Error(conf.SERVER_ERROR, "设置密码失败")
			return
		}
	}

	// WebSocket 只在握手时校验 token，已建立的长连接不会复检 token_version，
	// 因此必须主动断开，否则旧设备已经开着的连接仍能照常收发消息，"踢下线"只生效一半。
	// 断连是尽力而为：失败只打 warn，不能让已经改好密码的请求失败。
	if hub := websocket.GetHub(); hub != nil {
		if closed := hub.DisconnectUser(userID); closed > 0 {
			logs.Info("[SetPassword] 已断开旧 WebSocket 连接: userID=%d count=%d", userID, closed)
		}
	} else {
		logs.Warn("[SetPassword] WebSocket Hub 未初始化，跳过断开旧连接: userID=%d", userID)
	}

	// token_version 已自增，当前设备的 token 也一并失效了，必须签发并返回新 token
	session, err := issueSession(utils.TokenParams{
		UserID:        userID,
		DeviceID:      claims.DeviceID,
		TokenVersion:  newTV,
		DeviceVersion: claims.DeviceVersion,
		State:         claims.State,
	}, "")
	if err != nil {
		logs.Error("[SetPassword] %v: userID=%d", err, userID)
		c.Error(conf.SERVER_ERROR, "设置密码失败")
		return
	}

	logs.Info("[SetPassword] 密码设置成功: userID=%d tokenVersion=%d", userID, newTV)
	c.Success(dto.SetPasswordResp{
		Token:        session.Token,
		RefreshToken: session.RefreshToken,
		ExpiresIn:    utils.AccessTokenExpiresInSeconds(),
	})
}

// GetProfile 获取当前用户信息
// @Title 获取用户信息
// @Description 获取当前登录用户的个人信息
// @Success 200 {object} dto.UserProfileResp "用户信息"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/auth/profile [get]
func (c *AuthController) GetProfile() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	user, err := auth.GetUserByID(userID)
	if err != nil {
		logs.Error("[GetProfile] Failed to get user: %v", err)
		c.Error(conf.SERVER_ERROR, "获取用户信息失败")
		return
	}

	var lastLoginAt int64
	if user.LastLoginAt != nil {
		lastLoginAt = user.LastLoginAt.Unix()
	}

	c.Success(dto.UserProfileResp{
		UserID:              user.ID,
		Username:            user.Username,
		Nickname:            user.Nickname,
		EmojiStatus:         user.EmojiStatus,
		AvatarURL:           user.AvatarURL,
		PhoneNumber:         user.PhoneNumber,
		CreatedAt:           user.CreatedAt.Unix(),
		LastLoginAt:         lastLoginAt,
		VIP:                 user.VIP,
		SupportTotalAmount:  user.SupportTotalAmount,
		SupportLevel:        user.SupportLevel,
		NotificationPreview: user.NotificationPreview,
		HasPassword:         user.PasswordHash != "",
	})
}

// UpdateProfile 更新用户信息
// @Title 更新用户信息
// @Description 更新当前用户的个人信息（昵称、头像）
// @Param body body dto.UpdateProfileReq true "请求参数"
// @Success 200 {object} dto.UserProfileResp "更新后的用户信息"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/auth/profile [put]
func (c *AuthController) UpdateProfile() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	var req dto.UpdateProfileReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	user, err := auth.GetUserByID(userID)
	if err != nil {
		logs.Error("[UpdateProfile] Failed to get user: %v", err)
		c.Error(conf.SERVER_ERROR, "获取用户信息失败")
		return
	}

	// 更新字段
	fieldsToUpdate := []string{}

	if req.Nickname != nil {
		user.Nickname = *req.Nickname
		fieldsToUpdate = append(fieldsToUpdate, "Nickname")
	}

	if req.AvatarURL != nil {
		user.AvatarURL = *req.AvatarURL
		fieldsToUpdate = append(fieldsToUpdate, "AvatarURL")
	}

	if req.EmojiStatus != nil {
		user.EmojiStatus = *req.EmojiStatus
		fieldsToUpdate = append(fieldsToUpdate, "EmojiStatus")
	}

	if req.NotificationPreview != nil {
		user.NotificationPreview = *req.NotificationPreview
		fieldsToUpdate = append(fieldsToUpdate, "NotificationPreview")
	}

	if len(fieldsToUpdate) > 0 {
		err = auth.UpdateUser(user, fieldsToUpdate...)
		if err != nil {
			logs.Error("[UpdateProfile] Failed to update user: %v", err)
			c.Error(conf.SERVER_ERROR, "更新用户信息失败")
			return
		}
	}

	var lastLoginAt int64
	if user.LastLoginAt != nil {
		lastLoginAt = user.LastLoginAt.Unix()
	}

	c.Success(dto.UserProfileResp{
		UserID:              user.ID,
		Username:            user.Username,
		Nickname:            user.Nickname,
		EmojiStatus:         user.EmojiStatus,
		AvatarURL:           user.AvatarURL,
		PhoneNumber:         user.PhoneNumber,
		CreatedAt:           user.CreatedAt.Unix(),
		LastLoginAt:         lastLoginAt,
		VIP:                 user.VIP,
		SupportTotalAmount:  user.SupportTotalAmount,
		SupportLevel:        user.SupportLevel,
		NotificationPreview: user.NotificationPreview,
		HasPassword:         user.PasswordHash != "",
	})
}

// VerifyIOSSupportPurchase iOS 内购验单并累加赞助金额
// @Title iOS内购验单
// @Description 验证 App Store receipt 并累加用户赞助金额
// @Param body body dto.VerifyIOSSupportReq true "请求参数"
// @Success 200 {object} dto.VerifyIOSSupportResp "验单成功"
// @router /api/v1/auth/support/ios/verify [post]
func (c *AuthController) VerifyIOSSupportPurchase() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	var req dto.VerifyIOSSupportReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	if req.ProductID == "" || req.TransactionID == "" || req.ReceiptData == "" {
		c.Error(conf.PARAMS_ERROR, "缺少必要参数")
		return
	}
	logs.Info("[VerifyIOSSupportPurchase] req=%s", jsonx.String(req))
	logs.Info("[VerifyIOSSupportPurchase] start user=%d product=%s tx=%s receipt_len=%d", userID, req.ProductID, req.TransactionID, len(req.ReceiptData))

	if strings.Count(req.ReceiptData, ".") == 2 {
		logs.Warn("[VerifyIOSSupportPurchase] jws receipt detected, current endpoint expects base64 receipt")
		c.Error(conf.PARAMS_ERROR, "receipt_data 为 JWS 格式，请升级客户端上传 localVerificationData")
		return
	}
	trimmedReceipt := strings.TrimSpace(req.ReceiptData)
	if strings.HasPrefix(trimmedReceipt, "{") || strings.HasPrefix(trimmedReceipt, "[") {
		logs.Warn("[VerifyIOSSupportPurchase] json receipt detected, current endpoint expects base64 receipt")
		c.Error(conf.PARAMS_ERROR, "receipt_data 为 JSON 格式，请上传 App Store base64 收据")
		return
	}

	if _, err := base64.StdEncoding.DecodeString(req.ReceiptData); err != nil {
		c.Error(conf.PARAMS_ERROR, "receipt_data 格式错误")
		return
	}

	amount, ok := iosProductAmount(req.ProductID)
	if !ok {
		c.Error(conf.PARAMS_ERROR, "未知商品")
		return
	}

	verified, err := verifyAppleReceipt(req.ReceiptData)
	if err != nil {
		logs.Error("[VerifyIOSSupportPurchase] 验单失败: %v", err)
		c.Error(conf.SERVER_ERROR, "验单失败")
		return
	}
	if !verified {
		logs.Warn("[VerifyIOSSupportPurchase] receipt not verified user=%d product=%s tx=%s", userID, req.ProductID, req.TransactionID)
		c.Error(conf.PARAMS_ERROR, "验单未通过")
		return
	}

	user, created, err := auth.AddSupportByTransaction(
		userID,
		"ios",
		req.ProductID,
		req.TransactionID,
		amount,
		req.ReceiptData,
	)
	if err != nil {
		logs.Error("[VerifyIOSSupportPurchase] 写入赞助失败: %v", err)
		c.Error(conf.SERVER_ERROR, "写入赞助失败")
		return
	}

	if !created {
		logs.Info("[VerifyIOSSupportPurchase] transaction reused: %s", req.TransactionID)
	}
	logs.Info("[VerifyIOSSupportPurchase] success user=%d product=%s tx=%s amount=%.2f total=%.2f level=%d", userID, req.ProductID, req.TransactionID, amount, user.SupportTotalAmount, user.SupportLevel)

	c.Success(dto.VerifyIOSSupportResp{
		SupportTotalAmount: user.SupportTotalAmount,
		SupportLevel:       user.SupportLevel,
		Amount:             amount,
		TransactionID:      req.TransactionID,
	})
}

// UploadAvatar 上传头像文件
// @Title 上传头像
// @Description 上传头像并更新当前用户头像URL
// @Param avatar formData file true "头像文件"
// @Success 200 {object} map[string]interface{} "上传成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/auth/avatar [post]
func (c *AuthController) UploadAvatar() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	file, header, err := c.GetFile("avatar")
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "请上传头像文件")
		return
	}
	defer file.Close()

	const maxAvatarSize = 5 * 1024 * 1024 // 5MB
	if header.Size <= 0 {
		c.Error(conf.PARAMS_ERROR, "头像文件不能为空")
		return
	}
	if header.Size > maxAvatarSize {
		c.Error(conf.PARAMS_ERROR, "头像文件不能超过5MB")
		return
	}

	ext := strings.ToLower(filepath.Ext(header.Filename))
	switch ext {
	case ".jpg", ".jpeg", ".png", ".webp":
	default:
		c.Error(conf.PARAMS_ERROR, "仅支持 jpg/jpeg/png/webp 格式")
		return
	}

	if err := os.MkdirAll("uploads/avatars", 0755); err != nil {
		logs.Error("[UploadAvatar] 创建目录失败: %v", err)
		c.Error(conf.SERVER_ERROR, "创建上传目录失败")
		return
	}

	randomBytes := make([]byte, 8)
	if _, err := rand.Read(randomBytes); err != nil {
		logs.Error("[UploadAvatar] 生成随机文件名失败: %v", err)
		c.Error(conf.SERVER_ERROR, "生成文件名失败")
		return
	}

	filename := fmt.Sprintf("%d_%d_%s%s", userID, time.Now().Unix(), hex.EncodeToString(randomBytes), ext)
	savePath := filepath.Join("uploads", "avatars", filename)

	dst, err := os.Create(savePath)
	if err != nil {
		logs.Error("[UploadAvatar] 创建文件失败: %v", err)
		c.Error(conf.SERVER_ERROR, "保存头像失败")
		return
	}
	defer dst.Close()

	if _, err := io.Copy(dst, file); err != nil {
		logs.Error("[UploadAvatar] 写入文件失败: %v", err)
		c.Error(conf.SERVER_ERROR, "写入头像失败")
		return
	}

	user, err := auth.GetUserByID(userID)
	if err != nil {
		logs.Error("[UploadAvatar] 获取用户失败: %v", err)
		c.Error(conf.SERVER_ERROR, "获取用户失败")
		return
	}

	scheme := "http"
	if c.Ctx.Request.TLS != nil || strings.EqualFold(c.Ctx.Input.Header("X-Forwarded-Proto"), "https") {
		scheme = "https"
	}

	avatarPath := "/uploads/avatars/" + filename
	avatarURL := fmt.Sprintf("%s://%s%s", scheme, c.Ctx.Request.Host, avatarPath)

	user.AvatarURL = avatarURL
	if err := auth.UpdateUser(user, "AvatarURL"); err != nil {
		logs.Error("[UploadAvatar] 更新用户头像失败: %v", err)
		c.Error(conf.SERVER_ERROR, "更新头像失败")
		return
	}

	c.Success(map[string]interface{}{
		"avatar_url": avatarURL,
	})
}

// DeleteAccount 删除账号
// @Title 删除账号
// @Description 软删除当前用户账号，匿名化个人数据
// @Param body body dto.DeleteAccountReq true "请求参数"
// @Success 200 {object} map[string]interface{} "删除成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/auth/account [delete]
func (c *AuthController) DeleteAccount() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	var req dto.DeleteAccountReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	// 确认删除
	if req.Confirmation != "DELETE" {
		c.Error(conf.PARAMS_ERROR, "请输入 DELETE 确认删除账号")
		return
	}

	// 执行软删除
	if err := auth.SoftDeleteUser(userID); err != nil {
		logs.Error("[DeleteAccount] Failed to delete account for user %d: %v", userID, err)
		c.Error(conf.SERVER_ERROR, "删除账号失败")
		return
	}

	// token 已随注销作废，但已建立的 WebSocket 不会复检，必须主动断开，原因见 SetPassword
	if hub := websocket.GetHub(); hub != nil {
		hub.DisconnectUser(userID)
	} else {
		logs.Warn("[DeleteAccount] WebSocket Hub 未初始化，跳过断开旧连接: userID=%d", userID)
	}

	logs.Info("[DeleteAccount] User %d account deleted successfully", userID)
	c.Success(map[string]interface{}{
		"message": "账号已删除",
	})
}

// generateSMSCode 生成6位数字验证码
func generateSMSCode() string {
	mrand.Seed(time.Now().UnixNano())
	code := mrand.Intn(900000) + 100000
	return fmt.Sprintf("%06d", code)
}

func iosProductAmount(productID string) (float64, bool) {
	productMap := map[string]float64{
		"com.battalk.support.vip.1":    1,
		"com.battalk.support.vip.5":    5,
		"com.battalk.support.vip.10":   10,
		"com.battalk.support.vip.50":   50,
		"com.battalk.support.vip.100":  100,
		"com.battalk.support.vip.300":  300,
		"com.battalk.support.vip.500":  500,
		"com.battalk.support.vip.1000": 1000,
	}
	amount, ok := productMap[productID]
	return amount, ok
}

func verifyAppleReceipt(receiptData string) (bool, error) {
	start := time.Now()
	sharedSecret := web.AppConfig.DefaultString("ios_iap_shared_secret", "")
	if strings.TrimSpace(sharedSecret) == "" {
		return false, fmt.Errorf("ios_iap_shared_secret is empty")
	}
	payload := map[string]interface{}{
		"receipt-data":             receiptData,
		"password":                 sharedSecret,
		"exclude-old-transactions": true,
	}

	verify := func(url string) (int, error) {
		stepStart := time.Now()
		body, _ := json.Marshal(payload)
		req, err := http.NewRequest(http.MethodPost, url, bytes.NewReader(body))
		if err != nil {
			return -1, err
		}
		req.Header.Set("Content-Type", "application/json")

		client := &http.Client{Timeout: 12 * time.Second}
		resp, err := client.Do(req)
		if err != nil {
			return -1, err
		}
		defer resp.Body.Close()

		var result struct {
			Status int `json:"status"`
		}
		if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
			return -1, err
		}
		logs.Info("[verifyAppleReceipt] url=%s status=%d elapsed_ms=%d", url, result.Status, time.Since(stepStart).Milliseconds())
		return result.Status, nil
	}

	// 先验证生产环境
	status, err := verify("https://buy.itunes.apple.com/verifyReceipt")
	if err != nil {
		return false, err
	}

	// 21007 = 沙盒凭证，回退到沙盒验证
	if status == 21007 {
		logs.Info("[verifyAppleReceipt] got 21007, fallback sandbox")
		status, err = verify("https://sandbox.itunes.apple.com/verifyReceipt")
		if err != nil {
			return false, err
		}
	}
	logs.Info("[verifyAppleReceipt] final_status=%d total_elapsed_ms=%d", status, time.Since(start).Milliseconds())
	return status == 0, nil
}
