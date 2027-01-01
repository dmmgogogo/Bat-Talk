// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package auth

import (
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode"

	"secure-chat/pkg/redis"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

func init() {
	// 注册认证相关模型
	orm.RegisterModel(
		new(User),
		new(Device),
		new(SMSCode),
		new(SupportOrder),
	)
}

// User 用户模型
type User struct {
	ID                  int64      `orm:"pk;auto;column(id)" json:"id"`
	PhoneNumber         string     `orm:"column(phone_number);size(20);unique;index" json:"phone_number"`
	Username            string     `orm:"column(username);size(50);unique;index" json:"username"`
	Nickname            string     `orm:"column(nickname);size(100);null" json:"nickname"`
	EmojiStatus         string     `orm:"column(emoji_status);size(32);null" json:"emoji_status"`
	AvatarURL           string     `orm:"column(avatar_url);size(500);null" json:"avatar_url"`
	PublicKey           string     `orm:"column(public_key);type(text);null" json:"public_key"`
	CreatedAt           time.Time  `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
	UpdatedAt           time.Time  `orm:"column(updated_at);auto_now;type(datetime)" json:"updated_at"`
	LastLoginAt         *time.Time `orm:"column(last_login_at);null;type(datetime)" json:"last_login_at,omitempty"`
	IsActive            bool       `orm:"column(is_active);default(true)" json:"is_active"`
	VIP                 int        `orm:"column(vip);default(0)" json:"vip"`
	SupportTotalAmount  float64    `orm:"column(support_total_amount);digits(12);decimals(2);default(0)" json:"support_total_amount"`
	SupportLevel        int        `orm:"column(support_level);default(0)" json:"support_level"`
	NotificationPreview bool       `orm:"column(notification_preview);default(true)" json:"notification_preview"`
	DeletedAt           *time.Time `orm:"column(deleted_at);null;type(datetime)" json:"deleted_at,omitempty"`
	// PasswordHash / PasswordSetAt / TokenVersion 为登录密码相关字段。
	// ⚠️ PasswordHash 是普通 string（非指针），依据 beego v2 client/orm/db.go 的 collectFieldValue，
	// 零值会被写成 ''（空字符串）而不是 NULL；而老用户的历史行里该列可能是 NULL。
	// 因此判断"是否已设置密码"一律用 Go 侧 user.PasswordHash == ""，
	// 禁止在 SQL 里用 IS NULL 或 Filter("password_hash__isnull", true) —— NULL 和 '' 两种值都可能存在。
	PasswordHash  string     `orm:"column(password_hash);size(255);null" json:"-"`
	PasswordSetAt *time.Time `orm:"column(password_set_at);null;type(datetime)" json:"-"`
	TokenVersion  int        `orm:"column(token_version);default(0)" json:"-"`
	// BannedAt 封禁时间，nil 表示未封禁。MustChangePassword 表示当前是后台生成的一次性密码。
	BannedAt              *time.Time `orm:"column(banned_at);null;type(datetime)" json:"-"`
	MustChangePassword    bool       `orm:"column(must_change_password);default(false)" json:"-"`
	TempPasswordExpiresAt *time.Time `orm:"column(temp_password_expires_at);null;type(datetime)" json:"-"`
	// BanBaseTV 不为空时，token_version 从这个值到现在的每次自增都是封禁造成的，见 GetRevokeReason。
	// 其他任何自增 token_version 的地方都要把它清成 NULL。
	BanBaseTV *int `orm:"column(ban_base_tv);null" json:"-"`
}

func (u *User) TableName() string {
	return "users"
}

// Device 设备模型
// 新版客户端每台设备一行，按 (user_id, install_id) 定位；旧版每种类型一行，按 (user_id, device_type) 定位。
// 「旧版行」就是 install_id IS NULL 的行。旧版行之间没有唯一键兜底（迁移 021 删掉了），
// 注册时靠锁 users 行防重。
// 末尾带 json:"-" 的字段不出现在接口响应里：/devices/list 目前直接返回本结构体，旧版响应要保持不变。
type Device struct {
	ID           int64      `orm:"pk;auto;column(id)" json:"id"`
	UserID       int64      `orm:"column(user_id);index" json:"user_id"`
	DeviceID     string     `orm:"column(device_id);size(100)" json:"device_id"`
	DeviceName   string     `orm:"column(device_name);size(100);null" json:"device_name"`
	DeviceType   string     `orm:"column(device_type);size(50);null" json:"device_type"`              // ios, android
	PushProvider string     `orm:"column(push_provider);size(20);default(auto)" json:"push_provider"` // apns, fcm, jpush, auto
	PushToken    string     `orm:"column(push_token);size(500);null" json:"push_token"`               // APNs/FCM/JPush token
	IsActive     bool       `orm:"column(is_active);default(true)" json:"is_active"`
	CreatedAt    time.Time  `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
	UpdatedAt    time.Time  `orm:"column(updated_at);auto_now;type(datetime)" json:"updated_at"`
	LastSeenAt   *time.Time `orm:"column(last_seen_at);null;type(datetime)" json:"last_seen_at,omitempty"`
	// InstallID 客户端首次启动生成的设备号，旧版行为 NULL。
	// 必须是指针：普通 string 的零值会写成 ''，同一用户的两条旧版行就会撞 uk_devices_user_install。
	InstallID *string `orm:"column(install_id);size(32);null" json:"-"`
	// SessionVersion 写进 token 的 dv，移除设备时自增以作废它的 token
	SessionVersion int `orm:"column(session_version);default(0)" json:"-"`
	// IdentityFP 这台设备最近一次证明持有的身份公钥指纹，空串表示没有
	IdentityFP string `orm:"column(identity_fp);size(16)" json:"-"`
	// VoIPToken iOS 的 PushKit token，非空表示这台设备用 VoIP 推送接来电
	VoIPToken string `orm:"column(voip_token);size(200)" json:"-"`
	// CallPush 来电推送协议版本，0 表示没有上报（旧版客户端）
	CallPush int `orm:"column(call_push);default(0)" json:"-"`
}

func (d *Device) TableName() string {
	return "devices"
}

// SMSCode 短信验证码模型
type SMSCode struct {
	ID          int64      `orm:"pk;auto;column(id)" json:"id"`
	PhoneNumber string     `orm:"column(phone_number);size(20);index" json:"phone_number"`
	Code        string     `orm:"column(code);size(10)" json:"code"`
	CodeType    string     `orm:"column(code_type);size(20);index" json:"code_type"` // register, login
	IsUsed      bool       `orm:"column(is_used);default(false)" json:"is_used"`
	UsedAt      *time.Time `orm:"column(used_at);null;type(datetime)" json:"used_at,omitempty"`
	CreatedAt   time.Time  `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
	ExpiresAt   time.Time  `orm:"column(expires_at);type(datetime);index" json:"expires_at"`
}

func (s *SMSCode) TableName() string {
	return "sms_codes"
}

// SupportOrder 赞助订单
type SupportOrder struct {
	ID            int64     `orm:"pk;auto;column(id)" json:"id"`
	UserID        int64     `orm:"column(user_id);index" json:"user_id"`
	Platform      string    `orm:"column(platform);size(20);default(ios)" json:"platform"`
	ProductID     string    `orm:"column(product_id);size(128)" json:"product_id"`
	TransactionID string    `orm:"column(transaction_id);size(128);unique" json:"transaction_id"`
	Amount        float64   `orm:"column(amount);digits(12);decimals(2);default(0)" json:"amount"`
	ReceiptData   string    `orm:"column(receipt_data);type(text);null" json:"receipt_data"`
	CreatedAt     time.Time `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
}

func (s *SupportOrder) TableName() string {
	return "support_orders"
}

// ==================== User 业务方法 ====================

// IsNotificationPreviewEnabled 查询用户是否开启通知预览
func IsNotificationPreviewEnabled(userID int64) bool {
	user, err := GetUserByID(userID)
	if err != nil {
		return true
	}
	return user.NotificationPreview
}

// GetUserByID 根据 ID 获取用户
func GetUserByID(userID int64) (*User, error) {
	o := orm.NewOrm()

	user := &User{ID: userID}
	err := o.Read(user)

	if err != nil {
		return nil, err
	}

	return user, nil
}

// GetUsersByIDs 批量获取用户，返回 id -> User 映射。
// 用于消除"循环里逐个 GetUserByID"的 N+1。与 GetUserByID 一致，包含软删除用户（其行已匿名化）。
func GetUsersByIDs(ids []int64) (map[int64]*User, error) {
	result := make(map[int64]*User, len(ids))
	if len(ids) == 0 {
		return result, nil
	}

	o := orm.NewOrm()
	var users []*User
	_, err := o.QueryTable(new(User).TableName()).
		Filter("id__in", ids).
		All(&users)
	if err != nil {
		return nil, err
	}

	for _, u := range users {
		result[u.ID] = u
	}
	return result, nil
}

// GetUsersLastSeenAt 批量获取用户最后在线时间，语义与单条版 GetUserLastSeenAt 一致：
// 优先取 devices 表 MAX(last_seen_at)，无设备记录则回退 users.last_login_at。
// 返回 id -> *time.Time；两者都为空的用户不在 map 中。用于消除好友/成员列表的 N+1。
func GetUsersLastSeenAt(ids []int64) (map[int64]*time.Time, error) {
	result := make(map[int64]*time.Time, len(ids))
	if len(ids) == 0 {
		return result, nil
	}

	placeholders := make([]string, len(ids))
	idArgs := make([]interface{}, len(ids))
	for i, id := range ids {
		placeholders[i] = "?"
		idArgs[i] = id
	}
	inClause := strings.Join(placeholders, ",")

	type Row struct {
		UserID   int64      `orm:"column(user_id)"`
		LastSeen *time.Time `orm:"column(last_seen)"`
	}
	// LEFT JOIN devices 聚合 + COALESCE 回退 last_login_at，保持与 GetUserLastSeenAt 相同的两级兜底
	query := fmt.Sprintf(`
		SELECT u.id AS user_id,
		       COALESCE(d.last_seen, u.last_login_at) AS last_seen
		FROM users u
		LEFT JOIN (
			SELECT user_id, MAX(last_seen_at) AS last_seen
			FROM devices
			WHERE user_id IN (%s)
			GROUP BY user_id
		) d ON d.user_id = u.id
		WHERE u.id IN (%s)`, inClause, inClause)

	// IN 子句出现两次（内层 devices 与外层 users），参数需重复一遍
	args := append(append([]interface{}{}, idArgs...), idArgs...)

	var rows []Row
	_, err := orm.NewOrm().Raw(query, args...).QueryRows(&rows)
	if err != nil {
		return nil, err
	}

	for _, r := range rows {
		if r.LastSeen != nil {
			result[r.UserID] = r.LastSeen
		}
	}
	return result, nil
}

// GetUserByPhoneNumber 根据手机号获取用户
func GetUserByPhoneNumber(phoneNumber string) (*User, error) {
	o := orm.NewOrm()

	user := &User{}
	err := o.QueryTable(new(User).TableName()).
		Filter("phone_number", phoneNumber).
		Filter("deleted_at__isnull", true).
		One(user)
	if err == nil {
		return user, nil
	}

	// 兼容历史数据：旧数据可能未带 "+" 前缀
	legacyPhone := strings.TrimPrefix(phoneNumber, "+")
	if legacyPhone != phoneNumber {
		errLegacy := o.QueryTable(new(User).TableName()).
			Filter("phone_number", legacyPhone).
			Filter("deleted_at__isnull", true).
			One(user)
		if errLegacy == nil {
			return user, nil
		}
	}

	return nil, err
}

// GetUserByUsername 根据用户名获取用户
func GetUserByUsername(username string) (*User, error) {
	o := orm.NewOrm()

	user := &User{}
	err := o.QueryTable(new(User).TableName()).
		Filter("username", username).
		Filter("deleted_at__isnull", true).
		One(user)

	if err != nil {
		return nil, err
	}

	return user, nil
}

// CreateUser 创建用户。passwordHash 必须是有效的 bcrypt hash，传空字符串直接报错：
// 这里曾是全仓唯一能造出无密码账号的入口（历史遗留的容忍分支），已无调用方，
// 保留会被将来误用，重新产生只能靠过渡期开关兜底的无密码账号。
// 存量老用户的 password_hash 为空属历史数据，通过 SetUserPassword 补设，不走这里。
func CreateUser(phoneNumber, username, passwordHash string) (*User, error) {
	if passwordHash == "" {
		return nil, errors.New("passwordHash 不能为空")
	}

	o := orm.NewOrm()

	now := time.Now()
	user := &User{
		PhoneNumber:   phoneNumber,
		Username:      username,
		PasswordHash:  passwordHash,
		PasswordSetAt: &now,
		IsActive:      true,
		CreatedAt:     now,
		UpdatedAt:     now,
	}

	id, err := o.Insert(user)
	if err != nil {
		return nil, err
	}

	user.ID = id
	return user, nil
}

// CreateLegacyUserWithoutPassword 创建无密码账号，仅供过渡期使用：
// 后端先于新版客户端上线期间，老客户端注册时不会传 password，
// 由 reject_register_without_password 开关控制是否放行。
// 开关打开后此函数应无调用方，届时可连同开关一起删除。
//
// 与 CreateUser 的唯一区别是不写 PasswordHash / PasswordSetAt（保持为空，表示未设密码）。
// 不要因此放宽 CreateUser 的空 hash 校验：无密码账号的入口必须只有这一个、且名字自带警示。
func CreateLegacyUserWithoutPassword(phoneNumber, username string) (*User, error) {
	o := orm.NewOrm()

	now := time.Now()
	user := &User{
		PhoneNumber: phoneNumber,
		Username:    username,
		IsActive:    true,
		CreatedAt:   now,
		UpdatedAt:   now,
	}

	id, err := o.Insert(user)
	if err != nil {
		return nil, err
	}

	user.ID = id
	return user, nil
}

// SetUserPassword 写入密码并自增 token_version（作废该用户所有旧 token）。
// 返回自增后的 token_version，调用方必须用它签发新 token 返回给客户端，
// 否则当前设备的 token 也一并失效，用户设完密码立刻被踢下线。
//
// oldHash 是调用方刚读到（并校验过旧密码）的 hash，空串表示账号没有密码。库里已经不是它就不写，
// 返回 ErrPasswordChanged：否则两个人同时给无密码账号设密码，后写的会盖掉先写的。
//
// keepDeviceID 是发起请求的设备号，它的会话会续上；其他设备都被踢下线，同一事务里清掉它们的推送凭据，
// 否则被踢下线的手机还会收到推送，来电会全屏响铃。
//
// 返回 ErrTokenVersionCacheNotInvalidated 时密码已经改成功，只是缓存没删掉，
// 调用方不要当作失败回滚，见该错误的注释。
func SetUserPassword(userID int64, oldHash, passwordHash, keepDeviceID string) (int, error) {
	var newTV int
	err := withUserRowLock(userID, func(tx orm.TxOrmer, _ int) error {
		var err error
		if newTV, err = updatePassword(tx, userID, oldHash, passwordHash); err != nil {
			return err
		}
		return ClearOtherDevicesPush(tx, userID, keepDeviceID)
	})
	if err == orm.ErrNoRows {
		return 0, ErrPasswordChanged
	}
	if err != nil {
		return 0, err
	}

	// 顺序不能反：必须"先提交自增、再删缓存"。
	// 若先删缓存再提交，两步之间的请求会把旧 token_version 重新写回缓存，
	// 旧 token 将在整个缓存 TTL 内继续有效。
	if err := InvalidateUserTokenVersionCache(userID); err != nil {
		return newTV, ErrTokenVersionCacheNotInvalidated
	}
	return newTV, nil
}

// updatePassword 写入用户自己设的新密码并自增 token_version，返回自增后的值。一次性密码的标记一并清除。
// 封禁的账号不写：改密码的请求通过鉴权之后账号才被封禁时，写入会签发出一个有效的新 token。
func updatePassword(o orm.TxOrmer, userID int64, oldHash, passwordHash string) (int, error) {
	now := time.Now()

	// token_version 用 SQL 自增，避免"读-改-写"在并发下丢更新；
	// 自增后的值用 MariaDB/MySQL 的 LAST_INSERT_ID(expr) 在同一条语句里带回来。
	//
	// ⚠️ 不能写成"先 UPDATE 自增、再 SELECT token_version"两条语句：两个并发的改密码请求
	// 可能读到同一个 tv，先完成的那个会拿着一个在后一次改密码之后仍然有效的 token —— 踢下线漏了一个。
	// 也不能改成额外发一条 SELECT LAST_INSERT_ID()：database/sql 是连接池，
	// 第二条语句不保证落在同一条连接上，可能读到别的连接的值。
	// 唯一安全的读法是 Exec 返回的 sql.Result.LastInsertId()，它取自这条语句自己的 OK 包。
	res, err := o.Raw(`UPDATE users
		SET password_hash = ?, password_set_at = ?, token_version = LAST_INSERT_ID(token_version + 1), updated_at = ?,
			must_change_password = 0, temp_password_expires_at = NULL, ban_base_tv = NULL
		WHERE id = ? AND banned_at IS NULL AND BINARY COALESCE(password_hash, '') = ?`, passwordHash, now, now, userID, oldHash).Exec()
	if err != nil {
		return 0, err
	}
	// 必须先判断行数：没命中时下面的回退查询照样能读到 token_version，会误报成功
	affected, err := res.RowsAffected()
	if err != nil {
		return 0, err
	}
	if affected == 0 {
		return 0, ErrPasswordChanged
	}

	newTV64, err := res.LastInsertId()
	if err != nil || newTV64 <= 0 {
		// 异常路径：驱动没带回 last_insert_id，回退查询一次。
		logs.Warn("[SetUserPassword] 未取到自增后的 token_version，回退查询: userID=%d error=%v", userID, err)
		var fallbackTV int
		if qErr := o.Raw("SELECT token_version FROM users WHERE id = ?", userID).QueryRow(&fallbackTV); qErr != nil {
			return 0, qErr
		}
		newTV64 = int64(fallbackTV)
	}
	return int(newTV64), nil
}

// IsDuplicatePhoneError 是否为手机号唯一约束冲突
func IsDuplicatePhoneError(err error) bool {
	return isDuplicateKeyErrorFor(err, "phone_number")
}

// IsDuplicateUsernameError 是否为用户名唯一约束冲突
func IsDuplicateUsernameError(err error) bool {
	return isDuplicateKeyErrorFor(err, "username")
}

func isDuplicateKeyErrorFor(err error, column string) bool {
	if err == nil {
		return false
	}

	msg := strings.ToLower(err.Error())
	// MySQL 常见冲突：Error 1062 (23000): Duplicate entry ... for key ...
	if !(strings.Contains(msg, "duplicate") || strings.Contains(msg, "1062")) {
		return false
	}

	col := strings.ToLower(column)
	return strings.Contains(msg, col) || strings.Contains(msg, "users."+col)
}

// UpdateUser 更新用户信息
func UpdateUser(user *User, fields ...string) error {
	o := orm.NewOrm()

	user.UpdatedAt = time.Now()
	if len(fields) > 0 {
		fields = append(fields, "UpdatedAt")
		_, err := o.Update(user, fields...)
		return err
	}

	_, err := o.Update(user)
	return err
}

// SoftDeleteUser 软删除用户（匿名化个人数据，停用账号）
func SoftDeleteUser(userID int64) error {
	if err := withUserRowLock(userID, func(tx orm.TxOrmer, _ int) error { return softDeleteUser(tx, userID) }); err != nil {
		return err
	}
	// 必须在提交之后删缓存（顺序同 SetUserPassword），否则旧 token 还能在一个缓存 TTL 内通过校验。
	// 删除失败只告警不失败：账号已经注销了，回滚不了，最坏是旧 token 多有效一个 TTL（60 秒）。
	if err := InvalidateUserTokenVersionCache(userID); err != nil {
		logs.Warn("[SoftDeleteUser] token_version 缓存未失效，旧 token 短时间内仍可能有效: userID=%d error=%v", userID, err)
	}
	return nil
}

func softDeleteUser(o orm.TxOrmer, userID int64) error {
	user := &User{ID: userID}
	err := o.Read(user)
	if err != nil {
		return err
	}

	now := time.Now()

	// 匿名化个人数据
	// phone_number 只有 20 个字符，不能再拼时间戳：超长会让整条更新失败，账号注销不了。用户 ID 已经保证唯一
	user.PhoneNumber = fmt.Sprintf("deleted_%d", userID)
	user.Username = fmt.Sprintf("deleted_user_%d", userID)
	user.Nickname = ""
	user.EmojiStatus = ""
	user.AvatarURL = ""
	user.PublicKey = ""
	// 注销即抹除个人数据：密码 hash 属于凭据类个人数据，一并清空
	user.PasswordHash = ""
	// token_version 自增，作废该账号的所有旧 token。不自增的话有两个后果：
	// 1. 注销后旧 token 仍然有效，能继续访问接口；
	// 2. 因为 password_hash 刚被清空，旧 token 还能调 /auth/password，
	//    在这条已注销的行上写入一个新密码（该端点对"未设密码"账号不校验旧密码）。
	user.TokenVersion++
	user.IsActive = false
	user.DeletedAt = &now
	user.UpdatedAt = now

	_, err = o.Update(user, "PhoneNumber", "Username", "Nickname", "EmojiStatus", "AvatarURL", "PublicKey", "PasswordHash", "TokenVersion", "IsActive", "DeletedAt", "UpdatedAt")
	if err != nil {
		return err
	}

	// 停用所有设备。不能忽略失败：留下的推送凭据会让已注销的账号继续响铃
	_, err = o.QueryTable(new(Device).TableName()).
		Filter("user_id", userID).
		Update(deactivateDeviceParams(now))
	return err
}

// ErrSupportOrderTaken 这笔付款已经记在别的账号上。同一个 Apple ID 换账号登录时会遇到
var ErrSupportOrderTaken = errors.New("这笔付款已经记在别的账号上")

// AddSupportByTransaction 累加赞助金额（按 transaction_id 幂等）
func AddSupportByTransaction(userID int64, platform, productID, transactionID string, amount float64, receiptData string) (*User, bool, error) {
	o := orm.NewOrm()

	// 幂等检查
	exist := &SupportOrder{}
	err := o.QueryTable(new(SupportOrder).TableName()).
		Filter("transaction_id", transactionID).
		One(exist)
	if err == nil {
		if exist.UserID != userID {
			return nil, false, ErrSupportOrderTaken
		}
		user, uErr := GetUserByID(userID)
		return user, false, uErr
	}
	if err != orm.ErrNoRows {
		return nil, false, err
	}

	tx, err := o.Begin()
	if err != nil {
		return nil, false, err
	}

	// 锁住再累加：两笔付款同时到账时，不加锁会少算一笔
	user := &User{ID: userID}
	if err := tx.ReadForUpdate(user); err != nil {
		_ = tx.Rollback()
		return nil, false, err
	}

	order := &SupportOrder{
		UserID:        userID,
		Platform:      platform,
		ProductID:     productID,
		TransactionID: transactionID,
		Amount:        amount,
		ReceiptData:   receiptData,
	}
	if _, err := tx.Insert(order); err != nil {
		_ = tx.Rollback()
		return nil, false, err
	}

	user.SupportTotalAmount += amount
	user.SupportLevel = resolveSupportLevel(user.SupportTotalAmount)
	if user.SupportTotalAmount > 0 && user.VIP == 0 {
		user.VIP = 1
	}
	user.UpdatedAt = time.Now()

	if _, err := tx.Update(user, "SupportTotalAmount", "SupportLevel", "VIP", "UpdatedAt"); err != nil {
		_ = tx.Rollback()
		return nil, false, err
	}

	if err := tx.Commit(); err != nil {
		return nil, false, err
	}

	return user, true, nil
}

func resolveSupportLevel(totalAmount float64) int {
	switch {
	case totalAmount >= 1000:
		return 9
	case totalAmount >= 500:
		return 8
	case totalAmount >= 300:
		return 7
	case totalAmount >= 100:
		return 6
	case totalAmount >= 50:
		return 5
	case totalAmount >= 30:
		return 4
	case totalAmount >= 10:
		return 3
	case totalAmount >= 5:
		return 2
	case totalAmount >= 1: // 大于1块就是VIP1
		return 1
	default:
		return 0
	}
}

// ==================== Device 业务方法 ====================

// ErrDeviceNotFound 设备行不存在
var ErrDeviceNotFound = errors.New("设备不存在")

// ErrTokenVersionChanged 等锁期间 token_version 变了（改了密码或重置了身份），调用方按 token 无效处理
var ErrTokenVersionChanged = errors.New("token_version 已变化")

// deviceTxMaxAttempts 设备写入遇到死锁时的总尝试次数。
// 两个账号同时写入同一个推送 token 时会互相等待，数据库回滚其中一个，重试即可。
const deviceTxMaxAttempts = 3

// withUserRowLock 在事务里锁住 users 行后执行 fn，使同一用户的设备写入串行。
// tokenVersion 是锁内读到的当前值。用户不存在返回 orm.ErrNoRows。
//
// ⚠️ 锁必须是事务的第一条语句：REPEATABLE READ 的快照在第一次普通 SELECT 时建立，
// 拿到锁之前若有普通 SELECT，后面会读不到对方刚提交的行。
func withUserRowLock(userID int64, fn func(tx orm.TxOrmer, tokenVersion int) error) error {
	var err error
	for attempt := 1; attempt <= deviceTxMaxAttempts; attempt++ {
		if err = runUserLockedTx(userID, fn); err == nil || !isDeadlockError(err) {
			return err
		}
		logs.Warn("[Device] 设备写入遇到死锁: userID=%d attempt=%d", userID, attempt)
	}
	return err
}

func runUserLockedTx(userID int64, fn func(tx orm.TxOrmer, tokenVersion int) error) error {
	// 不用 DoTx：它提交失败时只打日志、返回 nil
	tx, err := orm.NewOrm().Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.RollbackUnlessCommit() }()

	var tokenVersion int
	if err := tx.Raw(`SELECT token_version FROM users WHERE id = ? FOR UPDATE`, userID).QueryRow(&tokenVersion); err != nil {
		return err
	}
	if err := fn(tx, tokenVersion); err != nil {
		return err
	}
	return tx.Commit()
}

