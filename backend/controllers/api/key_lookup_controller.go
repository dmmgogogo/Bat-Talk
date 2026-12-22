package api

import "secure-chat/conf"

// KeyLookupController 查询联系人当前公钥
// 规格见 docs/multi-device-implementation.md 5.6，由任务 B5 实现。
type KeyLookupController struct {
	BaseController
}

// LookupIdentityKeys 批量查询当前身份公钥
// @Title 批量查询当前身份公钥
// @Description 请求 {user_ids}，最多 100 个。返回 {keys: [{user_id, identity_key, fingerprint}]}，不消耗 PreKey
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/keys/identity/lookup [post]
func (c *KeyLookupController) LookupIdentityKeys() {
	c.Error(conf.NOT_IMPLEMENTED)
}
