package api

import "secure-chat/conf"

// PairingController 扫码授权。N 是待授权的新设备，O 是已登录设备
// 规格见 docs/multi-device-implementation.md 第 6 节，由任务 B5 实现。
type PairingController struct {
	BaseController
}

// CreateSession 新建配对会话
// @Title 新建配对会话
// @Description N 调用。返回 {pairing_id, expires_in}
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/pairing/sessions [post]
func (c *PairingController) CreateSession() {
	c.Error(conf.NOT_IMPLEMENTED)
}

// GetSession 轮询配对会话
// @Title 轮询配对会话
// @Description N 调用。返回 status；delivered 之后带 eph_pub_o 和 ciphertext
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/pairing/sessions/:id [get]
func (c *PairingController) GetSession() {
	c.Error(conf.NOT_IMPLEMENTED)
}

// MarkReceived 确认收到载荷
// @Title 确认收到载荷
// @Description N 调用。请求 {nonce}，只接受一次
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/pairing/sessions/:id/received [post]
func (c *PairingController) MarkReceived() {
	c.Error(conf.NOT_IMPLEMENTED)
}

// Complete 完成配对
// @Title 完成配对
// @Description N 调用。请求 {confirm}，服务器删掉密文
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/pairing/sessions/:id/complete [post]
func (c *PairingController) Complete() {
	c.Error(conf.NOT_IMPLEMENTED)
}

// GetPeer 查看对方设备
// @Title 查看对方设备
// @Description O 调用。返回新设备的名称、类型、status、nonce、confirm
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/pairing/sessions/:id/peer [get]
func (c *PairingController) GetPeer() {
	c.Error(conf.NOT_IMPLEMENTED)
}

// SubmitPayload 提交加密载荷
// @Title 提交加密载荷
// @Description O 调用。请求 {eph_pub_o, ciphertext}，只接受一次
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/pairing/sessions/:id/payload [post]
func (c *PairingController) SubmitPayload() {
	c.Error(conf.NOT_IMPLEMENTED)
}

// Cancel 作废配对会话
// @Title 作废配对会话
// @Description 双方都可调用
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/pairing/sessions/:id/cancel [post]
func (c *PairingController) Cancel() {
	c.Error(conf.NOT_IMPLEMENTED)
}
