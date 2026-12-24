// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
	"secure-chat/services/ratelimit"
	"secure-chat/utils"

	"secure-chat/pkg/redis"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
	"github.com/beego/beego/v2/server/web/context"
)

// 配对会话的状态。过期或作废后键被删除，没有对应的状态。
const (
	pairingWaiting      = "waiting"
	pairingDelivered    = "delivered"
	pairingAcknowledged = "acknowledged"
	pairingDone         = "done"
)

const (
	pairingMaxCiphertext = 1 << 20     // 解码后的字节数
	pairingMinCiphertext = 12 + 16 + 1 // iv、GCM 标签、至少 1 字节内容

	// 设备指针要活得比它指向的会话久：最长 120 + 120 + 60 秒
	pairingPointerTTL = 600
)

// 各状态的有效期，单位秒。是变量只为测试能调短。
var (
	pairingWaitingTTL   = 120
	pairingDeliveredTTL = 120 // 确认收到不重新计时
	pairingDoneTTL      = 60
)

const pairingSessionMaxPerHour = 60

var pairingSessionLimiter = ratelimit.New(pairingSessionMaxPerHour, time.Hour)

var pairingIDPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)

// PairingController 扫码授权。N 是待授权的新设备，O 是已登录设备
// 规格见 docs/multi-device-implementation.md 第 6 节。
// ⚠️ pairing_id（二维码内容）、密文、nonce、confirm 都不得写进日志。
type PairingController struct {
	BaseController
}

// ==================== 请求体上限 ====================

const (
	smallRequestBodyLimit   = 8 << 10
	payloadRequestBodyLimit = (pairingMaxCiphertext+2)/3*4 + 1024
	recordSyncBodyLimit     = recordSyncMaxBlob + 1024
)

// bodyLimitPatterns 需要限制请求体的路径
var bodyLimitPatterns = []string{
	"/api/v1/pairing/*",
	"/api/v1/keys/record-sync",
	"/api/v1/keys/identity/lookup",
}

func init() {
	for _, p := range bodyLimitPatterns {
		web.InsertFilter(p, web.BeforeStatic, limitRequestBody)
	}
}

// limitRequestBody 超过上限的请求在读入内存之前拒绝。
// 必须挂在 BeforeStatic：Beego 在路由和 Prepare 之前就把整个请求体读进内存（默认上限 64MB），
// 控制器里再检查已经晚了。
func limitRequestBody(ctx *context.Context) {
	limit := int64(smallRequestBodyLimit)
	switch path := ctx.Request.URL.Path; {
	case strings.HasSuffix(path, "/payload"):
		limit = payloadRequestBodyLimit
	case strings.HasSuffix(path, "/record-sync"):
		limit = recordSyncBodyLimit
	}

	reject := func(status int, msg string) {
		ctx.Output.SetStatus(status)
		_ = ctx.Output.JSON(map[string]interface{}{"code": conf.PARAMS_ERROR, "msg": msg, "data": nil}, false, false)
	}
	// Beego 会自动解压 gzip，且只限制压缩后的大小，几 KB 就能解出几 GB
	if ctx.Input.Header("Content-Encoding") != "" {
		reject(http.StatusUnsupportedMediaType, "不支持压缩的请求体")
		return
	}
	if ctx.Request.ContentLength > limit {
		reject(http.StatusRequestEntityTooLarge, "请求体过大")
		return
	}
	// 分块传输没有 Content-Length：读到上限就截断，随后 JSON 解析失败
	if ctx.Request.Body != nil {
		ctx.Request.Body = http.MaxBytesReader(ctx.ResponseWriter, ctx.Request.Body, limit)
	}
}

// ==================== 角色检查 ====================

// requireAuthorizedDevice 只接受正式 token。不通过时已写好错误响应，返回 nil，调用方直接 return。
func requireAuthorizedDevice(c *BaseController) *utils.Claims {
	claims := c.currentClaims()
	if claims == nil {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return nil
	}
	if claims.IsPending() {
		c.Error(conf.DEVICE_NOT_AUTHORIZED)
		return nil
	}
	return claims
}

// pairingCaller 取调用者和会话号。不通过时已写好错误响应，返回 nil。
func (c *PairingController) pairingCaller(role string) (*utils.Claims, string) {
	var claims *utils.Claims
	if role == pairingRoleOld {
		claims = requireAuthorizedDevice(&c.BaseController)
	} else if claims = c.currentClaims(); claims == nil {
		c.Error(conf.UNAUTHORIZED, "请先登录")
	}
	if claims == nil {
		return nil, ""
	}
	id := c.Ctx.Input.Param(":id")
	if !pairingIDPattern.MatchString(id) {
		c.Error(conf.PAIRING_NOT_FOUND)
		return nil, ""
	}
	return claims, id
}

// ==================== Redis 状态机 ====================

