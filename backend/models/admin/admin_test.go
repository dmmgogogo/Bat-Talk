// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package admin

import (
	"errors"
	"os"
	"regexp"
	"testing"
	"time"

	"secure-chat/dto"

	"github.com/beego/beego/v2/client/orm"
	_ "github.com/go-sql-driver/mysql"
)

func setup(t *testing.T) orm.Ormer {
	t.Helper()
	dsn := os.Getenv("TEST_MYSQL_DSN")
	if dsn == "" {
		t.Skip("未设置 TEST_MYSQL_DSN，跳过")
	}
	if _, err := orm.GetDB("default"); err != nil {
		if err := orm.RegisterDataBase("default", "mysql", dsn); err != nil {
			t.Fatal(err)
		}
	}
	migration, err := os.ReadFile("../../database/migrations/025_admin_console.sql")
	if err != nil {
		t.Fatal(err)
	}
	o := orm.NewOrm()
	stmts := append([]string{
		"DROP TABLE IF EXISTS users, devices, messages, group_messages, admin_upgrade_settings, admin_audit_logs",
		`CREATE TABLE users (id BIGINT PRIMARY KEY, username VARCHAR(50), phone_number VARCHAR(20), created_at DATETIME, last_login_at DATETIME,
			deleted_at DATETIME, password_hash VARCHAR(255), banned_at DATETIME, ban_base_tv INT, must_change_password TINYINT(1) NOT NULL DEFAULT 0)`,
		`CREATE TABLE devices (id BIGINT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT, is_active TINYINT(1))`,
		`CREATE TABLE messages (id BIGINT PRIMARY KEY AUTO_INCREMENT, message_type VARCHAR(20), created_at DATETIME)`,
		`CREATE TABLE group_messages (id BIGINT PRIMARY KEY AUTO_INCREMENT, sent_at DATETIME)`,
	}, regexp.MustCompile(`(?s)CREATE TABLE IF NOT EXISTS.*?;`).FindAllString(string(migration), -1)...)
	for _, s := range stmts {
		exec(t, o, s)
	}
	upgradeCache.Store(nil)
	t.Cleanup(func() { upgradeCache.Store(nil) })
	return o
}

func exec(t *testing.T, o orm.Ormer, sql string, args ...interface{}) {
	t.Helper()
	if _, err := o.Raw(sql, args...).Exec(); err != nil {
		t.Fatalf("%v\nSQL: %s", err, sql)
	}
}

func TestSearchUsers(t *testing.T) {
	o := setup(t)
	exec(t, o, `INSERT INTO users (id, username, phone_number, created_at, deleted_at, password_hash) VALUES
		(1, 'a_b', '+6590000001', NOW(), NULL, 'x'), (2, 'a_bc', '6590000002', NOW(), NULL, ''), (3, 'axb', '+8613900000003', NOW(), NULL, NULL),
		(4, 'a_gone', 'deleted_4', NOW(), NOW(), NULL), (5, '100%', '+4400000005', NOW(), NULL, 'x'), (6, 'wow!x', '+4400000006', NOW(), NULL, 'x')`)
	exec(t, o, `INSERT INTO devices (user_id, is_active) VALUES (1, 1), (1, 1), (1, 0)`)
	for q, want := range map[string][]int64{
		"a_b": {1, 2}, "a": {3, 2, 1}, "100%": {5}, "wow!": {6}, "%": nil, "_": nil, // 完全相同的排最前，通配符按原字符找
		"+65 9000": {2, 1}, "006590000001": {1}, "(65)9000-0002": {2}, "139": nil, "+": nil, "' OR '1'='1": nil,
	} {
		rows, err := SearchUsers(q, 10)
		if err != nil {
			t.Fatal(err)
		}
		ok := len(rows) == len(want)
		for i := range min(len(rows), len(want)) {
			ok = ok && rows[i].ID == want[i]
		}
		if !ok {
			t.Errorf("%q 得到 %+v, want %v", q, rows, want)
		}
	}
	rows, _ := SearchUsers("a_b", 1)
	if len(rows) != 1 || rows[0].DeviceCount != 2 || rows[0].HasPassword != 1 {
		t.Errorf("数量限制或字段不对: %+v", rows)
	}
	if n, err := CountActiveDevices(1); err != nil || n != 2 {
		t.Errorf("设备数 %d err=%v", n, err)
	}
}

