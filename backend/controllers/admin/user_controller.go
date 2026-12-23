package admin

import (
	"crypto/rand"
	"errors"
	"fmt"
	"math/big"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"secure-chat/conf"
	"secure-chat/controllers/api"
	"secure-chat/dto"
	"secure-chat/models/admin"
	"secure-chat/models/auth"
	"secure-chat/services/websocket"
	"secure-chat/utils"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

const (
	userPageSize = 50

	tempPasswordLen = 16
	// tempPasswordChars 去掉了容易看错的 0 O o 1 l I i，16 位约 93 比特
	tempPasswordChars = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz23456789"
)

// UserController 用户查询、封禁和重置密码
type UserController struct {
	SessionController
}

func unixOrZero(t *time.Time) int64 {
	if t == nil {
		return 0
	}
	return t.Unix()
}

// Search 按用户名或手机号查找，手机号打码
// @Title 查找用户
// @Param q query string true "用户名或带国家码的手机号，前缀匹配"
// @Success 200 {object} dto.AdminUserSearchResp
// @router /admin/api/users [get]
func (c *UserController) Search() {
	q := strings.TrimSpace(c.GetString("q"))
	if q == "" || utf8.RuneCountInString(q) > 50 {
		c.Fail(http.StatusBadRequest, conf.PARAMS_ERROR, "请输入用户名或手机号，最多 50 个字")
	}
	rows, err := admin.SearchUsers(q, userPageSize+1)
	if err != nil {
		c.serverError("查找用户失败", err)
	}
	resp := dto.AdminUserSearchResp{Users: []dto.AdminUserItem{}, HasMore: len(rows) > userPageSize}
	for _, u := range rows[:min(len(rows), userPageSize)] {
		resp.Users = append(resp.Users, dto.AdminUserItem{
			ID: u.ID, Username: u.Username, Phone: api.MaskPhone(u.PhoneNumber), CreatedAt: u.CreatedAt.Unix(),
			LastLoginAt: unixOrZero(u.LastLoginAt), DeviceCount: u.DeviceCount, HasPassword: u.HasPassword != 0,
			Banned: u.BannedAt != nil, MustChangePassword: u.MustChangePassword != 0,
		})
	}
	c.Success(resp)
}

// userID 路径里的用户编号
func (c *UserController) userID() int64 {
	id, err := strconv.ParseInt(c.Ctx.Input.Param(":id"), 10, 64)
	if err != nil || id <= 0 {
		c.Fail(http.StatusBadRequest, conf.PARAMS_ERROR, "用户编号不正确")
	}
	return id
}

func (c *UserController) userNotFound() {
	c.Fail(http.StatusNotFound, conf.USER_NOT_EXIST, "用户不存在或已注销")
}

// Detail 用户详情，手机号完整
// @Title 用户详情
// @Success 200 {object} dto.AdminUserDetail
// @router /admin/api/users/:id [get]
func (c *UserController) Detail() {
	id := c.userID()
	u, err := auth.GetUserByID(id)
	if err == orm.ErrNoRows || (err == nil && u.DeletedAt != nil) {
		c.userNotFound()
	}
	if err != nil {
		c.serverError("读取用户失败", err)
	}
	devices, err := admin.CountActiveDevices(id)
	if err != nil {
		c.serverError("统计设备失败", err)
	}
	c.Success(dto.AdminUserDetail{
		AdminUserItem: dto.AdminUserItem{
			ID: u.ID, Username: u.Username, Phone: u.PhoneNumber, CreatedAt: u.CreatedAt.Unix(),
			LastLoginAt: unixOrZero(u.LastLoginAt), DeviceCount: devices, HasPassword: u.PasswordHash != "",
			Banned: u.BannedAt != nil, MustChangePassword: u.MustChangePassword,
		},
		BannedAt: unixOrZero(u.BannedAt), PasswordSetAt: unixOrZero(u.PasswordSetAt),
		TempPasswordExpiresAt: unixOrZero(u.TempPasswordExpiresAt),
	})
}

// confirm 写操作的确认，needPassword 为真时还要校验管理员密码
func (c *UserController) confirm(id int64, needPassword bool) {
	// ⚠️ 请求体含明文密码，禁止打印
	var req dto.AdminConfirmReq
	if err := c.ParseJson(&req); err != nil || !req.Confirm {
		c.Fail(http.StatusBadRequest, conf.PARAMS_ERROR, "请先确认操作")
	}
	if !needPassword {
		return
	}
	if req.AdminPassword == "" {
		c.Fail(http.StatusBadRequest, conf.PARAMS_ERROR, "请输入管理员密码")
	}
	// 不能用 401：页面会当成会话过期而退出登录
	c.checkPassword(req.AdminPassword, admin.ActionConfirmFailed, fmt.Sprintf("user:%d", id), http.StatusForbidden)
}

func (c *UserController) handleWriteError(what string, err error) {
	switch {
	case err == nil:
	case errors.Is(err, auth.ErrUserUnavailable):
		c.userNotFound()
	case errors.Is(err, auth.ErrBanStateUnchanged):
		c.Fail(http.StatusConflict, conf.PARAMS_ERROR, "状态已经变化，请刷新后再看")
	default:
		c.serverError(what, err)
	}
}

func auditTarget(u *auth.User) string { return fmt.Sprintf("user:%d %s", u.ID, u.Username) }

// disconnect 长连接只在握手时校验 token，要主动断开
func disconnect(userID int64) {
	if hub := websocket.GetHub(); hub != nil {
		hub.DisconnectUser(userID, "")
	} else {
		logs.Warn("[Admin] WebSocket Hub 未初始化，跳过断开连接: userID=%d", userID)
	}
}

// Ban 封禁：所有登录失效、长连接断开、推送凭据清空
// @Title 封禁用户
// @Param body body dto.AdminConfirmReq true "confirm 为 true，并填管理员密码"
// @router /admin/api/users/:id/ban [post]
func (c *UserController) Ban() { c.setBanned(true, admin.ActionBanUser) }

// Unban 解封，用户要重新登录
// @Title 解封用户
// @Param body body dto.AdminConfirmReq true "confirm 为 true"
// @router /admin/api/users/:id/unban [post]
func (c *UserController) Unban() { c.setBanned(false, admin.ActionUnbanUser) }

func (c *UserController) setBanned(banned bool, action string) {
	id := c.userID()
	c.confirm(id, banned)
	err := auth.SetUserBanned(id, banned, func(tx orm.TxOrmer, before *auth.User) error {
		return admin.WriteAudit(tx, action, c.IP, auditTarget(before),
			map[string]bool{"banned": before.BannedAt != nil}, map[string]bool{"banned": banned})
	})
	c.handleWriteError("修改封禁状态失败", err)
	if banned {
		disconnect(id)
	}
	c.Success(nil)
}

// ResetPassword 生成一次性密码，明文只在这次响应里出现
// @Title 重置密码
// @Param body body dto.AdminConfirmReq true "confirm 为 true，并填管理员密码"
// @Success 200 {object} dto.AdminResetPasswordResp
// @router /admin/api/users/:id/reset-password [post]
func (c *UserController) ResetPassword() {
	id := c.userID()
	c.confirm(id, true)

	password, err := newTempPassword()
	if err != nil {
		c.serverError("生成一次性密码失败", err)
	}
	hash, err := utils.HashPassword(password)
	if err != nil {
		c.serverError("密码加密失败", err)
	}
	expiresAt := time.Now().Add(auth.TempPasswordTTL).Truncate(time.Second)
	err = auth.ResetUserPassword(id, hash, expiresAt, func(tx orm.TxOrmer, before *auth.User) error {
		return admin.WriteAudit(tx, admin.ActionResetPassword, c.IP, auditTarget(before),
			map[string]interface{}{"has_password": before.PasswordHash != "", "must_change_password": before.MustChangePassword},
			map[string]interface{}{"has_password": true, "must_change_password": true, "temp_password_expires_at": expiresAt.Unix()})
	})
	c.handleWriteError("重置密码失败", err)
	disconnect(id)
	c.Success(dto.AdminResetPasswordResp{TempPassword: password, ExpiresAt: expiresAt.Unix()})
}

// newTempPassword 随机一次性密码。太弱的（全是数字）重新生成，实际几乎不会发生
func newTempPassword() (string, error) {
	for {
		b := make([]byte, tempPasswordLen)
		for i := range b {
			n, err := rand.Int(rand.Reader, big.NewInt(int64(len(tempPasswordChars))))
			if err != nil {
				return "", err
			}
			b[i] = tempPasswordChars[n.Int64()]
		}
		if utils.ValidatePassword(string(b), "") == nil {
			return string(b), nil
		}
	}
}
