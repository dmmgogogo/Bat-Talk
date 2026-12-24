// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"context"
	"crypto/ecdh"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"time"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/key"
	"secure-chat/utils"

	"secure-chat/pkg/redis"

	"github.com/beego/beego/v2/core/logs"
)

// AuthActivateController 待授权设备转正：证明这台设备持有账号当前的身份私钥。
// 规格见 docs/multi-device-implementation.md 1.5。
// ⚠️ 本文件禁止把 proof、临时私钥、token 写进日志。
type AuthActivateController struct {
	BaseController
}

const (
	activateChallengeTTL = 60 * time.Second
	// 同一设备在一个窗口内最多失败的次数
	activateMaxFailures   = 5
	activateFailureWindow = time.Hour

	activateLabel     = "BT-ACT-v1"
	activateNonceSize = 32
	activateProofSize = sha256.Size
)

var activateChallengeIDPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)

// 取出并删除必须是一步，分成两条命令时并发请求能把同一个挑战用两次
const activateTakeScript = `local v = redis.call('GET', KEYS[1])
if not v then return '' end
redis.call('DEL', KEYS[1])
return v`

// 计数和过期时间必须一起写，否则中途出错会留下永不过期的计数，设备再也无法转正
const activateCountScript = `local n = redis.call('INCR', KEYS[1])
if n == 1 then redis.call('PEXPIRE', KEYS[1], ARGV[1]) end
return n`

