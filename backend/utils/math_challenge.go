package utils

import (
	"errors"
	"fmt"
	"time"

	"github.com/golang-jwt/jwt/v4"
	mrand "math/rand"
)

const mathTokenExpMinutes = 5

// MathClaims 口算验证 token 的声明（answer 仅服务端签发与校验，不暴露给前端）
type MathClaims struct {
	Answer int `json:"answer"`
	jwt.RegisteredClaims
}

// GenerateMathChallenge 生成 10 以内加减乘除口算题，除法保证整除。
// 返回：题目文案（如 "3 + 5 = ?"）、正确答案、nil
func GenerateMathChallenge() (problem string, answer int) {
	a := mrand.Intn(10) + 1 // 1~10
	b := mrand.Intn(10) + 1
	switch mrand.Intn(4) {
	case 0:
		problem = fmt.Sprintf("%d + %d = ?", a, b)
		answer = a + b
	case 1:
		if a < b {
			a, b = b, a
		}
		problem = fmt.Sprintf("%d - %d = ?", a, b)
		answer = a - b
	case 2:
		problem = fmt.Sprintf("%d × %d = ?", a, b)
		answer = a * b
	default:
		// 除法：保证整除，即 a 是 b 的倍数
		if b > a {
			a, b = b, a
		}
		if b == 0 {
			b = 1
		}
		a = a * b
		problem = fmt.Sprintf("%d ÷ %d = ?", a, b)
		answer = a / b
	}
	return problem, answer
}

// SignMathToken 签发口算验证 token，内含答案与过期时间
func SignMathToken(answer int) (string, error) {
	claims := &MathClaims{
		Answer: answer,
		RegisteredClaims: jwt.RegisteredClaims{
			ExpiresAt: jwt.NewNumericDate(time.Now().Add(mathTokenExpMinutes * time.Minute)),
			IssuedAt:  jwt.NewNumericDate(time.Now()),
		},
	}
	token := jwt.NewWithClaims(jwt.SigningMethodHS256, claims)
	return token.SignedString(jwtSecret)
}

// VerifyMathToken 校验口算 token，返回答案；无效或过期返回错误
func VerifyMathToken(tokenString string) (answer int, err error) {
	token, err := jwt.ParseWithClaims(tokenString, &MathClaims{}, func(token *jwt.Token) (interface{}, error) {
		return jwtSecret, nil
	})
	if err != nil {
		return 0, err
	}
	claims, ok := token.Claims.(*MathClaims)
	if !ok || !token.Valid {
		return 0, errors.New("invalid math token")
	}
	return claims.Answer, nil
}
