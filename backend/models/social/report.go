// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package social

import (
	"time"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

func init() {
	orm.RegisterModel(new(Report))
}

// ReportStatus 举报状态
type ReportStatus string

const (
	ReportPending  ReportStatus = "pending"  // 待处理
	ReportReviewed ReportStatus = "reviewed" // 已审核
	ReportResolved ReportStatus = "resolved" // 已解决
)

// Report 举报模型
type Report struct {
	ID             int64        `orm:"pk;auto;column(id)" json:"id"`
	ReporterID     int64        `orm:"column(reporter_id);index" json:"reporter_id"`
	ReportedUserID int64        `orm:"column(reported_user_id);index" json:"reported_user_id"`
	MessageID      *int64       `orm:"column(message_id);null" json:"message_id,omitempty"`
	Reason         string       `orm:"column(reason);size(50)" json:"reason"`
	Description    string       `orm:"column(description);type(text);null" json:"description,omitempty"`
	Status         ReportStatus `orm:"column(status);size(20);default(pending)" json:"status"`
	CreatedAt      time.Time    `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
	UpdatedAt      time.Time    `orm:"column(updated_at);auto_now;type(datetime)" json:"updated_at"`
}

func (r *Report) TableName() string {
	return "reports"
}

// CreateReport 创建举报记录
func CreateReport(reporterID, reportedUserID int64, messageID *int64, reason, description string) (*Report, error) {
	o := orm.NewOrm()

	report := &Report{
		ReporterID:     reporterID,
		ReportedUserID: reportedUserID,
		MessageID:      messageID,
		Reason:         reason,
		Description:    description,
		Status:         ReportPending,
		CreatedAt:      time.Now(),
		UpdatedAt:      time.Now(),
	}

	id, err := o.Insert(report)
	if err != nil {
		logs.Error("[Report] 创建举报失败: error=%v", err)
		return nil, err
	}

	report.ID = id
	logs.Info("[Report] 举报已创建: id=%d, reporter=%d, reported=%d, reason=%s", id, reporterID, reportedUserID, reason)
	return report, nil
}