func isDeadlockError(err error) bool {
	return strings.Contains(err.Error(), "Error 1213")
}

// RegisterOrUpdateDevice 旧版客户端注册或更新设备
// 按 (user_id, device_type) 去重：同一用户同一平台只保留一条旧版行
func RegisterOrUpdateDevice(userID int64, deviceID, deviceName, deviceType, pushProvider, pushToken string) (*Device, error) {
	pushProvider = normalizePushProvider(deviceType, pushProvider)
	pushToken = strings.TrimSpace(pushToken)

	var result *Device
	err := withUserRowLock(userID, func(tx orm.TxOrmer, _ int) error {
		device := &Device{}
		// 这里不加 FOR UPDATE：users 行锁已保证串行，再锁会在首次注册时产生间隙锁，
		// 不同用户同时首次注册可能互相死锁。
		err := legacyDeviceQuery(tx, userID, deviceType).One(device)
		if err == orm.ErrNoRows {
			now := time.Now()
			device = &Device{
				UserID:       userID,
				DeviceID:     deviceID,
				DeviceName:   deviceName,
				DeviceType:   deviceType,
				PushProvider: pushProvider,
				PushToken:    pushToken,
				IsActive:     true,
				CreatedAt:    now,
				UpdatedAt:    now,
				LastSeenAt:   &now,
			}
			id, err := tx.Insert(device)
			if err != nil {
				return err
			}
			device.ID = id
		} else if err != nil {
			return err
		} else {
			device.DeviceID = deviceID
			if err := updateRegisteredDevice(tx, device, deviceName, pushProvider, pushToken, "DeviceID"); err != nil {
				return err
			}
		}
		result = device
		return releasePushTokenFromOtherDevices(tx, device, pushToken)
	})
	if err != nil {
		return nil, err
	}
	return result, nil
}

