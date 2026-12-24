// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package utils

import (
	"errors"
	"fmt"
	"os"
	"time"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
	"github.com/golang-jwt/jwt/v4"
)

// jwtSecret JWT 签名密钥，由 InitJWTSecret() 在启动时从环境变量/配置加载。
// 未初始化前为 nil，签名/校验会失败（fail-closed）。
var jwtSecret []byte

// placeholderSecret 占位密钥，检测到时视为"未配置"，拒绝启动。
const placeholderSecret = "your-secret-key-change-this-in-production"

// InitJWTSecret 从环境变量 JWT_SECRET 或 app.conf 的 jwt_secret 加载签名密钥。
// 优先级：环境变量 > 配置文件。未配置或仍为占位值时直接 panic，拒绝以不安全状态启动。
// 必须在 main() 早期、web.Run() 之前调用。
func InitJWTSecret() {
	secret := os.Getenv("JWT_SECRET")
	if secret == "" {
		secret, _ = web.AppConfig.String("jwt_secret")
	}

	if secret == "" || secret == placeholderSecret {
		logs.Emergency("JWT secret 未配置：请设置环境变量 JWT_SECRET 或 conf/app.conf 的 jwt_secret（强随机值，≥32 字节）")
		panic("missing or insecure JWT secret")
	}
	if len(secret) < 32 {
		logs.Warn("JWT secret 长度不足 32 字节，安全性偏弱，建议使用更长的随机密钥")
	}

	jwtSecret = []byte(secret)
}

const (
	// AccessTokenTTL 访问令牌有效期（前端当前未实现 refresh 流程，故适当延长）
	AccessTokenTTL = 30 * 24 * time.Hour
	// RefreshTokenTTL 刷新令牌有效期
	RefreshTokenTTL = 180 * 24 * time.Hour
)

// DefaultDeviceID 旧版客户端 token 里的设备号。旧版不传设备号，所有手机共用这一个。
const DefaultDeviceID = "default-device"

// TokenStatePending Claims.State 的取值：待授权。缺省或 0 表示正式。
const TokenStatePending = 1

// Claims JWT 声明
// TokenVersion 对应 users.token_version，改密码后自增以作废旧 token。
// 改动前签发的老 token 没有 tv 字段，反序列化后为 0，与新列默认值 0 相等，因此不受影响。
type Claims struct {
	UserID       int64  `json:"user_id"`
	DeviceID     string `json:"device_id"`
	TokenVersion int    `json:"tv"`
	// DeviceVersion 签发时设备行的 session_version，单独下线一台设备靠它作废。default-device 的 token 不写。
	DeviceVersion int `json:"dv,omitempty"`
	// State 为 TokenStatePending 表示待授权，用 IsPending() 判断。
	State int `json:"st,omitempty"`
	// MustChangePassword 用一次性密码登录签发的，改密码之前只能调用少数接口。
	// 写在 token 里就够：重置密码和改密码都会让 token_version 加一，标记不会过时。
	MustChangePassword bool `json:"mc,omitempty"`
	// Type 是 tokenTypeAccess 或 tokenTypeRefresh。2026-12 之前签发的没有这个字段，用 IsRefresh() 判断。
	Type string `json:"typ,omitempty"`
	jwt.RegisteredClaims
}

const (
	tokenTypeAccess  = "access"
	tokenTypeRefresh = "refresh"
)

// IsRefresh 是否 refresh token，只有它能续期。没有类型字段的旧 token 看签发时的有效期：
// 比 access token 的长就是。不和 RefreshTokenTTL 比相等，以后调整它不影响已经发出去的。
func (c *Claims) IsRefresh() bool {
	if c.Type != "" {
		return c.Type == tokenTypeRefresh
	}
	return c.IssuedAt != nil && c.ExpiresAt != nil && c.ExpiresAt.Sub(c.IssuedAt.Time) > AccessTokenTTL
}

// IsPending 是否待授权 token
func (c *Claims) IsPending() bool {
	return c.State != 0
}

// IsLegacyDevice 是否旧版客户端的 token（设备号为 default-device）
func (c *Claims) IsLegacyDevice() bool {
	return c.DeviceID == DefaultDeviceID
}

// TokenParams 签发 token 的参数。重签时必须带上原 token 的 DeviceID、DeviceVersion 和 State，
// 漏掉会让设备掉线，或把待授权 token 变成正式的。
type TokenParams struct {
	UserID        int64
	DeviceID      string
	TokenVersion  int // users.token_version
	DeviceVersion int // devices.session_version，default-device 会被忽略
	State         int // 0 正式，TokenStatePending 待授权
	// MustChangePassword 账号当前是一次性密码（users.must_change_password）
	MustChangePassword bool
}

// GenerateToken 生成 JWT token
func GenerateToken(p TokenParams) (string, error) {
	return signToken(p, tokenTypeAccess, AccessTokenTTL)
}

// GenerateRefreshToken 生成刷新 token
func GenerateRefreshToken(p TokenParams) (string, error) {
	return signToken(p, tokenTypeRefresh, RefreshTokenTTL)
}

func signToken(p TokenParams, tokenType string, ttl time.Duration) (string, error) {
	if len(jwtSecret) == 0 {
		return "", errors.New("jwt secret not initialized")
	}
	if p.DeviceID == DefaultDeviceID {
		p.DeviceVersion = 0
	}
	now := time.Now()
	claims := &Claims{
		UserID:        p.UserID,
		DeviceID:      p.DeviceID,
		TokenVersion:  p.TokenVersion,
		DeviceVersion: p.DeviceVersion,
		State:         p.State,

		MustChangePassword: p.MustChangePassword,

		Type: tokenType,
		RegisteredClaims: jwt.RegisteredClaims{
			ExpiresAt: jwt.NewNumericDate(now.Add(ttl)),
			IssuedAt:  jwt.NewNumericDate(now),
		},
	}

	token := jwt.NewWithClaims(jwt.SigningMethodHS256, claims)
	return token.SignedString(jwtSecret)
}

// AccessTokenExpiresInSeconds 返回访问令牌有效秒数
func AccessTokenExpiresInSeconds() int64 {
	return int64(AccessTokenTTL / time.Second)
}

// ParseToken 解析 JWT token
func ParseToken(tokenString string) (*Claims, error) {
	token, err := jwt.ParseWithClaims(tokenString, &Claims{}, func(token *jwt.Token) (interface{}, error) {
		// 固定签名算法为 HMAC：拒绝 alg=none 及非对称算法（RS256 等），防止算法混淆攻击
		if _, ok := token.Method.(*jwt.SigningMethodHMAC); !ok {
			return nil, fmt.Errorf("unexpected signing method: %v", token.Header["alg"])
		}
		return jwtSecret, nil
	}, jwt.WithValidMethods([]string{"HS256"}))

	if err != nil {
		return nil, err
	}

	if claims, ok := token.Claims.(*Claims); ok && token.Valid {
		// 登录 token 必须指向一个真实用户。用同一把密钥签出的其它形状的 JWT（声明里没有 user_id）
		// 反序列化后 UserID 为 0，这里不拒绝的话会被当成「用户 0」通过鉴权。
		if claims.UserID <= 0 {
			return nil, errors.New("invalid token: missing user id")
		}
		return claims, nil
	}

	return nil, errors.New("invalid token")
}