// 调用者在会话里的角色
const (
	pairingRoleNew = "n" // 建会话的那台设备
	pairingRoleOld = "o" // 同账号的另一台设备
	pairingRoleAny = "*" // 同账号的任一台设备，只用于作废
)

func pairingKey(id string) string { return "pairing:" + id }

func pairingPointerKey(userID int64, deviceID string) string {
	return fmt.Sprintf("pairing_dev:%d:%s", userID, deviceID)
}

// pairingCreateScript 作废这台设备的旧会话，建新会话。
// 旧会话的键在脚本里拼出，没有列进 KEYS，只适用于单机 Redis（本项目的部署方式）。
// KEYS: 新会话、设备指针；ARGV: 键前缀、新会话号、过期秒数、指针过期秒数、uid、设备号、名称、类型
const pairingCreateScript = `
local old = redis.call('GET', KEYS[2])
if old then redis.call('DEL', ARGV[1] .. old) end
redis.call('HSET', KEYS[1], 'status', 'waiting', 'uid', ARGV[5], 'device_id', ARGV[6], 'device_name', ARGV[7], 'device_type', ARGV[8])
redis.call('EXPIRE', KEYS[1], ARGV[3])
redis.call('SET', KEYS[2], ARGV[2], 'EX', ARGV[4])
return 1`

// pairingCheckLua 检查账号和角色，不通过返回 0（不存在）。会话过期后 HMGET 全是 false，也走这里。
// ARGV: uid、设备号、角色
const pairingCheckLua = `
local s = redis.call('HMGET', KEYS[1], 'uid', 'device_id', 'status')
if s[1] ~= ARGV[1] then return 0 end
if ARGV[3] ~= '*' and (ARGV[3] == 'n') ~= (s[2] == ARGV[2]) then return 0 end
`

// pairingAdvanceScript 状态转移：只有当前状态等于期望值才写入，所以每一步只成功一次。
// ARGV 接着：原状态、新状态、过期秒数（0 表示不改）、是否删密文（1 删），之后是要写入的字段和值
const pairingAdvanceScript = pairingCheckLua + `
if s[3] ~= ARGV[4] then return -1 end
redis.call('HSET', KEYS[1], 'status', ARGV[5], unpack(ARGV, 8))
if ARGV[7] == '1' then redis.call('HDEL', KEYS[1], 'ciphertext', 'eph_pub_o') end
if ARGV[6] ~= '0' then redis.call('EXPIRE', KEYS[1], ARGV[6]) end
return 1`

// pairingCancelScript 作废。已完成的不能作废，要留给 O 读确认值。
const pairingCancelScript = pairingCheckLua + `
if s[3] == 'done' then return -1 end
redis.call('DEL', KEYS[1])
return 1`

