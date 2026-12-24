// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package admin

import (
	"regexp"
	"strings"
	"time"

	"github.com/beego/beego/v2/client/orm"
)

// UserRow 用户列表的一行
type UserRow struct {
	ID                 int64      `orm:"column(id)"`
	Username           string     `orm:"column(username)"`
	PhoneNumber        string     `orm:"column(phone_number)"`
	CreatedAt          time.Time  `orm:"column(created_at)"`
	LastLoginAt        *time.Time `orm:"column(last_login_at)"`
	BannedAt           *time.Time `orm:"column(banned_at)"`
	HasPassword        int        `orm:"column(has_password)"`
	MustChangePassword int        `orm:"column(must_change_password)"`
	DeviceCount        int        `orm:"column(device_count)"`
}

var (
	likeEscaper  = strings.NewReplacer("!", "!!", "%", "!%", "_", "!_")
	phonePattern = regexp.MustCompile(`^\+?[0-9 ()-]+$`)
	nonDigits    = regexp.MustCompile(`[^0-9]`)
)

// SearchUsers 按用户名或手机号的前缀查找（完全相同的排在最前），不含已注销的账号。
// 手机号要带国家码，加号和空格可以省略。
func SearchUsers(keyword string, limit int) ([]UserRow, error) {
	where, args := "u.username LIKE ? ESCAPE '!'", []interface{}{likeEscaper.Replace(keyword) + "%"}
	if digits := strings.TrimPrefix(nonDigits.ReplaceAllString(keyword, ""), "00"); digits != "" && phonePattern.MatchString(keyword) {
		// 历史数据里的手机号可能不带加号
		where += " OR u.phone_number LIKE ? OR u.phone_number LIKE ?"
		args = append(args, "+"+digits+"%", digits+"%")
	}
	args = append(args, keyword, limit)

	var rows []UserRow
	_, err := orm.NewOrm().Raw(`
		SELECT u.id, u.username, u.phone_number, u.created_at, u.last_login_at, u.banned_at, u.must_change_password,
		       COALESCE(u.password_hash, '') <> '' AS has_password,
		       (SELECT COUNT(*) FROM devices d WHERE d.user_id = u.id AND d.is_active = 1) AS device_count
		FROM users u
		WHERE u.deleted_at IS NULL AND (`+where+`)
		ORDER BY u.username = ? DESC, u.id DESC
		LIMIT ?`, args...).QueryRows(&rows)
	return rows, err
}

// CountActiveDevices 用户登录着的设备数
func CountActiveDevices(userID int64) (int, error) {
	var n int
	err := orm.NewOrm().Raw("SELECT COUNT(*) FROM devices WHERE user_id = ? AND is_active = 1", userID).QueryRow(&n)
	return n, err
}

// Counts 概况里来自数据库的数量
type Counts struct {
	Users    int64
	Messages int64
	Calls    int64
}

// callMessageType 通话记录的消息类型，一通电话由主叫方发一条
const callMessageType = "10"

// CountSince 总用户数，以及 since 之后的消息数和通话数。已被删除的消息不在库里，数不到。
func CountSince(since time.Time) (Counts, error) {
	var c Counts
	var single, group int64
	for _, q := range []struct {
		dst  *int64
		sql  string
		args []interface{}
	}{
		{&c.Users, "SELECT COUNT(*) FROM users WHERE deleted_at IS NULL", nil},
		{&single, "SELECT COUNT(*) FROM messages WHERE created_at >= ? AND message_type <> ?", []interface{}{since, callMessageType}},
		{&group, "SELECT COUNT(*) FROM group_messages WHERE sent_at >= ?", []interface{}{since}},
		{&c.Calls, "SELECT COUNT(*) FROM messages WHERE created_at >= ? AND message_type = ?", []interface{}{since, callMessageType}},
	} {
		if err := orm.NewOrm().Raw(q.sql, q.args...).QueryRow(q.dst); err != nil {
			return Counts{}, err
		}
	}
	c.Messages = single + group
	return c, nil
}
