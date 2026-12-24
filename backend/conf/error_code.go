// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package conf

// 标准 HTTP 错误码
const (
	SUCCESS      int64 = 200 // 成功
	PARAMS_ERROR int64 = 400 // 参数错误
	UNAUTHORIZED int64 = 401 // 未授权
	FORBIDDEN    int64 = 403 // 禁止访问
	NOT_FOUND    int64 = 404 // 未找到
	SERVER_ERROR int64 = 500 // 服务器错误
)

// 业务错误码 (2000+)
const (
	// 用户相关 2001-2099
	USER_NOT_EXIST       int64 = 2001 // 用户不存在
	USER_ALREADY_EXISTS  int64 = 2002 // 用户已存在
	PHONE_ALREADY_EXISTS int64 = 2003 // 手机号已被注册
	USERNAME_TAKEN       int64 = 2004 // 用户名已被占用

	// 验证码相关 2100-2199
	SMS_CODE_INVALID      int64 = 2101 // 验证码无效
	SMS_CODE_EXPIRED      int64 = 2102 // 验证码已过期
	SMS_CODE_USED         int64 = 2103 // 验证码已使用
	SMS_SEND_FAILED       int64 = 2104 // 短信发送失败
	SMS_SEND_TOO_FREQUENT int64 = 2105 // 发送过于频繁

	// Token 相关 2200-2299
	TOKEN_INVALID         int64 = 2201 // Token 无效
	TOKEN_EXPIRED         int64 = 2202 // Token 已过期
	TOKEN_PARSE_ERROR     int64 = 2203 // Token 解析失败
	DEVICE_NOT_AUTHORIZED int64 = 2204 // 设备待授权，不能调用该接口
	ACTIVATE_FAILED       int64 = 2205 // 设备授权校验未通过
	DEVICE_REMOVED        int64 = 2206 // 设备已被移除，只在续期接口对桌面设备返回
	SESSION_SUPERSEDED    int64 = 2207 // 账号在另一台设备上首次登记了身份公钥，这台要重新登录

	// 密钥相关 2300-2399
	PREKEY_NOT_FOUND        int64 = 2301 // PreKey 不存在
	IDENTITY_KEY_NOT_FOUND  int64 = 2302 // 身份密钥不存在
	SIGNED_PREKEY_INVALID   int64 = 2303 // 签名 PreKey 无效
	IDENTITY_KEY_CONFLICT   int64 = 2304 // 身份公钥与服务器当前的不一致
	CLIENT_UPGRADE_REQUIRED int64 = 2305 // 客户端版本过低，需升级
	RECORD_SYNC_CONFLICT    int64 = 2306 // 公钥记录同步版本冲突
	PAIRING_NOT_FOUND       int64 = 2307 // 配对会话不存在或已过期
	PAIRING_STATE_INVALID   int64 = 2308 // 配对会话状态不允许该操作

	// 消息相关 2400-2499
	MESSAGE_SEND_FAILED    int64 = 2401 // 消息发送失败
	MESSAGE_DECRYPT_FAILED int64 = 2402 // 消息解密失败
	CONVERSATION_NOT_FOUND int64 = 2403 // 会话不存在

	// 群组相关 2500-2599
	GROUP_NOT_FOUND          int64 = 2501 // 群组不存在
	GROUP_PERMISSION_DENIED  int64 = 2502 // 无群组权限
	GROUP_MEMBER_NOT_FOUND   int64 = 2503 // 群成员不存在
	GROUP_FULL               int64 = 2504 // 群组已满
	GROUP_OWNER_CANNOT_LEAVE int64 = 2505 // 群主不能退出群组
	GROUP_KEY_FORBIDDEN      int64 = 2506 // 无权分发或覆盖该群密钥
	GROUP_MESSAGE_RECALLED   int64 = 2507 // 重发的群消息已被撤回

	// 好友相关 2600-2699
	CONTACT_NOT_FOUND       int64 = 2601 // 好友不存在
	CONTACT_ALREADY_EXISTS  int64 = 2602 // 已是好友
	CONTACT_REQUEST_PENDING int64 = 2603 // 好友请求待处理

	// 密码相关 2700-2799
	PASSWORD_NOT_SET   int64 = 2701 // 账号未设置密码
	PASSWORD_INCORRECT int64 = 2702 // 手机号或密码错误
	PASSWORD_WEAK      int64 = 2703 // 密码强度不足
	PASSWORD_REQUIRED  int64 = 2704 // 未提供密码
	PASSWORD_CHANGED   int64 = 2705 // 密码刚被别处修改，本次没有写入

	// 管理后台带来的账号状态，与客户端的约定见 docs/admin-console.md
	MUST_CHANGE_PASSWORD  int64 = 2711 // 当前是一次性密码，要先修改；HTTP 状态是 403
	TEMP_PASSWORD_EXPIRED int64 = 2712 // 一次性密码已过期
	ACCOUNT_BANNED        int64 = 2713 // 账号已被封禁
	REVOKED_BY_BAN        int64 = 2714 // 登录因封禁失效，现在已解封
	REVOKED_BY_RESET      int64 = 2715 // 登录因管理员重置密码失效
)

// NonLoginPathsBackend 无需登录的后端路径
var NonLoginPathsBackend = []string{
	"/api/health",
	"/api/v1/auth/math-challenge",
	"/api/v1/auth/verify-sms",
	"/api/v1/auth/login",
	"/api/v1/auth/refresh-token",
	// 登出：刻意不鉴权。原因见 AuthController.Logout() 的注释——
	// access token 过期后仍要能作废 refresh token（它还有 180 天），
	// 且重复登出要幂等。能作废的只有请求方自己带上来、签名校验通过的 token，
	// 不鉴权不会放大权限。
	"/api/v1/auth/logout",
}
