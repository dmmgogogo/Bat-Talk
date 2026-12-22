package api

import "secure-chat/conf"

// RecordSyncController 公钥记录跨设备同步
// 规格见 docs/multi-device-implementation.md 5.1，由任务 B5 实现。
type RecordSyncController struct {
	BaseController
}

// GetRecordSync 获取公钥记录
// @Title 获取公钥记录
// @Description 返回 {version, identity_fp, blob}，没有时 version 为 0
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/keys/record-sync [get]
func (c *RecordSyncController) GetRecordSync() {
	c.Error(conf.NOT_IMPLEMENTED)
}

// PutRecordSync 上传公钥记录
// @Title 上传公钥记录
// @Description 请求 {base_version, version, identity_fp, blob}。版本冲突返回 2306，data 带当前 version
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/keys/record-sync [put]
func (c *RecordSyncController) PutRecordSync() {
	c.Error(conf.NOT_IMPLEMENTED)
}