// InstallSession 新版客户端请求所用 token 里的会话信息
type InstallSession struct {
	TokenVersion  int
	InstallID     string
	DeviceVersion int
}

// getSessionDevice 持有 users 行锁后取 token 对应的设备行，并复核会话。
// 入口的校验有缓存，等锁期间设备也可能刚被移除，不复核的话被移除的设备能把自己写回在用、继续收推送。
// 会话已变或设备行不存在返回 ErrTokenVersionChanged。
func getSessionDevice(tx orm.TxOrmer, userID int64, tokenVersion int, s InstallSession) (*Device, error) {
	if tokenVersion != s.TokenVersion {
		return nil, ErrTokenVersionChanged
	}
	device, err := getInstallDevice(tx, userID, s.InstallID)
	if err == ErrDeviceNotFound || (err == nil && device.SessionVersion != s.DeviceVersion) {
		return nil, ErrTokenVersionChanged
	}
	return device, err
}

// RegisterInstallDevice 新版客户端注册或更新设备，按 (user_id, install_id) 定位。
// 行在登录时已经写好。token 的会话已失效返回 ErrTokenVersionChanged。
func RegisterInstallDevice(userID int64, session InstallSession, deviceName, deviceType, pushProvider, pushToken string) (*Device, error) {
	pushToken = strings.TrimSpace(pushToken)
	if !supportsPush(deviceType) {
		pushToken, pushProvider = "", ""
	}
	pushProvider = normalizePushProvider(deviceType, pushProvider)

	var result *Device
	err := withUserRowLock(userID, func(tx orm.TxOrmer, tokenVersion int) error {
		device, err := getSessionDevice(tx, userID, tokenVersion, session)
		if err != nil {
			return err
		}
		device.DeviceType = deviceType
		if err := updateRegisteredDevice(tx, device, NormalizeDeviceName(deviceName), pushProvider, pushToken, "DeviceType"); err != nil {
			return err
		}
		result = device
		return releasePushTokenFromOtherDevices(tx, device, pushToken)
	})
	if err != nil {
		return nil, err
	}
	return result, nil
}

