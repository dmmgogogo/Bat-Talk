// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/social"

	"github.com/beego/beego/v2/core/logs"
)

// ReportController 举报控制器
type ReportController struct {
	BaseController
}

// SubmitReport 提交举报
// @Title 提交举报
// @Description 举报用户或消息
// @Param body body dto.ReportUserReq true "请求参数"
// @Success 200 {object} map[string]interface{} "举报成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/reports/submit [post]
func (c *ReportController) SubmitReport() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	var req dto.ReportUserReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	// 不能举报自己
	if req.ReportedUserID == userID {
		c.Error(conf.PARAMS_ERROR, "不能举报自己")
		return
	}

	report, err := social.CreateReport(userID, req.ReportedUserID, req.MessageID, req.Reason, req.Description)
	if err != nil {
		logs.Error("[SubmitReport] Failed to create report: %v", err)
		c.Error(conf.SERVER_ERROR, "提交举报失败")
		return
	}

	c.Success(map[string]interface{}{
		"report_id": report.ID,
		"message":   "举报已提交，我们将在24小时内处理",
	})
}
