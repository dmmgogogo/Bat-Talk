package auth

import (
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"std-library-slim/redis"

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
}

func (u *User) TableName() string {
	return "users"
}

// Device 设备模型
// 唯一键为 (user_id, device_type)，同一用户的 iOS / Android 各一条记录
// ⚠️ last_seen_at 语义为"用户级最后活跃时间"（WebSocket 层无法区分 device_type，
// 连接/断开时会统一刷新同一 user_id 下所有记录）。若需真正的设备级在线状态，
// 需在 JWT Claims 及 WebSocket Client 中传递 device_type。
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
// 返回 ErrTokenVersionCacheNotInvalidated 时密码已经改成功，只是缓存没删掉，
// 调用方不要当作失败回滚，见该错误的注释。
func SetUserPassword(userID int64, passwordHash string) (int, error) {
	o := orm.NewOrm()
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
		SET password_hash = ?, password_set_at = ?, token_version = LAST_INSERT_ID(token_version + 1), updated_at = ?
		WHERE id = ?`, passwordHash, now, now, userID).Exec()
	if err != nil {
		return 0, err
	}

	newTV64, err := res.LastInsertId()
	if err != nil || newTV64 <= 0 {
		// 异常路径：驱动没带回 last_insert_id，或 WHERE 没命中任何行（用户不存在）。
		// 回退查询一次：命中不到行时 QueryRow 返回 ErrNoRows，如实向上报错。
		logs.Warn("[SetUserPassword] 未取到自增后的 token_version，回退查询: userID=%d error=%v", userID, err)
		var fallbackTV int
		if qErr := o.Raw("SELECT token_version FROM users WHERE id = ?", userID).QueryRow(&fallbackTV); qErr != nil {
			return 0, qErr
		}
		newTV64 = int64(fallbackTV)
	}
	newTV := int(newTV64)

	// 顺序不能反：必须"先 UPDATE 自增、再删缓存"。
	// 若先删缓存再 UPDATE，两步之间的请求会把旧 token_version 重新写回缓存，
	// 旧 token 将在整个缓存 TTL 内继续有效。
	if err := InvalidateUserTokenVersionCache(userID); err != nil {
		return newTV, ErrTokenVersionCacheNotInvalidated
	}
	return newTV, nil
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
	o := orm.NewOrm()

	user := &User{ID: userID}
	err := o.Read(user)
	if err != nil {
		return err
	}

	now := time.Now()
	ts := now.Unix()

	// 匿名化个人数据
	user.PhoneNumber = fmt.Sprintf("deleted_%d_%d", userID, ts)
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

	// 必须在 UPDATE 之后删缓存（顺序同 SetUserPassword），否则旧 token 还能在一个缓存 TTL 内通过校验。
	// 删除失败只告警不失败：账号已经注销了，回滚不了，最坏是旧 token 多有效一个 TTL（60 秒）。
	if err := InvalidateUserTokenVersionCache(userID); err != nil {
		logs.Warn("[SoftDeleteUser] token_version 缓存未失效，旧 token 短时间内仍可能有效: userID=%d error=%v", userID, err)
	}

	// 停用所有设备
	_, _ = o.QueryTable(new(Device).TableName()).
		Filter("user_id", userID).
		Update(deactivateDeviceParams(now))

	return nil
}

// AddSupportByTransaction 累加赞助金额（按 transaction_id 幂等）
func AddSupportByTransaction(userID int64, platform, productID, transactionID string, amount float64, receiptData string) (*User, bool, error) {
	o := orm.NewOrm()

	// 幂等检查
	exist := &SupportOrder{}
	err := o.QueryTable(new(SupportOrder).TableName()).
		Filter("transaction_id", transactionID).
		One(exist)
	if err == nil {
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

	user := &User{ID: userID}
	if err := tx.Read(user); err != nil {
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

// ==================== SMSCode 业务方法 ====================

// CreateSMSCode 创建短信验证码
func CreateSMSCode(phoneNumber, code, codeType string, expiresAt time.Time) (*SMSCode, error) {
	o := orm.NewOrm()

	smsCode := &SMSCode{
		PhoneNumber: phoneNumber,
		Code:        code,
		CodeType:    codeType,
		ExpiresAt:   expiresAt,
		CreatedAt:   time.Now(),
	}

	id, err := o.Insert(smsCode)
	if err != nil {
		return nil, err
	}

	smsCode.ID = id
	return smsCode, nil
}

// GetLatestSMSCode 获取最新的短信验证码
func GetLatestSMSCode(phoneNumber, codeType string) (*SMSCode, error) {
	o := orm.NewOrm()

	smsCode := &SMSCode{}
	err := o.QueryTable(new(SMSCode).TableName()).
		Filter("phone_number", phoneNumber).
		Filter("code_type", codeType).
		OrderBy("-created_at").
		Limit(1).
		One(smsCode)

	if err != nil {
		return nil, err
	}

	return smsCode, nil
}

// MarkSMSCodeAsUsed 标记验证码为已使用
func MarkSMSCodeAsUsed(smsCodeID int64) error {
	o := orm.NewOrm()

	now := time.Now()
	_, err := o.QueryTable(new(SMSCode).TableName()).
		Filter("id", smsCodeID).
		Update(orm.Params{
			"is_used": true,
			"used_at": now,
		})

	return err
}

// ==================== Device 业务方法 ====================

// RegisterOrUpdateDevice 注册或更新设备
// 按 (user_id, device_type) 去重：同一用户同一平台只保留一条记录
func RegisterOrUpdateDevice(userID int64, deviceID, deviceName, deviceType, pushProvider, pushToken string) (*Device, error) {
	o := orm.NewOrm()
	pushProvider = normalizePushProvider(deviceType, pushProvider)
	pushToken = strings.TrimSpace(pushToken)

	// 放在查询设备行之前：Insert（Android 首次登录就拿到 FCM token）和 Update
	// 两个分支都要覆盖。释放失败就不往下写——宁可本次注册失败让客户端重试，
	// 也不能让一个 token 同时挂在两个账号上，那会把私聊内容推到别人的锁屏。
	if err := releasePushTokenFromOtherUsers(userID, pushToken); err != nil {
		return nil, err
	}

	device := &Device{}
	err := o.QueryTable(new(Device).TableName()).
		Filter("user_id", userID).
		Filter("device_type", deviceType).
		One(device)

	now := time.Now()

	if err == orm.ErrNoRows {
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

		id, err := o.Insert(device)
		if err != nil {
			return nil, err
		}
		device.ID = id
		return device, nil
	} else if err != nil {
		return nil, err
	}

	device.DeviceID = deviceID
	device.IsActive = true
	device.UpdatedAt = now
	device.LastSeenAt = &now

	cols := []string{"DeviceID", "IsActive", "UpdatedAt", "LastSeenAt"}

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
		logs.Warn("[Device] 用户 %d 的 %s 设备上报空 push_token，保留已有 token/provider 不覆盖", userID, deviceType)
	} else {
		device.PushProvider = pushProvider
		cols = append(cols, "PushProvider")
	}

	_, err = o.Update(device, cols...)
	if err != nil {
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

// UpdateDevicePushToken 更新设备推送 token（按 user_id + device_type 定位）
func UpdateDevicePushToken(userID int64, deviceType, pushProvider, pushToken string) error {
	// 空 token 一律拒绝：这个接口的唯一用途就是写入有效 token，
	// 允许空值只会把库里已有的 token 抹掉。
	pushToken = strings.TrimSpace(pushToken)
	if pushToken == "" {
		return errors.New("push_token 不能为空")
	}

	o := orm.NewOrm()
	pushProvider = normalizePushProvider(deviceType, pushProvider)
	now := time.Now()

	// 设备行不存在时 Update 匹配 0 行且不报错，接口会回 200 —— 客户端据此认为
	// token 已落库、不再重试，实际后端一个 token 都没有。这里先确认行存在。
	// （不能用 RowsAffected 判断：MySQL 在新旧值完全相同时也返回 0 行。）
	exist := o.QueryTable(new(Device).TableName()).
		Filter("user_id", userID).
		Filter("device_type", deviceType).
		Exist()
	if !exist {
		return fmt.Errorf("设备不存在: user_id=%d device_type=%s", userID, deviceType)
	}

	// iOS 的链路是"先空注册、拿到 APNs token 后再补传"，补传走的就是这个接口，
	// 所以它和 RegisterOrUpdateDevice 一样是 token 入口，同样要先释放。
	if err := releasePushTokenFromOtherUsers(userID, pushToken); err != nil {
		return err
	}

	params := orm.Params{
		"push_token":    pushToken,
		"push_provider": pushProvider,
		"is_active":     true,
		"updated_at":    now,
		"last_seen_at":  now,
	}

	_, err := o.QueryTable(new(Device).TableName()).
		Filter("user_id", userID).
		Filter("device_type", deviceType).
		Update(params)

	return err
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

// deactivateDeviceParams 停用设备要写的字段。
// 停用的同时必须清掉 push_token：只置 is_active=false 会让这行继续留着一份有效的
// 推送凭据，而"设备行留着有效 token"正是「登出不下线设备」那个 bug 的形态。
// 三处停用设备的地方共用这里，避免将来加字段时漏掉其中一处。
func deactivateDeviceParams(now time.Time) orm.Params {
	return orm.Params{
		"is_active":  false,
		"push_token": "",
		"updated_at": now,
	}
}

// releasePushTokenFromOtherUsers 把同一个推送 token 从其他账号名下摘掉。
//
// push_token 是物理设备级的凭据（APNs token / 极光 regid），同一时刻只能属于一个登录账号。
// 用户 A 登出时后端不一定收到通知（客户端被动退出那条路径不通知后端），A 的设备行会留着
// is_active=true 和有效 token；B 随后在同一台手机登录，同一个 token 就同时挂在 A、B 两行上，
// 于是发给 A 的推送会弹在 B 的锁屏上，带联系人名和消息预览。所以每个 token 入库前先释放。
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
func releasePushTokenFromOtherUsers(userID int64, pushToken string) error {
	pushToken = strings.TrimSpace(pushToken)
	if pushToken == "" {
		return nil
	}

	o := orm.NewOrm()
	qs := o.QueryTable(new(Device).TableName()).
		Filter("push_token", pushToken).
		Exclude("user_id", userID)

	// 先查出被摘掉的是谁：日志里有原账号 id，以后排查"我怎么收不到推送了"能直接定位。
	var previous []*Device
	if _, err := qs.All(&previous, "UserID", "DeviceType"); err != nil {
		return err
	}
	if len(previous) == 0 {
		return nil
	}

	if _, err := qs.Update(deactivateDeviceParams(time.Now())); err != nil {
		return err
	}

	for _, d := range previous {
		logs.Info("[Device] 推送 token 已从 userID=%d 的 %s 设备转移到 userID=%d，原设备停止接收推送",
			d.UserID, d.DeviceType, userID)
	}
	return nil
}

// DeactivateDevice 停用设备（按 user_id + device_type 定位），并清掉 push_token。
// 客户端登出时调它，让这台机器立刻停止接收本账号的推送，不必等下一个账号登录。
func DeactivateDevice(userID int64, deviceType string) error {
	o := orm.NewOrm()

	_, err := o.QueryTable(new(Device).TableName()).
		Filter("user_id", userID).
		Filter("device_type", deviceType).
		Update(deactivateDeviceParams(time.Now()))

	return err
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