// updateRegisteredDevice 注册接口命中已有行时的更新，新旧两种行共用。extraCols 是调用方已改好的列。
func updateRegisteredDevice(tx orm.TxOrmer, device *Device, deviceName, pushProvider, pushToken string, extraCols ...string) error {
	now := time.Now()
	device.IsActive = true
	device.UpdatedAt = now
	device.LastSeenAt = &now

	cols := append([]string{"IsActive", "UpdatedAt", "LastSeenAt"}, extraCols...)

	// 空值一律不参与更新：客户端可能只上报部分字段（iOS 冷启动时 APNs token 还没就绪），
	// 把零值写进去会抹掉库里已有的有效值。push_token 被抹掉时该用户的推送会被静默跳过。
	if deviceName != "" {
		device.DeviceName = deviceName
		cols = append(cols, "DeviceName")
	}

	// push_token 与 push_provider 是一对（apns token 只能走 APNs、jpush regid 只能走极光），
	// 要么一起更新，要么一起保留，拆开会把 A 通道的 token 投递到 B 通道。
	if pushToken != "" {
		device.PushToken = pushToken
		device.PushProvider = pushProvider
		cols = append(cols, "PushToken", "PushProvider")
	} else if device.PushToken != "" {
		logs.Warn("[Device] 用户 %d 的 %s 设备上报空 push_token，保留已有 token/provider 不覆盖", device.UserID, device.DeviceType)
	} else {
		device.PushProvider = pushProvider
		cols = append(cols, "PushProvider")
	}

	_, err := tx.Update(device, cols...)
	return err
}

