package api

import "secure-chat/conf"

// AuthActivateController 待授权设备转正
// 规格见 docs/multi-device-implementation.md 1.5，由任务 B2 实现。
type AuthActivateController struct {
	BaseController
}

// Challenge 获取转正挑战
// @Title 获取转正挑战
// @Description 待授权 token 调用。返回 {challenge_id, server_pub, nonce, expires_in}
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/auth/activate/challenge [post]
func (c *AuthActivateController) Challenge() {
	c.Error(conf.NOT_IMPLEMENTED)
}

// Activate 提交转正证明
// @Title 提交转正证明
// @Description 请求 {challenge_id, proof}。通过后返回正式的 token 和 refresh_token，不通过返回 2205
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/auth/activate [post]
func (c *AuthActivateController) Activate() {
	c.Error(conf.NOT_IMPLEMENTED)
}