func TestCountSince(t *testing.T) {
	o := setup(t)
	day := time.Date(2026, 12, 23, 0, 0, 0, 0, time.Local)
	exec(t, o, `INSERT INTO users (id, deleted_at) VALUES (1, NULL), (2, NOW())`)
	exec(t, o, `INSERT INTO messages (message_type, created_at) VALUES ('1', ?), ('1', ?), ('10', ?)`, day.Add(-time.Second), day, day)
	exec(t, o, `INSERT INTO group_messages (sent_at) VALUES (?), (?)`, day.Add(-time.Second), day)
	if got, err := CountSince(day); err != nil || got != (Counts{Users: 1, Messages: 2, Calls: 1}) {
		t.Errorf("got %+v err=%v", got, err)
	}
}

func TestSaveUpgradeSettings(t *testing.T) {
	o := setup(t)
	if err := LoadUpgradeSettings(); err != nil || CurrentUpgradeSettings() != nil {
		t.Fatalf("没有保存过应当为空 err=%v", err)
	}
	now := func() (s UpgradeState) {
		if c := CurrentUpgradeSettings(); c != nil {
			s = UpgradeState{UpgradeSettings: c.ToDTO(), ReleasedVersions: c.Released()}
		}
		return s
	}
	first := UpgradeState{
		UpgradeSettings: dto.UpgradeSettings{Force: true, MinIOSVersion: "1.0.0", MinAndroidVersion: "1.0.1", MinMacOSVersion: "1.0.2",
			AppStoreURL: "https://a", PlayStoreURL: "https://b", Message: "文字"},
		ReleasedVersions: dto.ReleasedVersions{IOS: "2.0.0", Android: "2.0.1", MacOS: "2.0.2"},
	}
	if err := SaveUpgradeSettings(first, now(), "1.1.1.1", now); err != nil || now() != first {
		t.Fatalf("保存后 %+v err=%v", now(), err)
	}
	if err := SaveUpgradeSettings(UpgradeState{}, UpgradeState{}, "1.1.1.1", now); !errors.Is(err, ErrUpgradeChanged) || now() != first {
		t.Errorf("依据的设置已过时，不应保存 err=%v", err)
	}
	upgradeCache.Store(nil)
	if err := LoadUpgradeSettings(); err != nil || now() != first {
		t.Errorf("重新读取 %+v err=%v", now(), err)
	}
	// 记录写不进去时，库里和内存里都不能变
	exec(t, o, `DROP TABLE admin_audit_logs`)
	if err := SaveUpgradeSettings(UpgradeState{}, first, "1.1.1.1", now); err == nil || now() != first {
		t.Errorf("应当失败且不改动 err=%v", err)
	}
	if err := LoadUpgradeSettings(); err != nil || now() != first {
		t.Errorf("库里被改了 err=%v", err)
	}
}

func TestAudit(t *testing.T) {
	o := setup(t)
	for i := 0; i < 3; i++ {
		if err := WriteAudit(o, ActionBanUser, "1.1.1.1", "user:1", map[string]bool{"banned": false}, nil); err != nil {
			t.Fatal(err)
		}
	}
	logs, err := ListAudit(0, 2)
	if err != nil || len(logs) != 2 || logs[0].ID != 3 || logs[0].Before != `{"banned":false}` || logs[0].After != "" {
		t.Fatalf("%+v err=%v", logs, err)
	}
	if logs, err = ListAudit(logs[1].ID, 2); err != nil || len(logs) != 1 || logs[0].ID != 1 {
		t.Errorf("下一页 %+v err=%v", logs, err)
	}
}