// legacyDeviceQuery 定位旧版行。install_id IS NULL 不能漏，否则旧版客户端会改到新版设备的行。
func legacyDeviceQuery(o orm.DQL, userID int64, deviceType string) orm.QuerySeter {
	return o.QueryTable(new(Device).TableName()).
		Filter("user_id", userID).
		Filter("device_type", deviceType).
		Filter("install_id__isnull", true)
}

func getInstallDevice(o orm.DQL, userID int64, installID string) (*Device, error) {
	device := &Device{}
	err := o.QueryTable(new(Device).TableName()).
		Filter("user_id", userID).
		Filter("install_id", installID).
		One(device)
	if err == orm.ErrNoRows {
		return nil, ErrDeviceNotFound
	}
	if err != nil {
		return nil, err
	}
	return device, nil
}

var installIDPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)

// IsValidInstallID 设备号是否合法：32 位小写十六进制
func IsValidInstallID(installID string) bool {
	return installIDPattern.MatchString(installID)
}

// IsValidInstallDeviceType 新版客户端可用的设备类型
func IsValidInstallDeviceType(deviceType string) bool {
	switch deviceType {
	case "ios", "android", "macos", "windows":
		return true
	}
	return false
}

// supportsPush 该类型是否接推送
func supportsPush(deviceType string) bool {
	return deviceType == "ios" || deviceType == "android"
}

const maxDeviceNameLen = 100

// NormalizeDeviceName 去掉控制字符和改变文字方向的字符，首尾去空白，超过 100 个字符截断。
// 名称由设备自报，会显示在用户的其他设备上。
func NormalizeDeviceName(name string) string {
	name = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.Is(unicode.Bidi_Control, r) {
			return -1
		}
		return r
	}, name)
	runes := []rune(strings.TrimSpace(name))
	if len(runes) > maxDeviceNameLen {
		runes = runes[:maxDeviceNameLen]
	}
	return strings.TrimSpace(string(runes))
}

// UpsertInstallDevice 登录、注册时写新版设备行：没有就插入，有就更新名称、类型并恢复为在用。
// 不动 push_token、session_version 和 identity_fp。返回的行用于签发 token 和判断授权状态。
func UpsertInstallDevice(userID int64, installID, deviceName, deviceType string) (*Device, error) {
	var result *Device
	err := withUserRowLock(userID, func(tx orm.TxOrmer, _ int) error {
		var err error
		result, err = upsertInstallDevice(tx, userID, installID, deviceName, deviceType)
		return err
	})
	if err != nil {
		return nil, err
	}
	return result, nil
}

// BindInstallDevice 旧版正式 token 换设备号时写设备行。不写 identity_fp：那要等设备证明持有私钥。
// tokenVersion 是调用方 token 里的值，锁内复核，不一致返回 ErrTokenVersionChanged：
// 等锁期间改过密码或重置过身份的，不能再建出设备行。
func BindInstallDevice(userID int64, tokenVersion int, installID, deviceName, deviceType string) (*Device, error) {
	var result *Device
	err := withUserRowLock(userID, func(tx orm.TxOrmer, current int) (err error) {
		if current != tokenVersion {
			return ErrTokenVersionChanged
		}
		result, err = upsertInstallDevice(tx, userID, installID, deviceName, deviceType)
		return err
	})
	if err != nil {
		return nil, err
	}
	return result, nil
}

// upsertInstallDevice 必须在 withUserRowLock 里调用，同一设备号的并发插入靠行锁串行。
func upsertInstallDevice(tx orm.TxOrmer, userID int64, installID, deviceName, deviceType string) (*Device, error) {
	if !IsValidInstallID(installID) || !IsValidInstallDeviceType(deviceType) {
		return nil, errors.New("设备号或设备类型不合法")
	}
	deviceName = NormalizeDeviceName(deviceName)
	now := time.Now()

	device, err := getInstallDevice(tx, userID, installID)
	if err == ErrDeviceNotFound {
		device = &Device{
			UserID:       userID,
			DeviceID:     installID,
			InstallID:    &installID,
			DeviceName:   deviceName,
			DeviceType:   deviceType,
			PushProvider: normalizePushProvider(deviceType, ""),
			IsActive:     true,
			CreatedAt:    now,
			UpdatedAt:    now,
		}
		id, err := tx.Insert(device)
		if err != nil {
			return nil, err
		}
		device.ID = id
		return device, nil
	}
	if err != nil {
		return nil, err
	}

	cols := []string{"DeviceType", "IsActive", "UpdatedAt"}
	device.DeviceType = deviceType
	device.IsActive = true
	device.UpdatedAt = now
	if deviceName != "" {
		device.DeviceName = deviceName
		cols = append(cols, "DeviceName")
	}
	if _, err := tx.Update(device, cols...); err != nil {
		return nil, err
	}
	return device, nil
}

