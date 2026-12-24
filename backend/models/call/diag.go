// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package call

import (
	"time"

	"github.com/beego/beego/v2/client/orm"
)

func init() {
	orm.RegisterModel(new(DiagEvent))
}

// DiagEvent 通话诊断事件
type DiagEvent struct {
	ID           int64     `orm:"pk;auto;column(id)" json:"id"`
	UserID       int64     `orm:"column(user_id);index" json:"user_id"`
	SessionID    string    `orm:"column(session_id);size(64);index" json:"session_id"`
	CallID       string    `orm:"column(call_id);size(64);index" json:"call_id"`
	Event        string    `orm:"column(event);size(64);index" json:"event"`
	Stage        string    `orm:"column(stage);size(64);index" json:"stage"`
	TsMs         int64     `orm:"column(ts_ms);index" json:"ts_ms"`
	AppVersion   string    `orm:"column(app_version);size(32)" json:"app_version"`
	DeviceID     string    `orm:"column(device_id);size(128)" json:"device_id"`
	DeviceModel  string    `orm:"column(device_model);size(128)" json:"device_model"`
	OS           string    `orm:"column(os);size(32)" json:"os"`
	OSVersion    string    `orm:"column(os_version);size(128)" json:"os_version"`
	NetworkType  string    `orm:"column(network_type);size(32);index" json:"network_type"`
	PublicIPHint string    `orm:"column(public_ip_hint);size(64)" json:"public_ip_hint"`
	ClientIP     string    `orm:"column(client_ip);size(64)" json:"client_ip"`
	PayloadJSON  string    `orm:"column(payload_json);type(text)" json:"payload_json"`
	CreatedAt    time.Time `orm:"column(created_at);auto_now_add;type(datetime);index" json:"created_at"`
}

func (e *DiagEvent) TableName() string {
	return "call_diag_events"
}

// BatchInsertDiagEvents 批量写入通话诊断事件
func BatchInsertDiagEvents(events []*DiagEvent) (int64, error) {
	if len(events) == 0 {
		return 0, nil
	}
	o := orm.NewOrm()
	return o.InsertMulti(len(events), events)
}
