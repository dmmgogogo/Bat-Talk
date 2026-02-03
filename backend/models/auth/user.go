package auth

import (
	"time"

	"github.com/beego/beego/v2/client/orm"
)

func init() {
	// 注册认证相关模型
	orm.RegisterModel(
		new(User),
		new(Device),
		new(SMSCode),
	)
}

// User 用户模型
type User struct {
	ID          int64      `orm:"pk;auto;column(id)" json:"id"`
	PhoneNumber string     `orm:"column(phone_number);size(20);unique;index" json:"phone_number"`
	Username    string     `orm:"column(username);size(50);unique;index" json:"username"`
	Nickname    string     `orm:"column(nickname);size(100);null" json:"nickname"`
	AvatarURL   string     `orm:"column(avatar_url);size(500);null" json:"avatar_url"`
	PublicKey   string     `orm:"column(public_key);type(text);null" json:"public_key"`
	CreatedAt   time.Time  `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
	UpdatedAt   time.Time  `orm:"column(updated_at);auto_now;type(datetime)" json:"updated_at"`
	LastLoginAt *time.Time `orm:"column(last_login_at);null;type(datetime)" json:"last_login_at,omitempty"`
	IsActive    bool       `orm:"column(is_active);default(true)" json:"is_active"`
	DeletedAt   *time.Time `orm:"column(deleted_at);null;type(datetime)" json:"deleted_at,omitempty"`
}

func (u *User) TableName() string {
	return "users"
}

// Device 设备模型
type Device struct {
	ID           int64     `orm:"pk;auto;column(id)" json:"id"`
	UserID       int64     `orm:"column(user_id);index" json:"user_id"`
	DeviceID     string    `orm:"column(device_id);size(100);unique" json:"device_id"`
	DeviceName   string    `orm:"column(device_name);size(100)" json:"device_name"`
	DeviceType   string    `orm:"column(device_type);size(50)" json:"device_type"`
	OSVersion    string    `orm:"column(os_version);size(50);null" json:"os_version"`
	AppVersion   string    `orm:"column(app_version);size(50);null" json:"app_version"`
	IsActive     bool      `orm:"column(is_active);default(true)" json:"is_active"`
	LastActiveAt time.Time `orm:"column(last_active_at);type(datetime)" json:"last_active_at"`
	CreatedAt    time.Time `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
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

// ==================== User 业务方法 ====================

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

// GetUserByPhoneNumber 根据手机号获取用户
func GetUserByPhoneNumber(phoneNumber string) (*User, error) {
	o := orm.NewOrm()

	user := &User{}
	err := o.QueryTable(new(User).TableName()).
		Filter("phone_number", phoneNumber).
		Filter("deleted_at__isnull", true).
		One(user)

	if err != nil {
		return nil, err
	}

	return user, nil
}

// CreateUser 创建用户
func CreateUser(phoneNumber, username string) (*User, error) {
	o := orm.NewOrm()

	user := &User{
		PhoneNumber: phoneNumber,
		Username:    username,
		IsActive:    true,
		CreatedAt:   time.Now(),
		UpdatedAt:   time.Now(),
	}

	id, err := o.Insert(user)
	if err != nil {
		return nil, err
	}

	user.ID = id
	return user, nil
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