// GetDeviceByID 根据设备 ID 获取设备
func GetDeviceByID(deviceID string) (*Device, error) {
	o := orm.NewOrm()

	device := &Device{}
	err := o.QueryTable(new(Device).TableName()).
		Filter("device_id", deviceID).
		Filter("is_active", true).
		One(device)

	if err != nil {
		return nil, err
	}

	return device, nil
}

// GetUserDevices 获取用户的所有活跃设备
func GetUserDevices(userID int64) ([]*Device, error) {
	o := orm.NewOrm()

	var devices []*Device
	_, err := o.QueryTable(new(Device).TableName()).
		Filter("user_id", userID).
		Filter("is_active", true).
		All(&devices)

	if err != nil {
		return nil, err
	}

	return devices, nil
}

// UpdateDevicePushToken 旧版客户端更新推送 token（按 user_id + device_type 定位旧版行）
func UpdateDevicePushToken(userID int64, deviceType, pushProvider, pushToken string) error {
	return updatePushToken(userID, deviceType, pushProvider, pushToken, func(tx orm.TxOrmer, _ int) (*Device, error) {
		device := &Device{}
		err := legacyDeviceQuery(tx, userID, deviceType).One(device)
		if err == orm.ErrNoRows {
			return nil, ErrDeviceNotFound
		}
		return device, err
	})
}

// UpdateInstallPushToken 新版客户端更新推送 token（按 user_id + install_id 定位）。
// token 的会话已失效返回 ErrTokenVersionChanged。
func UpdateInstallPushToken(userID int64, session InstallSession, deviceType, pushProvider, pushToken string) error {
	return updatePushToken(userID, deviceType, pushProvider, pushToken, func(tx orm.TxOrmer, tokenVersion int) (*Device, error) {
		return getSessionDevice(tx, userID, tokenVersion, session)
	})
}

// CallPushUpdate 设备上报的来电推送能力，nil 表示没有上报、保留已有值
type CallPushUpdate struct {
	VoIPToken *string
	CallPush  *int
}

// UpdateInstallCallPush 新版客户端更新来电推送能力（按 user_id + install_id 定位）。
// 空 token 和 0 是有效值，表示这台设备不再接来电推送。
// 不接推送的类型忽略，voip_token 只存 iOS 的，类型以设备行为准。
// token 的会话已失效返回 ErrTokenVersionChanged。
func UpdateInstallCallPush(userID int64, session InstallSession, update CallPushUpdate) error {
	if update.VoIPToken == nil && update.CallPush == nil {
		return nil
	}
	return withUserRowLock(userID, func(tx orm.TxOrmer, tokenVersion int) error {
		device, err := getSessionDevice(tx, userID, tokenVersion, session)
		if err != nil {
			return err
		}
		if !supportsPush(device.DeviceType) {
			return nil
		}
		cols := []string{"UpdatedAt"}
		device.UpdatedAt = time.Now()
		if update.VoIPToken != nil && device.DeviceType == "ios" {
			device.VoIPToken = strings.TrimSpace(*update.VoIPToken)
			cols = append(cols, "VoIPToken")
		}
		if update.CallPush != nil {
			device.CallPush = *update.CallPush
			cols = append(cols, "CallPush")
		}
		if _, err := tx.Update(device, cols...); err != nil {
			return err
		}
		if update.VoIPToken == nil {
			return nil
		}
		return releaseVoIPTokenFromOtherDevices(tx, device)
	})
}

// releaseVoIPTokenFromOtherDevices 把 owner 刚写入的 voip_token 从其他所有设备行上摘掉，包括同账号的行。
//
// PushKit token 和 push_token 一样属于物理设备，同一时刻只能归一个登录账号。只靠 push_token 触发不够：
// 换账号后新账号没给通知权限就没有 push_token，旧账号的来电会继续让这台手机响。
// 同一台手机的 push_token 也已经不属于旧账号，一起清掉，否则旧账号的来电会退回成普通推送发过来。
// 新版设备的行只清推送、不停用，理由见 releasePushTokenFromOtherDevices。
//
// 归属校验和 push_token 相同：以客户端自报的为准，服务端证明不了。能这样做的前提是 token 是
// 苹果生成的随机值，猜不到，只有本机、苹果和服务器知道，而且不出现在任何接口响应和日志里。
// 万一泄露，后果是对方收不到推送，下次启动重新上报即恢复，拿不到任何内容。
//
// 同样必须在写入之后、同一事务里调用；空 token 必须直接返回，否则会清掉所有没有 voip_token 的设备。
func releaseVoIPTokenFromOtherDevices(tx orm.TxOrmer, owner *Device) error {
	if owner.VoIPToken == "" {
		return nil
	}
	var previous []*Device
	if _, err := tx.Raw(`SELECT id, user_id FROM devices WHERE voip_token = ? AND id <> ? FOR UPDATE`,
		owner.VoIPToken, owner.ID).QueryRows(&previous); err != nil && err != orm.ErrNoRows {
		return err
	}
	if len(previous) == 0 {
		return nil
	}
	ids := make([]int64, 0, len(previous))
	for _, d := range previous {
		ids = append(ids, d.ID)
	}
	if _, err := tx.QueryTable(new(Device).TableName()).
		Filter("id__in", ids).
		Update(clearPushTokenParams(time.Now())); err != nil {
		return err
	}
	for _, d := range previous {
		logs.Info("[Device] VoIP token 已从 userID=%d 转移到 userID=%d，原设备停止接收推送", d.UserID, owner.UserID)
	}
	return nil
}

func updatePushToken(userID int64, deviceType, pushProvider, pushToken string, find func(tx orm.TxOrmer, tokenVersion int) (*Device, error)) error {
	// 空 token 一律拒绝：这个接口的唯一用途就是写入有效 token，
	// 允许空值只会把库里已有的 token 抹掉。
	pushToken = strings.TrimSpace(pushToken)
	if pushToken == "" {
		return errors.New("push_token 不能为空")
	}
	pushProvider = normalizePushProvider(deviceType, pushProvider)

	// iOS 的链路是"先空注册、拿到 APNs token 后再补传"，补传走的就是这个接口，
	// 所以它和注册一样是 token 入口，同样要清掉其他行上的同一个 token。
	return withUserRowLock(userID, func(tx orm.TxOrmer, tokenVersion int) error {
		// 设备行不存在必须报错：否则接口回 200，客户端据此认为 token 已落库、不再重试。
		device, err := find(tx, tokenVersion)
		if err != nil {
			return fmt.Errorf("查设备行失败: user_id=%d device_type=%s: %w", userID, deviceType, err)
		}
		// deviceType 是请求体自报的，以设备行为准；不接推送的类型忽略，与注册一致
		if !supportsPush(device.DeviceType) {
			return nil
		}
		now := time.Now()
		device.PushToken = pushToken
		device.PushProvider = pushProvider
		device.IsActive = true
		device.UpdatedAt = now
		device.LastSeenAt = &now
		if _, err := tx.Update(device, "PushToken", "PushProvider", "IsActive", "UpdatedAt", "LastSeenAt"); err != nil {
			return err
		}
		return releasePushTokenFromOtherDevices(tx, device, pushToken)
	})
}

