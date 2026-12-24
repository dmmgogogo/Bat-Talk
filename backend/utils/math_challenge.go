// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package utils

import (
	"crypto/hmac"
	crand "crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"strconv"
	"time"

	"github.com/golang-jwt/jwt/v4"
	mrand "math/rand"
)

// 登录、注册已不校验口算题，本文件只为旧版客户端还能取到题而保留，旧版全部升级后整个删除。

const mathTokenExpMinutes = 5

// MathClaims 口算验证 token 的声明。只含答案的 HMAC，不含答案明文。
type MathClaims struct {
	AnswerMAC string `json:"am"`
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

// mathTokenKey 口算验证 token 的专用签名密钥，从 jwtSecret 派生，和登录 token 的密钥不是同一把。
// 口算题接口免登录，签出的 token 若和登录 token 同钥，就能通过 ParseToken 的验签。
// 每次按当前 jwtSecret 现算、不缓存：密钥在启动时才加载，测试也会直接改写 jwtSecret。
func mathTokenKey() ([]byte, error) {
	if len(jwtSecret) == 0 {
		return nil, errors.New("jwt secret not initialized")
	}
	m := hmac.New(sha256.New, jwtSecret)
	m.Write([]byte("math-challenge-token-key|v1"))
	return m.Sum(nil), nil
}

// SignMathToken 签发口算验证 token。
// token 里不放答案本身（JWT 载荷只是 base64，前端解码就能看到），只放
// HMAC(密钥, 随机数|手机号|答案)：服务端用提交的答案重算比对，脚本无法从 token 读出答案；
// 同时把 token 绑定到申请它的手机号，不能拿去给别的号用。
func SignMathToken(answer int, phone string) (string, error) {
	key, err := mathTokenKey()
	if err != nil {
		return "", err
	}
	nonce := make([]byte, 16)
	if _, err := crand.Read(nonce); err != nil {
		return "", err
	}
	id := hex.EncodeToString(nonce)
	claims := &MathClaims{
		AnswerMAC: mathAnswerMAC(id, phone, answer),
		RegisteredClaims: jwt.RegisteredClaims{
			ID:        id,
			ExpiresAt: jwt.NewNumericDate(time.Now().Add(mathTokenExpMinutes * time.Minute)),
			IssuedAt:  jwt.NewNumericDate(time.Now()),
		},
	}
	token := jwt.NewWithClaims(jwt.SigningMethodHS256, claims)
	return token.SignedString(key)
}

// ErrMathAnswerWrong 口算答案错误（token 本身有效）。
var ErrMathAnswerWrong = errors.New("wrong math answer")

// VerifyMathAnswer 校验口算 token 与答案：token 无效/过期/不属于该手机号返回普通错误，
// 答案不对返回 ErrMathAnswerWrong，通过返回 nil。
func VerifyMathAnswer(tokenString, phone string, answer int) error {
	token, err := jwt.ParseWithClaims(tokenString, &MathClaims{}, func(token *jwt.Token) (interface{}, error) {
		if _, ok := token.Method.(*jwt.SigningMethodHMAC); !ok {
			return nil, errors.New("unexpected signing method")
		}
		return mathTokenKey()
	})
	if err != nil {
		return err
	}
	claims, ok := token.Claims.(*MathClaims)
	if !ok || !token.Valid || claims.ID == "" || claims.AnswerMAC == "" {
		return errors.New("invalid math token")
	}
	if !hmac.Equal([]byte(claims.AnswerMAC), []byte(mathAnswerMAC(claims.ID, phone, answer))) {
		return ErrMathAnswerWrong
	}
	return nil
}

func mathAnswerMAC(id, phone string, answer int) string {
	m := hmac.New(sha256.New, jwtSecret)
	m.Write([]byte("math-challenge|" + id + "|" + phone + "|" + strconv.Itoa(answer)))
	return hex.EncodeToString(m.Sum(nil))
}
