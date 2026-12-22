package dto

// ============= 设备号 =============

// 登录后的授权状态，见 docs/multi-device-implementation.md 1.2
const (
	AuthStateFull    = "full"    // 正式
	AuthStatePending = "pending" // 待授权，只能调用少数接口
)

// DeviceInfoReq 登录、注册、换设备号时上报的设备信息。旧版客户端不传，按 default-device 处理。
type DeviceInfoReq struct {
	DeviceID   string `json:"device_id"`   // 32 位小写十六进制
	DeviceType string `json:"device_type"` // ios, android, macos, windows；传了 device_id 就必填
	DeviceName string `json:"device_name"` // 可选，超过 100 个字符截断
}

// DeviceSessionReq 旧版 token 换成带设备号的 token 的请求，device_id 必填
type DeviceSessionReq struct {
	DeviceInfoReq
}

// DeviceSessionResp 换设备号响应
type DeviceSessionResp struct {
	Token        string `json:"token"`
	RefreshToken string `json:"refresh_token"`
	ExpiresIn    int64  `json:"expires_in"` // 秒
	DeviceID     string `json:"device_id"`
	AuthState    string `json:"auth_state"` // 恒为 full
}

// ============= 口算验证 =============

// MathChallengeReq 获取口算题请求
type MathChallengeReq struct {
	PhoneNumber string `json:"phone_number" valid:"Required"`
	Scene       string `json:"scene"` // register, login
}

// MathChallengeResp 口算题响应
type MathChallengeResp struct {
	Problem   string `json:"problem"`    // 如 "3 + 5 = ?"
	MathToken string `json:"math_token"` // 提交时与 answer 一起回传
}

// ============= 发送短信 =============

// SendSMSReq 发送短信验证码请求
type SendSMSReq struct {
	PhoneNumber string `json:"phone_number" valid:"Required"`
	CodeType    string `json:"code_type"` // register, login, reset_password
}

// SendSMSResp 发送短信验证码响应
type SendSMSResp struct {
	SMSID     int64  `json:"sms_id"`
	ExpiresAt int64  `json:"expires_at"` // Unix 时间戳
	Message   string `json:"message"`
}

// ============= 注册 =============

// RegisterReq 用户注册请求（第一步：发送验证码）
type RegisterReq struct {
	PhoneNumber string `json:"phone_number" valid:"Required"`
}

// RegisterResp 用户注册响应
type RegisterResp struct {
	VerificationID int64  `json:"verification_id"`
	ExpiresIn      int    `json:"expires_in"` // 秒
	Message        string `json:"message"`
}

// ============= 验证短信 =============

// VerifySMSReq 验证请求（口算答案 + math_token，完成注册）
type VerifySMSReq struct {
	PhoneNumber string `json:"phone_number" valid:"Required"`
	Username    string `json:"username" valid:"Required;MinSize(6);MaxSize(50)"`
	Answer      int    `json:"answer"`                      // 口算答案
	MathToken   string `json:"math_token" valid:"Required"` // 获取口算题时下发的 token
	Password    string `json:"password"`                    // 登录密码（注册必填，强度校验在 controller 手写）
	DeviceInfoReq
}

// VerifySMSResp 验证短信响应（注册成功）
type VerifySMSResp struct {
	UserID       int64  `json:"user_id"`
	Token        string `json:"token"`
	RefreshToken string `json:"refresh_token"`
	ExpiresIn    int64  `json:"expires_in"`   // 秒
	HasPassword  bool   `json:"has_password"` // 账号是否已设置登录密码，供客户端决定是否弹设置密码页
	DeviceID     string `json:"device_id"`    // token 里的设备号，旧版客户端为 default-device
	AuthState    string `json:"auth_state"`   // full 或 pending
}

// ============= 登录 =============

// LoginReq 用户登录请求（口算答案 + math_token + 密码）
type LoginReq struct {
	PhoneNumber string `json:"phone_number" valid:"Required"`
	Answer      int    `json:"answer"`                      // 口算答案
	MathToken   string `json:"math_token" valid:"Required"` // 获取口算题时下发的 token
	Password    string `json:"password"`                    // 登录密码（老用户尚未设置密码时可为空）
	DeviceInfoReq
}

