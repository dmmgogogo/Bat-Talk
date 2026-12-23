package admin

import (
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"secure-chat/conf"
	"secure-chat/controllers/api"
	"secure-chat/dto"
	"secure-chat/models/admin"
	"secure-chat/services/websocket"
)

const auditPageSize = 50

// SystemController 概况、升级设置和操作记录
type SystemController struct {
	SessionController
}

// Overview 概况，只有数量
// @Title 概况
// @Success 200 {object} dto.AdminOverviewResp
// @router /admin/api/overview [get]
func (c *SystemController) Overview() {
	now := time.Now()
	dayStart := time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, now.Location())
	counts, err := admin.CountSince(dayStart)
	if err != nil {
		c.serverError("统计概况失败", err)
	}
	resp := dto.AdminOverviewResp{
		TotalUsers: counts.Users, MessagesToday: counts.Messages, CallsToday: counts.Calls, DayStart: dayStart.Unix(),
	}
	if hub := websocket.GetHub(); hub != nil {
		resp.OnlineUsers = hub.OnlineUserCount()
	}
	c.Success(resp)
}

// GetUpgrade 当前生效的升级设置
// @Title 读取升级设置
// @Success 200 {object} dto.AdminUpgradeResp
// @router /admin/api/upgrade [get]
func (c *SystemController) GetUpgrade() {
	upgrade, fromDB := api.CurrentUpgrade()
	c.Success(dto.AdminUpgradeResp{UpgradeSettings: upgrade, FromDB: fromDB})
}

// SaveUpgrade 保存升级设置，立即生效
// @Title 保存升级设置
// @Param body body dto.UpgradeSettings true "全部字段"
// @router /admin/api/upgrade [post]
func (c *SystemController) SaveUpgrade() {
	var req dto.UpgradeSettings
	if err := c.ParseJson(&req); err != nil {
		c.Fail(http.StatusBadRequest, conf.PARAMS_ERROR, "参数格式不正确")
	}
	if msg := normalizeUpgrade(&req); msg != "" {
		c.Fail(http.StatusBadRequest, conf.PARAMS_ERROR, msg)
	}
	err := admin.SaveUpgradeSettings(req, c.IP, func() dto.UpgradeSettings {
		current, _ := api.CurrentUpgrade()
		return current
	})
	if err != nil {
		c.serverError("保存升级设置失败", err)
	}
	c.Success(dto.AdminUpgradeResp{UpgradeSettings: req, FromDB: true})
}

// versionPattern 主.次.修订+构建号，构建号可省略；位数上限防止客户端解析溢出
var versionPattern = regexp.MustCompile(`^\d{1,5}\.\d{1,5}\.\d{1,5}(\+\d{1,9})?$`)

// normalizeUpgrade 去掉首尾空白并校验，返回空串表示通过
func normalizeUpgrade(s *dto.UpgradeSettings) string {
	versions := []struct {
		name string
		v    *string
	}{{"iPhone", &s.MinIOSVersion}, {"安卓", &s.MinAndroidVersion}, {"Mac", &s.MinMacOSVersion}}
	hasVersion := false
	for _, f := range versions {
		*f.v = strings.TrimSpace(*f.v)
		if *f.v != "" && !versionPattern.MatchString(*f.v) {
			return f.name + "最低版本格式不正确，应为 1.10.0+20 这样"
		}
		hasVersion = hasVersion || *f.v != ""
	}
	if s.Force && !hasVersion {
		return "打开强制升级时至少要填一个最低版本"
	}
	links := []struct {
		name string
		v    *string
	}{{"iPhone", &s.AppStoreURL}, {"安卓", &s.PlayStoreURL}}
	for _, f := range links {
		*f.v = strings.TrimSpace(*f.v)
		if *f.v != "" && !isHTTPSURL(*f.v) {
			return f.name + "下载链接不正确，只能用 https:// 开头的网址"
		}
	}
	s.Message = strings.TrimSpace(s.Message)
	if utf8.RuneCountInString(s.Message) > 500 {
		return "提示文字不能超过 500 个字"
	}
	if strings.ContainsFunc(s.Message, func(r rune) bool { return unicode.IsControl(r) && r != '\n' }) {
		return "提示文字里有不支持的字符"
	}
	return ""
}

func isHTTPSURL(s string) bool {
	if len(s) > 500 || strings.ContainsFunc(s, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) }) {
		return false
	}
	u, err := url.Parse(s)
	return err == nil && u.Scheme == "https" && u.Hostname() != "" && u.User == nil
}

// AuditLogs 操作记录，按时间倒序
// @Title 操作记录
// @Param before_id query int false "上一页最后一条的编号"
// @Success 200 {object} dto.AdminAuditResp
// @router /admin/api/audit [get]
func (c *SystemController) AuditLogs() {
	beforeID, err := c.GetInt64("before_id", 0)
	if err != nil || beforeID < 0 {
		c.Fail(http.StatusBadRequest, conf.PARAMS_ERROR, "参数不正确")
	}
	rows, err := admin.ListAudit(beforeID, auditPageSize+1)
	if err != nil {
		c.serverError("读取操作记录失败", err)
	}
	resp := dto.AdminAuditResp{Logs: []dto.AdminAuditItem{}, HasMore: len(rows) > auditPageSize}
	for _, l := range rows[:min(len(rows), auditPageSize)] {
		resp.Logs = append(resp.Logs, dto.AdminAuditItem{
			ID: l.ID, Action: l.Action, IP: l.IP, Target: l.Target, Before: l.Before, After: l.After, CreatedAt: l.CreatedAt.Unix(),
		})
	}
	c.Success(resp)
}
