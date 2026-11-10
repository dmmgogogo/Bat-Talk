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

// Claims JWT 声明
// TokenVersion 对应 users.token_version，改密码后自增以作废旧 token。
// 改动前签发的老 token 没有 tv 字段，反序列化后为 0，与新列默认值 0 相等，因此不受影响。
type Claims struct {
	UserID       int64  `json:"user_id"`
	DeviceID     string `json:"device_id"`
	TokenVersion int    `json:"tv"`
	jwt.RegisteredClaims
}

// GenerateToken 生成 JWT token
func GenerateToken(userID int64, deviceID string, tokenVersion int) (string, error) {
	if len(jwtSecret) == 0 {
		return "", errors.New("jwt secret not initialized")
	}
	expirationTime := time.Now().Add(AccessTokenTTL)
	claims := &Claims{
		UserID:       userID,
		DeviceID:     deviceID,
		TokenVersion: tokenVersion,
		RegisteredClaims: jwt.RegisteredClaims{
			ExpiresAt: jwt.NewNumericDate(expirationTime),
			IssuedAt:  jwt.NewNumericDate(time.Now()),
		},
	}

	token := jwt.NewWithClaims(jwt.SigningMethodHS256, claims)
	return token.SignedString(jwtSecret)
}

// GenerateRefreshToken 生成刷新 token
func GenerateRefreshToken(userID int64, deviceID string, tokenVersion int) (string, error) {
	if len(jwtSecret) == 0 {
		return "", errors.New("jwt secret not initialized")
	}
	expirationTime := time.Now().Add(RefreshTokenTTL)
	claims := &Claims{
		UserID:       userID,
		DeviceID:     deviceID,
		TokenVersion: tokenVersion,
		RegisteredClaims: jwt.RegisteredClaims{
			ExpiresAt: jwt.NewNumericDate(expirationTime),
			IssuedAt:  jwt.NewNumericDate(time.Now()),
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
