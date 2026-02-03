package dto

// ============= 发送短信 =============

// SendSMSReq 发送短信验证码请求
type SendSMSReq struct {
	PhoneNumber string `json:"phone_number" valid:"Required;Mobile"`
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
	PhoneNumber string `json:"phone_number" valid:"Required;Mobile"`
}

// RegisterResp 用户注册响应
type RegisterResp struct {
	VerificationID int64  `json:"verification_id"`
	ExpiresIn      int    `json:"expires_in"` // 秒
	Message        string `json:"message"`
}

// ============= 验证短信 =============

// VerifySMSReq 验证短信验证码请求
type VerifySMSReq struct {
	PhoneNumber string `json:"phone_number" valid:"Required;Mobile"`
	Code        string `json:"code" valid:"Required;Length(6)"`
	Username    string `json:"username" valid:"Required;MinSize(2);MaxSize(50)"`
}

// VerifySMSResp 验证短信响应（注册成功）
type VerifySMSResp struct {
	UserID       int64  `json:"user_id"`
	Token        string `json:"token"`
	RefreshToken string `json:"refresh_token"`
	ExpiresIn    int64  `json:"expires_in"` // 秒
}

// ============= 登录 =============

// LoginReq 用户登录请求
type LoginReq struct {
	PhoneNumber string `json:"phone_number" valid:"Required;Mobile"`
	Code        string `json:"code" valid:"Required;Length(6)"`
}

// LoginResp 用户登录响应
type LoginResp struct {
	UserID       int64  `json:"user_id"`
	Token        string `json:"token"`
	RefreshToken string `json:"refresh_token"`
	ExpiresIn    int64  `json:"expires_in"` // 秒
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

// UpdateProfileReq 更新个人资料请求
type UpdateProfileReq struct {
	Username  string `json:"username" valid:"MinSize(2);MaxSize(50)"`
	AvatarURL string `json:"avatar_url"`
	Signature string `json:"signature" valid:"MaxSize(200)"`
}