// LoginResp 用户登录响应
type LoginResp struct {
	UserID       int64  `json:"user_id"`
	Token        string `json:"token"`
	RefreshToken string `json:"refresh_token"`
	ExpiresIn    int64  `json:"expires_in"`   // 秒
	HasPassword  bool   `json:"has_password"` // 账号是否已设置登录密码，false 时客户端应弹出设置密码页
	DeviceID     string `json:"device_id"`    // token 里的设备号，旧版客户端为 default-device
	AuthState    string `json:"auth_state"`   // full 或 pending
}

// ============= 刷新 Token =============

// RefreshTokenReq 刷新 Token 请求
type RefreshTokenReq struct {
	RefreshToken string `json:"refresh_token" valid:"Required"`
}

// RefreshTokenResp 刷新 Token 响应
type RefreshTokenResp struct {
	Token     string `json:"token"`
	ExpiresIn int64  `json:"expires_in"` // 秒
}

// ============= 登出 =============

// LogoutReq 登出请求
// access token 从 Authorization 头取，refresh_token 只能由客户端送进来。
// 该字段可选：老客户端（App Store 历史版本 / Shorebird 热更旧包）不带 body，
// 此时只作废 access token，行为与改动前完全一致。
type LogoutReq struct {
	RefreshToken string `json:"refresh_token"`
	// ForgetIdentity 客户端登出时会删掉本机密钥（桌面主动登出）：这台设备重新登录后要重新授权
	ForgetIdentity bool `json:"forget_identity"`
}

// ============= 设置/修改密码 =============

// SetPasswordReq 设置或修改密码请求
// 账号尚未设置密码时（老用户首次设置）忽略 OldPassword；已有密码时 OldPassword 必填。
type SetPasswordReq struct {
	OldPassword string `json:"old_password"`
	NewPassword string `json:"new_password"`
}

// SetPasswordResp 设置密码响应
// 设置密码会自增 token_version 作废所有旧 token（含当前设备），
// 因此必须返回新 token，客户端要立即替换本地存储，否则会被踢下线。
type SetPasswordResp struct {
	Token        string `json:"token"`
	RefreshToken string `json:"refresh_token"`
	ExpiresIn    int64  `json:"expires_in"` // 秒
}

// ============= 用户信息 =============

// UserInfoResp 用户信息响应
type UserInfoResp struct {
	ID          int64  `json:"id"`
	PhoneNumber string `json:"phone_number"`
	Username    string `json:"username"`
	AvatarURL   string `json:"avatar_url"`
	Status      string `json:"status"`
	Signature   string `json:"signature"`
}

// UserProfileResp 用户个人资料响应
type UserProfileResp struct {
	UserID              int64   `json:"user_id"`
	Username            string  `json:"username"`
	Nickname            string  `json:"nickname"`
	EmojiStatus         string  `json:"emoji_status"`
	AvatarURL           string  `json:"avatar_url"`
	PhoneNumber         string  `json:"phone_number"`
	CreatedAt           int64   `json:"created_at"`
	LastLoginAt         int64   `json:"last_login_at"`
	VIP                 int     `json:"vip"`
	SupportTotalAmount  float64 `json:"support_total_amount"`
	SupportLevel        int     `json:"support_level"`
	NotificationPreview bool    `json:"notification_preview"`
	HasPassword         bool    `json:"has_password"` // 账号是否已设置登录密码，false 时客户端应引导用户设置
}

// UpdateProfileReq 更新个人资料请求
type UpdateProfileReq struct {
	Nickname            *string `json:"nickname"`
	AvatarURL           *string `json:"avatar_url"`
	EmojiStatus         *string `json:"emoji_status"`
	NotificationPreview *bool   `json:"notification_preview"`
}

// ============= 删除账号 =============

// DeleteAccountReq 删除账号请求
type DeleteAccountReq struct {
	Confirmation string `json:"confirmation" valid:"Required"` // 必须输入 "DELETE" 确认
}

// VerifyIOSSupportReq iOS 支付验单请求
type VerifyIOSSupportReq struct {
	ProductID     string `json:"product_id" valid:"Required"`
	TransactionID string `json:"transaction_id" valid:"Required"`
	ReceiptData   string `json:"receipt_data" valid:"Required"`
}

// VerifyIOSSupportResp iOS 支付验单响应
type VerifyIOSSupportResp struct {
	SupportTotalAmount float64 `json:"support_total_amount"`
	SupportLevel       int     `json:"support_level"`
	Amount             float64 `json:"amount"`
	TransactionID      string  `json:"transaction_id"`
}