// runPairingScript 执行脚本并把结果换成错误码，成功返回 true。失败时已写好错误响应。
func (c *PairingController) runPairingScript(script, id string, claims *utils.Claims, role string, args ...interface{}) bool {
	argv := append([]interface{}{claims.UserID, claims.DeviceID, role}, args...)
	res, err := redis.RDB().Eval(script, []string{pairingKey(id)}, argv...)
	if err != nil {
		logs.Error("[Pairing] 执行脚本失败: user=%d, err=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR, "授权失败，请稍后重试")
		return false
	}
	switch res {
	case int64(1):
		return true
	case int64(-1):
		c.Error(conf.PAIRING_STATE_INVALID)
	default:
		c.Error(conf.PAIRING_NOT_FOUND)
	}
	return false
}

// readPairing 读取会话字段（单条 HMGET，状态和内容一致）。不存在或角色不符按不存在处理，返回 nil。
func (c *PairingController) readPairing(id string, claims *utils.Claims, role string, fields ...string) map[string]string {
	all := append([]string{"uid", "device_id", "status"}, fields...)
	values, err := redis.RDB().HMGet(pairingKey(id), all...)
	if err != nil || len(values) != len(all) {
		logs.Error("[Pairing] 读取会话失败: user=%d, err=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR, "授权失败，请稍后重试")
		return nil
	}
	session := make(map[string]string, len(all))
	for i, name := range all {
		session[name], _ = values[i].(string)
	}
	isCreator := session["device_id"] == claims.DeviceID
	if session["uid"] != strconv.FormatInt(claims.UserID, 10) || isCreator != (role == pairingRoleNew) {
		c.Error(conf.PAIRING_NOT_FOUND)
		return nil
	}
	return session
}

// isCanonicalBase64 是否为规范写法的标准 Base64（解码器本身会忽略换行），且解码后长度在 [min, max] 内
func isCanonicalBase64(s string, min, max int) bool {
	if len(s) > base64.StdEncoding.EncodedLen(max) {
		return false
	}
	raw, err := base64.StdEncoding.DecodeString(s)
	return err == nil && len(raw) >= min && len(raw) <= max && base64.StdEncoding.EncodeToString(raw) == s
}

// ==================== 接口 ====================

// CreateSession 新建配对会话
// @Title 新建配对会话
// @Description N 调用。同一设备建新的会作废旧的，每个账号每小时最多 60 次
// @Success 200 {object} dto.CreatePairingSessionResp "成功响应"
// @Failure 400 {object} map[string]interface{} "旧版客户端（没有设备号）不能调用"
// @Failure 2105 {object} map[string]interface{} "操作过于频繁"
// @Failure 2701 {object} map[string]interface{} "账号未设置密码"
// @router /api/v1/pairing/sessions [post]
func (c *PairingController) CreateSession() {
	claims := c.currentClaims()
	if claims == nil {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}
	// 旧版设备号都是 default-device，认不出是哪一台
	if claims.IsLegacyDevice() {
		c.Error(conf.PARAMS_ERROR, "当前登录会话没有设备号")
		return
	}

	user, err := auth.GetUserByID(claims.UserID)
	if err != nil {
		logs.Error("[CreatePairingSession] 获取用户失败: user=%d, err=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR, "获取用户信息失败")
		return
	}
	if user.PasswordHash == "" {
		c.Error(conf.PASSWORD_NOT_SET)
		return
	}
	if !pairingSessionLimiter.Allow("pairing:" + strconv.FormatInt(claims.UserID, 10)) {
		c.Error(conf.SMS_SEND_TOO_FREQUENT, "操作过于频繁，请稍后再试")
		return
	}

	var deviceName, deviceType string
	err = orm.NewOrm().Raw(
		`SELECT COALESCE(device_name, ''), COALESCE(device_type, '') FROM devices WHERE user_id = ? AND install_id = ?`,
		claims.UserID, claims.DeviceID,
	).QueryRow(&deviceName, &deviceType)
	if err != nil {
		logs.Error("[CreatePairingSession] 查询设备失败: user=%d, err=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR, "查询设备失败")
		return
	}

	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		c.Error(conf.SERVER_ERROR, "授权失败，请稍后重试")
		return
	}
	id := hex.EncodeToString(raw)
	_, err = redis.RDB().Eval(pairingCreateScript,
		[]string{pairingKey(id), pairingPointerKey(claims.UserID, claims.DeviceID)},
		pairingKey(""), id, pairingWaitingTTL, pairingPointerTTL,
		claims.UserID, claims.DeviceID, auth.NormalizeDeviceName(deviceName), deviceType)
	if err != nil {
		logs.Error("[CreatePairingSession] 保存会话失败: user=%d, err=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR, "授权失败，请稍后重试")
		return
	}
	c.Success(dto.CreatePairingSessionResp{PairingID: id, ExpiresIn: int64(pairingWaitingTTL)})
}

// GetSession 轮询配对会话
// @Title 轮询配对会话
// @Description N 调用。delivered、acknowledged 时带 eph_pub_o 和 ciphertext，可以重复读
// @Success 200 {object} dto.PairingSessionResp "成功响应"
// @Failure 2307 {object} map[string]interface{} "会话不存在、已过期，或不是这台设备建的"
// @router /api/v1/pairing/sessions/:id [get]
func (c *PairingController) GetSession() {
	claims, id := c.pairingCaller(pairingRoleNew)
	if claims == nil {
		return
	}
	session := c.readPairing(id, claims, pairingRoleNew, "eph_pub_o", "ciphertext")
	if session == nil {
		return
	}
	c.Success(dto.PairingSessionResp{
		Status:     session["status"],
		EphPubO:    session["eph_pub_o"],
		Ciphertext: session["ciphertext"],
	})
}

// MarkReceived 确认收到载荷
// @Title 确认收到载荷
// @Description N 调用，只接受一次
// @Param body body dto.PairingReceivedReq true "请求参数"
// @Success 200 {object} dto.PairingStatusResp "成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 2307 {object} map[string]interface{} "会话不存在、已过期，或不是这台设备建的"
// @Failure 2308 {object} map[string]interface{} "状态不是 delivered"
// @router /api/v1/pairing/sessions/:id/received [post]
func (c *PairingController) MarkReceived() {
	claims, id := c.pairingCaller(pairingRoleNew)
	if claims == nil {
		return
	}
	var req dto.PairingReceivedReq
	if err := c.ParseJson(&req); err != nil || !isCanonicalBase64(req.Nonce, 16, 16) {
		c.Error(conf.PARAMS_ERROR, "nonce 格式错误")
		return
	}
	if !c.runPairingScript(pairingAdvanceScript, id, claims, pairingRoleNew,
		pairingDelivered, pairingAcknowledged, 0, 0, "nonce", req.Nonce) {
		return
	}
	c.Success(dto.PairingStatusResp{Status: pairingAcknowledged})
}

// Complete 完成配对
// @Title 完成配对
// @Description N 调用，只接受一次。服务器删掉密文，确认值保留 60 秒
// @Param body body dto.PairingCompleteReq true "请求参数"
// @Success 200 {object} dto.PairingStatusResp "成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 2307 {object} map[string]interface{} "会话不存在、已过期，或不是这台设备建的"
// @Failure 2308 {object} map[string]interface{} "状态不是 acknowledged"
// @router /api/v1/pairing/sessions/:id/complete [post]
func (c *PairingController) Complete() {
	claims, id := c.pairingCaller(pairingRoleNew)
	if claims == nil {
		return
	}
	var req dto.PairingCompleteReq
	if err := c.ParseJson(&req); err != nil || !isCanonicalBase64(req.Confirm, 32, 32) {
		c.Error(conf.PARAMS_ERROR, "confirm 格式错误")
		return
	}
	if !c.runPairingScript(pairingAdvanceScript, id, claims, pairingRoleNew,
		pairingAcknowledged, pairingDone, pairingDoneTTL, 1, "confirm", req.Confirm) {
		return
	}
	c.Success(dto.PairingStatusResp{Status: pairingDone})
}

// GetPeer 查看对方设备
// @Title 查看对方设备
// @Description O 调用。名称是新设备自报的
// @Success 200 {object} dto.PairingPeerResp "成功响应"
// @Failure 2204 {object} map[string]interface{} "设备待授权"
// @Failure 2307 {object} map[string]interface{} "会话不存在、已过期，或不属于这个账号"
// @router /api/v1/pairing/sessions/:id/peer [get]
func (c *PairingController) GetPeer() {
	claims, id := c.pairingCaller(pairingRoleOld)
	if claims == nil {
		return
	}
	session := c.readPairing(id, claims, pairingRoleOld, "device_name", "device_type", "nonce", "confirm")
	if session == nil {
		return
	}
	c.Success(dto.PairingPeerResp{
		DeviceName: session["device_name"],
		DeviceType: session["device_type"],
		Status:     session["status"],
		Nonce:      session["nonce"],
		Confirm:    session["confirm"],
	})
}

// SubmitPayload 提交加密载荷
// @Title 提交加密载荷
// @Description O 调用，只接受一次。会话有效期重设为 120 秒
// @Param body body dto.PairingPayloadReq true "请求参数，密文解码后不超过 1MB"
// @Success 200 {object} dto.PairingStatusResp "成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 413 {object} map[string]interface{} "请求体过大"
// @Failure 2204 {object} map[string]interface{} "设备待授权"
// @Failure 2307 {object} map[string]interface{} "会话不存在、已过期，或不属于这个账号"
// @Failure 2308 {object} map[string]interface{} "状态不是 waiting"
// @router /api/v1/pairing/sessions/:id/payload [post]
func (c *PairingController) SubmitPayload() {
	claims, id := c.pairingCaller(pairingRoleOld)
	if claims == nil {
		return
	}
	var req dto.PairingPayloadReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}
	if !isCanonicalBase64(req.EphPubO, 32, 32) {
		c.Error(conf.PARAMS_ERROR, "eph_pub_o 格式错误")
		return
	}
	if !isCanonicalBase64(req.Ciphertext, pairingMinCiphertext, pairingMaxCiphertext) {
		c.Error(conf.PARAMS_ERROR, "ciphertext 格式错误或超过大小上限")
		return
	}
	if !c.runPairingScript(pairingAdvanceScript, id, claims, pairingRoleOld,
		pairingWaiting, pairingDelivered, pairingDeliveredTTL, 0,
		"eph_pub_o", req.EphPubO, "ciphertext", req.Ciphertext) {
		return
	}
	c.Success(dto.PairingStatusResp{Status: pairingDelivered})
}

// Cancel 作废配对会话
// @Title 作废配对会话
// @Description 建会话的设备，或同账号任一台正式设备都可调用。已完成的不能作废
// @Success 200 {object} dto.PairingStatusResp "成功响应"
// @Failure 2307 {object} map[string]interface{} "会话不存在、已过期，或无权操作"
// @Failure 2308 {object} map[string]interface{} "已完成"
// @router /api/v1/pairing/sessions/:id/cancel [post]
func (c *PairingController) Cancel() {
	claims, id := c.pairingCaller(pairingRoleAny)
	if claims == nil {
		return
	}
	role := pairingRoleAny
	if claims.IsPending() {
		// 待授权的只能作废自己建的，不能作废同账号其他新设备的
		role = pairingRoleNew
	}
	if !c.runPairingScript(pairingCancelScript, id, claims, role) {
		return
	}
	c.Success(dto.PairingStatusResp{Status: "cancelled"})
}