func normalizePushProvider(deviceType, pushProvider string) string {
	provider := strings.ToLower(strings.TrimSpace(pushProvider))
	if provider == "" || provider == "auto" {
		switch strings.ToLower(strings.TrimSpace(deviceType)) {
		case "ios":
			return "apns"
		case "android":
			return "fcm"
		default:
			return "auto"
		}
	}
	return provider
}

// UpdateDeviceLastSeen 更新用户所有设备的最后活跃时间
// WebSocket 层无法区分 device_type，按 user_id 整体刷新（语义：用户级在线状态）
func UpdateDeviceLastSeen(userID int64) error {
	o := orm.NewOrm()

	now := time.Now()
	_, err := o.QueryTable(new(Device).TableName()).
		Filter("user_id", userID).
		Update(orm.Params{
			"last_seen_at": now,
			"updated_at":   now,
		})

	return err
}

// TouchDeviceLastSeen 更新一台设备的最后活跃时间，deviceID 取自 token。
// default-device（旧版客户端）分不清是哪台，刷新该用户全部旧版行，不动新版设备的行。
func TouchDeviceLastSeen(userID int64, deviceID string) error {
	qs := orm.NewOrm().QueryTable(new(Device).TableName()).Filter("user_id", userID)
	if deviceID == "default-device" {
		qs = qs.Filter("install_id__isnull", true)
	} else {
		qs = qs.Filter("install_id", deviceID)
	}
	now := time.Now()
	_, err := qs.Update(orm.Params{
		"last_seen_at": now,
		"updated_at":   now,
	})
	return err
}

// deactivateDeviceParams 停用设备要写的字段。
// 停用的同时必须清掉 push_token：只置 is_active=false 会让这行继续留着一份有效的
// 推送凭据，而"设备行留着有效 token"正是「登出不下线设备」那个 bug 的形态。
// 所有停用设备的地方共用这里，避免将来加字段时漏掉其中一处。
func deactivateDeviceParams(now time.Time) orm.Params {
	return orm.Params{
		"is_active":  false,
		"push_token": "",
		"voip_token": "",
		"call_push":  0,
		"updated_at": now,
	}
}

// releasePushTokenFromOtherDevices 把 owner 刚写入的推送 token 从其他所有设备行上摘掉，包括同账号的行。
//
// push_token 是物理设备级的凭据（APNs token / 极光 regid），同一时刻只能属于一个登录账号。
// 用户 A 登出时后端不一定收到通知（客户端被动退出那条路径不通知后端），A 的设备行会留着
// is_active=true 和有效 token；B 随后在同一台手机登录，同一个 token 就同时挂在 A、B 两行上，
// 于是发给 A 的推送会弹在 B 的锁屏上，带联系人名和消息预览。
// 同账号两行持同一个 token（手机升级后旧版行还在）则会推两次。
//
// 必须与写入 token 在同一事务里、并且在写入之后调用：两个请求同时写同一个 token 时，
// 各自先写自己的行再锁其他行，数据库会让其中一个等待或回滚，不会两行都留下。
//
// ⚠️ 覆盖范围有个边界：释放是由"B 上报了非空 token"触发的。B 拒绝通知权限、
// 或 iOS 冷启动走空注册（要等约 10 秒补传）期间，A 的设备行还在，推送仍会投到这台机器。
// 客户端登出时主动调 /devices/:type/deactivate 就是为了关掉这段窗口，两者缺一不可。
//
// ⚠️ 空 token 必须直接返回：devices 里冷启动尚未拿到 token 的行 push_token 都是空串，
// 拿空串去匹配会把线上所有这类设备一起停用。
//
// 归属校验说明：服务端无法证明某个 token 真的属于发起请求的那台设备，所以这里以
// 客户端自报的 token 为准。代价是已知他人 token 的人能把对方设备摘掉（对方下次冷启动
// 重新上报即可恢复）；收益是堵住"推送投到别人锁屏"这条确定会发生的泄露。
// APNs/FCM token 是不可枚举的随机值，且正常只有持有该设备的人知道，故取后者。
func releasePushTokenFromOtherDevices(tx orm.TxOrmer, owner *Device, pushToken string) error {
	pushToken = strings.TrimSpace(pushToken)
	if pushToken == "" {
		return nil
	}

	// FOR UPDATE 读的是最新数据而不是快照，能看到并发请求刚写入的行。
	// 顺带取出被摘掉的是谁：日志里有原账号 id，以后排查"我怎么收不到推送了"能直接定位。
	var previous []*Device
	if _, err := tx.Raw(`SELECT id, user_id, device_type FROM devices WHERE push_token = ? AND id <> ? FOR UPDATE`,
		pushToken, owner.ID).QueryRows(&previous); err != nil && err != orm.ErrNoRows {
		return err
	}
	if len(previous) == 0 {
		return nil
	}

	ids := make([]int64, 0, len(previous))
	for _, d := range previous {
		ids = append(ids, d.ID)
	}
	now := time.Now()
	if _, err := tx.QueryTable(new(Device).TableName()).
		Filter("id__in", ids).
		Update(clearPushTokenParams(now)); err != nil {
		return err
	}
	// 只有旧版行跟着停用。新版行停用就会从登录设备列表里消失，而它的 token 仍然有效：
	// 用另一个账号上报同一个推送 token，就能让一台设备隐身。
	if _, err := tx.QueryTable(new(Device).TableName()).
		Filter("id__in", ids).
		Filter("install_id__isnull", true).
		Update(deactivateDeviceParams(now)); err != nil {
		return err
	}

	for _, d := range previous {
		logs.Info("[Device] 推送 token 已从 userID=%d 的 %s 设备转移到 userID=%d，原设备停止接收推送",
			d.UserID, d.DeviceType, owner.UserID)
	}
	return nil
}

// DeactivateDevice 旧版客户端停用设备（按 user_id + device_type 定位旧版行），并清掉 push_token。
// 客户端登出时调它，让这台机器立刻停止接收本账号的推送，不必等下一个账号登录。
func DeactivateDevice(userID int64, deviceType string) error {
	_, err := legacyDeviceQuery(orm.NewOrm(), userID, deviceType).
		Update(deactivateDeviceParams(time.Now()))

	return err
}

// DeactivateInstallDevice 停用新版设备（按 user_id + install_id 定位），并清掉 push_token。
// 同一条更新里 session_version 加一：停用的行不出现在登录设备列表里，它的 token 必须同时全部失效，
// 否则设备能从列表里隐身却继续登录。重新登录时会按新的 session_version 签发 token。
//
// 只在 session_version 仍等于 deviceVersion（登出那个 token 的 dv）时才改，返回是否真的停用了。
// 同一对 token 的两次登出可能都先通过校验，迟到的那次不能停用期间重新登录的会话。
//
// forgetIdentity 为 true 表示这台设备会删掉本机密钥，同一条更新里清空 identity_fp，重新登录要重新授权。
func DeactivateInstallDevice(userID int64, installID string, deviceVersion int, forgetIdentity bool) (bool, error) {
	params := deactivateDeviceParams(time.Now())
	params["session_version"] = orm.ColValue(orm.ColAdd, 1)
	if forgetIdentity {
		params["identity_fp"] = ""
	}
	affected, err := orm.NewOrm().QueryTable(new(Device).TableName()).
		Filter("user_id", userID).
		Filter("install_id", installID).
		Filter("session_version", deviceVersion).
		Update(params)
	if err != nil || affected == 0 {
		return false, err
	}
	// 删除失败时函数内已告警，不算停用失败：库里已经改好，旧 token 最多再有效一个缓存 TTL
	_ = InvalidateDeviceSessionCache(userID, installID)
	return true, nil
}

