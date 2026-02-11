package api

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"io"
	mrand "math/rand"
	"os"
	"path/filepath"
	"strings"
	"time"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
	"secure-chat/utils"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

// AuthController 认证控制器
type AuthController struct {
	BaseController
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
	logs.Error("[SendSMS] SMS Code for %s (Type: %s): %s (Mock Success)", req.PhoneNumber, codeType, code)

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
	logs.Error("[Register] SMS Code for %s: %s (Mock Success)", req.PhoneNumber, code)

	c.Success(dto.RegisterResp{
		VerificationID: smsCode.ID,
		ExpiresIn:      300, // 5 分钟
		Message:        fmt.Sprintf("验证码已发送 (开发环境验证码：%s)", code),
	})
}

// VerifySMS 验证短信验证码（第二步：完成注册）
// @Title 验证短信验证码
// @Description 验证短信验证码并完成用户注册
// @Param body body dto.VerifySMSReq true "请求参数"
// @Success 200 {object} dto.VerifySMSResp "注册成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 2101 {object} map[string]interface{} "验证码无效"
// @Failure 2102 {object} map[string]interface{} "验证码已过期"
// @Failure 2003 {object} map[string]interface{} "手机号已被注册"
// @router /api/v1/auth/verify-sms [post]
func (c *AuthController) VerifySMS() {
	var req dto.VerifySMSReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	// 使用 Model 方法获取最新验证码
	smsCode, err := auth.GetLatestSMSCode(req.PhoneNumber, "register")
	if err == orm.ErrNoRows || smsCode.Code != req.Code {
		c.Error(conf.SMS_CODE_INVALID)
		return
	}

	if err != nil {
		logs.Error("[VerifySMS] Failed to get SMS code: %v", err)
		c.Error(conf.SMS_CODE_INVALID)
		return
	}

	// 检查验证码是否已使用
	if smsCode.IsUsed {
		c.Error(conf.SMS_CODE_USED)
		return
	}

	// 检查验证码是否过期
	logs.Error("[VerifySMS] DEBUG: Now=%v (%d), ExpiresAt=%v (%d), After=%v",
		time.Now(), time.Now().Unix(), smsCode.ExpiresAt, smsCode.ExpiresAt.Unix(), time.Now().After(smsCode.ExpiresAt))
	if time.Now().After(smsCode.ExpiresAt) {
		c.Error(conf.SMS_CODE_EXPIRED)
		return
	}

	req.Username = strings.TrimSpace(req.Username)
	if req.Username == "" {
		c.Error(conf.PARAMS_ERROR, "用户名不能为空")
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
	user, err := auth.CreateUser(req.PhoneNumber, req.Username)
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

	// 使用 Model 方法标记验证码为已使用
	if err := auth.MarkSMSCodeAsUsed(smsCode.ID); err != nil {
		logs.Error("[VerifySMS] Failed to mark SMS code as used: %v", err)
	}

	// 设置首次登录时间
	now := time.Now()
	user.LastLoginAt = &now
	if _, err := orm.NewOrm().Update(user, "LastLoginAt"); err != nil {
		logs.Warn("[VerifySMS] 更新最后登录时间失败: %v", err)
	}

	// 生成 token
	token, _ := utils.GenerateToken(user.ID, "default-device")
	refreshToken, _ := utils.GenerateRefreshToken(user.ID, "default-device")

	c.Success(dto.VerifySMSResp{
		UserID:       user.ID,
		Token:        token,
		RefreshToken: refreshToken,
		ExpiresIn:    86400, // 24 小时
	})
}

// Login 用户登录
// @Title 用户登录
// @Description 用户通过手机号和短信验证码登录
// @Param body body dto.LoginReq true "请求参数"
// @Success 200 {object} dto.LoginResp "登录成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 2001 {object} map[string]interface{} "用户不存在"
// @Failure 2101 {object} map[string]interface{} "验证码无效"
// @router /api/v1/auth/login [post]
func (c *AuthController) Login() {
	var req dto.LoginReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	// 使用 Model 方法检查用户是否存在
	user, err := auth.GetUserByPhoneNumber(req.PhoneNumber)
	if err == orm.ErrNoRows {
		// 用户不存在，发送验证码（允许注册）
		code := generateSMSCode()
		expiresAt := time.Now().Add(5 * time.Minute)

		auth.CreateSMSCode(req.PhoneNumber, code, "login", expiresAt)
		logs.Error("[Login] SMS Code for %s: %s", req.PhoneNumber, code)

		c.Error(conf.USER_NOT_EXIST, "已发送验证码，请先注册")
		return
	}

	if err != nil {
		logs.Error("[Login] Failed to get user: %v", err)
		c.Error(conf.SERVER_ERROR)
		return
	}

	// 验证验证码
	if req.Code != "" {
		// 使用 Model 方法获取验证码
		smsCode, err := auth.GetLatestSMSCode(req.PhoneNumber, "login")
		if err != nil || smsCode.Code != req.Code || time.Now().After(smsCode.ExpiresAt) {
			c.Error(conf.SMS_CODE_INVALID)
			return
		}

		// 标记验证码为已使用
		auth.MarkSMSCodeAsUsed(smsCode.ID)
	} else {
		// 未提供验证码，发送验证码
		code := generateSMSCode()
		expiresAt := time.Now().Add(5 * time.Minute)

		auth.CreateSMSCode(req.PhoneNumber, code, "login", expiresAt)
		logs.Error("[Login] SMS Code for %s: %s", req.PhoneNumber, code)

		c.Success(map[string]interface{}{
			"message": "验证码已发送",
		})
		return
	}

	// 更新最后登录时间
	now := time.Now()
	user.LastLoginAt = &now
	if _, err := orm.NewOrm().Update(user, "LastLoginAt"); err != nil {
		logs.Warn("[Login] 更新最后登录时间失败: %v", err)
	}

	// 生成 token
	token, _ := utils.GenerateToken(user.ID, "default-device")
	refreshToken, _ := utils.GenerateRefreshToken(user.ID, "default-device")

	c.Success(dto.LoginResp{
		UserID:       user.ID,
		Token:        token,
		RefreshToken: refreshToken,
		ExpiresIn:    86400, // 24 小时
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
		UserID:      user.ID,
		Username:    user.Username,
		Nickname:    user.Nickname,
		AvatarURL:   user.AvatarURL,
		PhoneNumber: user.PhoneNumber,
		CreatedAt:   user.CreatedAt.Unix(),
		LastLoginAt: lastLoginAt,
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
		UserID:      user.ID,
		Username:    user.Username,
		Nickname:    user.Nickname,
		AvatarURL:   user.AvatarURL,
		PhoneNumber: user.PhoneNumber,
		CreatedAt:   user.CreatedAt.Unix(),
		LastLoginAt: lastLoginAt,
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
