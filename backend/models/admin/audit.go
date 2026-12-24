// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// Package admin 管理后台的数据：操作记录、升级设置、用户查询和概况。
package admin

import (
	"encoding/json"
	"time"

	"github.com/beego/beego/v2/client/orm"
)

func init() {
	orm.RegisterModel(new(AuditLog), new(UpgradeSettings))
}

// 操作记录的类型
const (
	ActionLoginSuccess  = "login_success"
	ActionLoginFailed   = "login_failed"
	ActionLogout        = "logout"
	ActionLogoutAll     = "logout_all"
	ActionConfirmFailed = "confirm_failed" // 高危操作里管理员密码填错
	ActionBanUser       = "ban_user"
	ActionUnbanUser     = "unban_user"
	ActionResetPassword = "reset_password"
	ActionUpdateUpgrade = "update_upgrade"
)

// AuditLog 操作记录。只增不删：这里不提供修改和删除的方法。
type AuditLog struct {
	ID        int64     `orm:"pk;auto;column(id)"`
	Action    string    `orm:"column(action);size(32)"`
	IP        string    `orm:"column(ip);size(45)"`
	Target    string    `orm:"column(target);size(100)"`
	Before    string    `orm:"column(before_value);type(text)"`
	After     string    `orm:"column(after_value);type(text)"`
	CreatedAt time.Time `orm:"column(created_at);auto_now_add;type(datetime)"`
}

func (l *AuditLog) TableName() string { return "admin_audit_logs" }

// WriteAudit 写一条操作记录。before、after 会转成 JSON，nil 存空串；绝不能放密码和密码哈希。
// 写操作要传同一个事务。
func WriteAudit(o orm.DML, action, ip, target string, before, after interface{}) error {
	log := &AuditLog{Action: action, IP: ip, Target: target}
	for _, f := range []struct {
		dst *string
		v   interface{}
	}{{&log.Before, before}, {&log.After, after}} {
		if f.v == nil {
			continue
		}
		b, err := json.Marshal(f.v)
		if err != nil {
			return err
		}
		*f.dst = string(b)
	}
	_, err := o.Insert(log)
	return err
}

// ListAudit 倒序取 id 小于 beforeID 的操作记录，beforeID 为 0 时从最新的开始
func ListAudit(beforeID int64, limit int) ([]*AuditLog, error) {
	q := orm.NewOrm().QueryTable(new(AuditLog).TableName())
	if beforeID > 0 {
		q = q.Filter("id__lt", beforeID)
	}
	var logs []*AuditLog
	_, err := q.OrderBy("-id").Limit(limit).All(&logs)
	return logs, err
}