// UpdateUserLastActiveAt 更新用户最后活跃时间（写入 last_login_at 字段）
func UpdateUserLastActiveAt(userID int64) error {
	o := orm.NewOrm()
	now := time.Now()
	_, err := o.QueryTable(new(User).TableName()).
		Filter("id", userID).
		Update(orm.Params{
			"last_login_at": now,
			"updated_at":    now,
		})
	return err
}

// ==================== token_version（改密码后作废旧 token）====================

const userTokenVersionCachePrefix = "user:tv:"

// userTokenVersionCacheTTL 刻意设得很短，不要调大。
// cache-aside 存在读回写覆盖竞态：请求 A ①Get 未命中 → ②SELECT 读到旧 tv →
// （其间改密码执行 ③UPDATE tv+1、④DEL 缓存）→ A 才 ⑤把旧 tv 写回缓存。
// "先 UPDATE 再删缓存"拦不住这种「在 ③ 之前读、在 ④ 之后写」的并发请求；
// 一旦命中，旧 token 会继续有效整整一个 TTL —— 所以 TTL 就是作废延迟的上限。
// 改密码常是账号被盗后的应急动作，故把最坏情况压到 60 秒。
// 命中率几乎不受影响：每个请求都会调用，活跃用户始终命中。
const userTokenVersionCacheTTL = 60 * time.Second

func userTokenVersionCacheKey(userID int64) string {
	return fmt.Sprintf("%s%d", userTokenVersionCachePrefix, userID)
}

// GetUserTokenVersion 查用户当前 token_version，带 Redis 缓存（每请求都会调用）。
// 缓存未命中或 Redis 异常时回落到数据库查询。
func GetUserTokenVersion(userID int64) (int, error) {
	cacheKey := userTokenVersionCacheKey(userID)

	if cached, err := redis.RDB().Get(cacheKey); err == nil && cached != "" {
		if tv, convErr := strconv.Atoi(cached); convErr == nil {
			return tv, nil
		}
	}

	var tv int
	err := orm.NewOrm().Raw("SELECT token_version FROM users WHERE id = ?", userID).QueryRow(&tv)
	if err != nil {
		return 0, err
	}

	if setErr := redis.RDB().Set(cacheKey, strconv.Itoa(tv), userTokenVersionCacheTTL); setErr != nil {
		logs.Warn("[TokenVersion] 写缓存失败: userID=%d error=%v", userID, setErr)
	}
	return tv, nil
}

// ErrTokenVersionCacheNotInvalidated 密码与 token_version 已成功写库，但缓存删除失败。
// 语义是"改密码成功，但旧 token 的作废会延迟最多一个 userTokenVersionCacheTTL"，
// 调用方应继续正常返回新 token 并记录告警，不要当成整体失败——密码已经改了，回滚不了。
var ErrTokenVersionCacheNotInvalidated = errors.New("token_version 缓存删除失败，旧 token 最多再有效一个缓存 TTL")

// ErrPasswordChanged 读取之后密码被别处改过（或用户不存在），SetUserPassword 没有写入
var ErrPasswordChanged = errors.New("密码已被别处修改")

// InvalidateUserTokenVersionCache 删除缓存，必须在改密码后立即调用，
// 否则旧 token 在缓存 TTL 内仍能通过校验。
// 返回 error 让调用方能感知作废是否真的生效：删除失败时旧 token 最长还能再用
// 一个 userTokenVersionCacheTTL，调用方应据此提示用户，而不是静默当作成功。
func InvalidateUserTokenVersionCache(userID int64) error {
	if _, err := redis.RDB().Del(userTokenVersionCacheKey(userID)); err != nil {
		logs.Warn("[TokenVersion] 删除缓存失败: userID=%d error=%v", userID, err)
		return err
	}
	return nil
}

// ==================== session_version（移除设备后作废它的 token）====================

const deviceSessionCachePrefix = "device_sv:"

// deviceSessionCacheTTL 与 userTokenVersionCacheTTL 同值同理：它是作废延迟的上限，不要调大
const deviceSessionCacheTTL = userTokenVersionCacheTTL

func deviceSessionCacheKey(userID int64, installID string) string {
	return fmt.Sprintf("%s%d:%s", deviceSessionCachePrefix, userID, installID)
}

// GetDeviceSessionVersion 查设备当前 session_version，带 Redis 缓存（每请求都会调用）。
// 设备行不存在返回 ErrDeviceNotFound，调用方必须拒绝；其他错误按查询失败处理。
func GetDeviceSessionVersion(userID int64, installID string) (int, error) {
	cacheKey := deviceSessionCacheKey(userID, installID)

	if cached, err := redis.RDB().Get(cacheKey); err == nil && cached != "" {
		if sv, convErr := strconv.Atoi(cached); convErr == nil {
			return sv, nil
		}
	}

	var sv int
	err := orm.NewOrm().Raw("SELECT session_version FROM devices WHERE user_id = ? AND install_id = ?", userID, installID).QueryRow(&sv)
	if err == orm.ErrNoRows {
		return 0, ErrDeviceNotFound
	}
	if err != nil {
		return 0, err
	}

	if setErr := redis.RDB().Set(cacheKey, strconv.Itoa(sv), deviceSessionCacheTTL); setErr != nil {
		logs.Warn("[DeviceSession] 写缓存失败: userID=%d error=%v", userID, setErr)
	}
	return sv, nil
}

// InvalidateDeviceSessionCache 删除 session_version 缓存。
// 顺序不能反：必须先提交 session_version 的修改，再调这里，原因见 SetUserPassword 里的注释。
// 返回 error 表示缓存没删掉，旧 token 最多再有效一个 deviceSessionCacheTTL；库里已经改好，不要当作失败回滚。
func InvalidateDeviceSessionCache(userID int64, installID string) error {
	if _, err := redis.RDB().Del(deviceSessionCacheKey(userID, installID)); err != nil {
		logs.Warn("[DeviceSession] 删除缓存失败: userID=%d error=%v", userID, err)
		return err
	}
	return nil
}

// GetUserLastSeenAt 获取用户最后在线时间
// 优先取 devices 表最新的 last_seen_at，兜底用 users 表的 last_login_at
func GetUserLastSeenAt(userID int64) *time.Time {
	type Row struct {
		LastSeen *time.Time `orm:"column(last_seen)"`
	}
	var row Row
	o := orm.NewOrm()
	err := o.Raw("SELECT MAX(last_seen_at) AS last_seen FROM devices WHERE user_id = ?", userID).QueryRow(&row)
	if err == nil && row.LastSeen != nil {
		return row.LastSeen
	}

	user, err := GetUserByID(userID)
	if err == nil && user != nil && user.LastLoginAt != nil {
		return user.LastLoginAt
	}
	return nil
}