// Challenge 获取转正挑战
// @Title 获取转正挑战
// @Description 待授权 token 调用。server_pub 和 nonce 是 Base64，挑战 60 秒内有效，只能用一次
// @Success 200 {object} dto.ActivateChallengeResp "挑战"
// @Failure 400 {object} map[string]interface{} "当前登录不是待授权状态"
// @router /api/v1/auth/activate/challenge [post]
func (c *AuthActivateController) Challenge() {
	claims := c.pendingClaims()
	if claims == nil {
		return
	}

	priv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		logs.Error("[ActivateChallenge] 生成临时密钥失败: user=%d, err=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR)
		return
	}
	random := make([]byte, activateNonceSize+16)
	if _, err := rand.Read(random); err != nil {
		logs.Error("[ActivateChallenge] 生成随机数失败: user=%d, err=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR)
		return
	}
	nonce, challengeID := random[:activateNonceSize], hex.EncodeToString(random[activateNonceSize:])

	secret := hex.EncodeToString(append(priv.Bytes(), nonce...))
	if err := redis.RDB().Set(activateChallengeKey(claims, challengeID), secret, activateChallengeTTL); err != nil {
		logs.Error("[ActivateChallenge] 保存挑战失败: user=%d, err=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR)
		return
	}
	c.Success(dto.ActivateChallengeResp{
		ChallengeID: challengeID,
		ServerPub:   base64.StdEncoding.EncodeToString(priv.PublicKey().Bytes()),
		Nonce:       base64.StdEncoding.EncodeToString(nonce),
		ExpiresIn:   int64(activateChallengeTTL / time.Second),
	})
}

// Activate 提交转正证明
// @Title 提交转正证明
// @Description 待授权 token 调用。通过后设备转为已授权，返回正式的 token 和 refresh_token
// @Param body body dto.ActivateReq true "challenge_id 和 Base64 编码的 proof"
// @Success 200 {object} dto.ActivateResp "正式 token"
// @Failure 400 {object} map[string]interface{} "参数错误，或当前登录不是待授权状态"
// @Failure 2105 {object} map[string]interface{} "一小时内失败次数过多"
// @Failure 2201 {object} map[string]interface{} "token 已失效"
// @Failure 2205 {object} map[string]interface{} "证明不正确，或挑战已过期、已使用"
// @router /api/v1/auth/activate [post]
func (c *AuthActivateController) Activate() {
	claims := c.pendingClaims()
	if claims == nil {
		return
	}
	var req dto.ActivateReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}
	proof, err := base64.StdEncoding.DecodeString(req.Proof)
	if err != nil || len(proof) != activateProofSize || !activateChallengeIDPattern.MatchString(req.ChallengeID) {
		c.Error(conf.PARAMS_ERROR, c.Tr("api.invalid_params"))
		return
	}

	// 先计数再校验，成功后清零：先校验再计数的话，并发请求能超过次数上限
	attempts, err := redis.RDB().Cli().Eval(context.Background(), activateCountScript,
		[]string{activateFailureKey(claims)}, activateFailureWindow.Milliseconds()).Int64()
	if err != nil {
		logs.Error("[Activate] 失败计数出错: user=%d, err=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR)
		return
	}
	if attempts > activateMaxFailures {
		logs.Warn("[Activate] 失败次数过多: user=%d", claims.UserID)
		c.Error(conf.SMS_SEND_TOO_FREQUENT, "操作过于频繁，请稍后再试")
		return
	}

	priv, nonce, err := takeActivateChallenge(claims, req.ChallengeID)
	if err != nil {
		logs.Error("[Activate] 读取挑战失败: user=%d, err=%v", claims.UserID, err)
		clearActivateFailures(claims)
		c.Error(conf.SERVER_ERROR)
		return
	}
	if priv == nil {
		logs.Warn("[Activate] 挑战不存在、已过期或已使用: user=%d", claims.UserID)
		c.Error(conf.ACTIVATE_FAILED)
		return
	}

	err = key.ActivateDevice(key.ActivateDeviceParams{
		UserID:        claims.UserID,
		TokenVersion:  claims.TokenVersion,
		InstallID:     claims.DeviceID,
		DeviceVersion: claims.DeviceVersion,
		Verify: func(identityPub []byte, fingerprint string) bool {
			want, err := activateProof(priv, identityPub, activateContext{
				UserID: claims.UserID, DeviceID: claims.DeviceID, ChallengeID: req.ChallengeID,
				ServerPub: priv.PublicKey().Bytes(), Nonce: nonce, Fingerprint: fingerprint,
			})
			return err == nil && hmac.Equal(want, proof)
		},
	})
	switch {
	case err == nil:
	case errors.Is(err, key.ErrActivateRejected):
		logs.Warn("[Activate] 证明未通过: user=%d", claims.UserID)
		c.Error(conf.ACTIVATE_FAILED)
		return
	case errors.Is(err, key.ErrTokenVersionStale):
		clearActivateFailures(claims)
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	default:
		logs.Error("[Activate] 更新设备失败: user=%d, err=%v", claims.UserID, err)
		clearActivateFailures(claims)
		c.Error(conf.SERVER_ERROR)
		return
	}
	clearActivateFailures(claims)

	session, err := issueSession(utils.TokenParams{
		UserID:        claims.UserID,
		DeviceID:      claims.DeviceID,
		TokenVersion:  claims.TokenVersion,
		DeviceVersion: claims.DeviceVersion,
	}, dto.AuthStateFull)
	if err != nil {
		logs.Error("[Activate] %v: user=%d", err, claims.UserID)
		c.Error(conf.SERVER_ERROR)
		return
	}
	logs.Info("[Activate] 设备已转为正式: user=%d", claims.UserID)
	c.Success(dto.ActivateResp{
		Token:        session.Token,
		RefreshToken: session.RefreshToken,
		ExpiresIn:    utils.AccessTokenExpiresInSeconds(),
		DeviceID:     session.DeviceID,
		AuthState:    session.AuthState,
	})
}

// pendingClaims 返回待授权 token 的声明；不是待授权时已写好错误响应，返回 nil。
func (c *AuthActivateController) pendingClaims() *utils.Claims {
	claims := c.currentClaims()
	if claims == nil {
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return nil
	}
	if !claims.IsPending() || claims.IsLegacyDevice() {
		c.Error(conf.PARAMS_ERROR, "当前登录不需要授权")
		return nil
	}
	return claims
}

// 键里带用户和设备号，挑战因此只有申请它的那台设备取得到
func activateChallengeKey(claims *utils.Claims, challengeID string) string {
	return "activate:challenge:" + strconv.FormatInt(claims.UserID, 10) + ":" + claims.DeviceID + ":" + challengeID
}

func activateFailureKey(claims *utils.Claims) string {
	return "activate:fail:" + strconv.FormatInt(claims.UserID, 10) + ":" + claims.DeviceID
}

func clearActivateFailures(claims *utils.Claims) {
	if _, err := redis.RDB().Del(activateFailureKey(claims)); err != nil {
		logs.Warn("[Activate] 清除失败计数出错: user=%d, err=%v", claims.UserID, err)
	}
}

// takeActivateChallenge 取出挑战并删除，之后无论证明对错都不能再用。挑战不存在时返回的私钥为 nil。
func takeActivateChallenge(claims *utils.Claims, challengeID string) (*ecdh.PrivateKey, []byte, error) {
	secret, err := redis.RDB().Cli().Eval(context.Background(), activateTakeScript,
		[]string{activateChallengeKey(claims, challengeID)}).Text()
	if err != nil {
		return nil, nil, err
	}
	if secret == "" {
		return nil, nil, nil
	}
	raw, err := hex.DecodeString(secret)
	if err != nil || len(raw) != 32+activateNonceSize {
		return nil, nil, errors.New("挑战数据格式错误")
	}
	priv, err := ecdh.X25519().NewPrivateKey(raw[:32])
	if err != nil {
		return nil, nil, err
	}
	return priv, raw[32:], nil
}

// activateContext 参与转正证明计算的公开数据
type activateContext struct {
	UserID      int64
	DeviceID    string
	ChallengeID string // 传输用的十六进制串
	ServerPub   []byte
	Nonce       []byte
	Fingerprint string
}

// activateProof 计算转正证明。编码按批一规格 1.4：整数大端，字符串先写 2 字节长度，标明字节数的二进制直接拼接。
// 测试向量在 testdata/activate_vectors.json，客户端共用。
func activateProof(priv *ecdh.PrivateKey, peerPub []byte, ac activateContext) ([]byte, error) {
	pub, err := ecdh.X25519().NewPublicKey(peerPub)
	if err != nil {
		return nil, err
	}
	// 结果全零（对方公钥是低阶点）时 ECDH 返回错误
	dh, err := priv.ECDH(pub)
	if err != nil {
		return nil, fmt.Errorf("X25519: %w", err)
	}
	k, err := hkdf.Key(sha256.New, dh, nil, string(activateInfo(ac)), sha256.Size)
	if err != nil {
		return nil, err
	}
	mac := hmac.New(sha256.New, k)
	mac.Write(activateMessage(ac))
	return mac.Sum(nil), nil
}

func activateInfo(ac activateContext) []byte {
	info := appendLenPrefixed(nil, activateLabel)
	info = binary.BigEndian.AppendUint64(info, uint64(ac.UserID))
	return appendLenPrefixed(info, ac.DeviceID)
}

func activateMessage(ac activateContext) []byte {
	msg := appendLenPrefixed(nil, ac.ChallengeID)
	msg = append(msg, ac.ServerPub...)
	msg = append(msg, ac.Nonce...)
	return appendLenPrefixed(msg, ac.Fingerprint)
}

func appendLenPrefixed(b []byte, s string) []byte {
	b = binary.BigEndian.AppendUint16(b, uint16(len(s)))
	return append(b, s...)
}
