// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package push

import (
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/beego/beego/v2/core/logs"

	"secure-chat/models/auth"
	"secure-chat/utils"
)

// Manager 推送管理器（统一推送接口）
type Manager struct {
	enabled      bool
	apnsService  *APNsService
	fcmService   *FCMService
	jpushService *JPushService

	callVoIPEnabled, callDataEnabled, callFriendsOnly bool
}

var globalManager *Manager

// InitPushManager 初始化推送管理器
func InitPushManager(config *PushConfig) error {
	if !config.Enabled {
		logs.Info("[Push] 推送服务未启用")
		globalManager = &Manager{enabled: false}
		return nil
	}

	logs.Info("[Push] 正在初始化推送服务...")

	// 初始化 APNs 服务
	apnsService, err := NewAPNsService(config)
	if err != nil {
		logs.Error("[Push] APNs 服务初始化失败: %v", err)
		return err
	}

	// 初始化极光推送服务
	jpushService, err := NewJPushService(config)
	if err != nil {
		logs.Error("[Push] 极光推送服务初始化失败: %v", err)
		return err
	}

	// 初始化 FCM 推送服务
	fcmService, err := NewFCMService(config)
	if err != nil {
		logs.Error("[Push] FCM 服务初始化失败: %v", err)
		return err
	}

	globalManager = &Manager{
		enabled:      true,
		apnsService:  apnsService,
		fcmService:   fcmService,
		jpushService: jpushService,

		callVoIPEnabled: config.CallVoIPEnabled,
		callDataEnabled: config.CallDataEnabled,
		callFriendsOnly: config.CallFriendsOnly,
	}

	logs.Info("[Push] 来电推送开关: VoIP=%v, 数据=%v, 仅好友=%v", config.CallVoIPEnabled, config.CallDataEnabled, config.CallFriendsOnly)
	logs.Info("[Push] 推送服务初始化成功 (APNs: %v, FCM: %v, JPush: %v)", apnsService.IsEnabled(), fcmService.IsEnabled(), jpushService.IsEnabled())
	return nil
}

// disabledManager 没有初始化时用。不在 GetManager 里现建，它会被并发调用
var disabledManager = &Manager{}

// GetManager 获取推送管理器
func GetManager() *Manager {
	if globalManager == nil {
		return disabledManager
	}
	return globalManager
}

// IsEnabled 推送服务是否启用
func (m *Manager) IsEnabled() bool {
	return m.enabled
}

// SendToDevice 向指定设备发送推送
func (m *Manager) SendToDevice(deviceID, title, body string, data map[string]interface{}) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	// 获取设备信息
	device, err := auth.GetDeviceByID(deviceID)
	if err != nil {
		return fmt.Errorf("获取设备信息失败: %v", err)
	}

	if device.PushToken == "" {
		logs.Warn("[Push] 设备 %s (user=%d, type=%s) 没有推送 token，跳过推送", utils.ShortDeviceID(deviceID), device.UserID, device.DeviceType)
		return nil
	}

	return m.sendToDeviceRecord(device, title, body, data)
}

// SendToUser 向用户的所有设备发送推送
func (m *Manager) SendToUser(userID int64, title, body string, data map[string]interface{}) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	// 获取用户的所有设备
	devices, err := auth.GetUserDevices(userID)
	if err != nil {
		return fmt.Errorf("获取用户设备失败: %v", err)
	}

	if len(devices) == 0 {
		logs.Warn("[Push] 用户 %d 没有活跃设备", userID)
		return nil
	}

	var errors []string
	sent, skipped := 0, 0
	for _, device := range devices {
		// 没有 token 的设备以前是静默 continue，线上因此完全看不到"推送被跳过"的信号。
		// 这里是每条消息都会走的热路径，明细只打 Debug，汇总计数走下面的 Info。
		if device.PushToken == "" {
			skipped++
			logs.Debug("[Push] 用户 %d 的 %s 设备(%s) 没有推送 token，跳过推送", userID, device.DeviceType, utils.ShortDeviceID(device.DeviceID))
			continue
		}
		if err := m.sendToDeviceRecord(device, title, body, data); err != nil {
			errors = append(errors, fmt.Sprintf("%s(%s): %v", device.DeviceID, device.PushProvider, err))
			continue
		}
		sent++
	}

	if len(errors) > 0 {
		logs.Warn("[Push] 部分推送失败: %v", errors)
	}

	logs.Info("[Push] 向用户 %d 推送完成: 成功 %d, 跳过(无 token) %d, 失败 %d", userID, sent, skipped, len(errors))
	return nil
}

// SendMessageNotification 发送消息通知（兼容旧调用）
func (m *Manager) SendMessageNotification(toUserID int64, fromUsername, messagePreview string) error {
	return m.SendChatNotification(toUserID, 0, 0, fromUsername, messagePreview)
}

// IncomingCall 一通正在响铃的来电
type IncomingCall struct {
	CalleeID, CallerID int64
	CallerName         string
	CallID             string    // 主叫自报，可能为空或不合规
	RingUntil          time.Time // 响铃到期的时刻
	IsFriend           bool      // 主叫是被叫的好友
}

// push 剩余秒数在发送那一刻算，前面的查库可能已经用掉一些时间
func (c IncomingCall) push() CallPush {
	return CallPush{CallID: c.CallID, CallerID: c.CallerID, CalleeID: c.CalleeID, TTL: int(time.Until(c.RingUntil).Seconds())}
}

// 来电结束的原因，写进「结束」推送
const (
	CallEndAnswered  = "answered"
	CallEndRejected  = "rejected"
	CallEndTimeout   = "timeout"
	CallEndCancelled = "cancelled"
)

// callEndTTL 「结束」推送的存活时间
const callEndTTL = 30 * time.Second

var callIDPattern = regexp.MustCompile(`^[0-9a-fA-F]{32}$`)

// 测试缝：读写库的几处
var (
	callDevices        = auth.GetUserDevices
	callPreviewEnabled = auth.IsNotificationPreviewEnabled
	clearVoIPToken     = auth.ClearVoIPToken
)

// callPushKind 给一台设备发哪种来电推送
type callPushKind int

const (
	callPushNone     callPushKind = iota // 没有可用的 token
	callPushPlain                        // 普通通知，和旧版一样
	callPushVoIP                         // iOS 的 VoIP 推送
	callPushData                         // 安卓只带数据的消息
	callPushFallback                     // iOS 的长铃声通知
)

// rings 这通来电能不能让被叫的手机在后台响铃
func (m *Manager) rings(call IncomingCall) bool {
	return (call.IsFriend || !m.callFriendsOnly) && callIDPattern.MatchString(call.CallID)
}

// callPushKind 按设备上报的能力和开关选推送，没有上报的（旧版客户端）一律发原来那种
func (m *Manager) callPushKind(d *auth.Device, rings bool) callPushKind {
	provider := normalizeProvider(d.DeviceType, d.PushProvider)
	capable := rings && m.callDataEnabled && d.CallPush >= 1
	switch {
	case rings && m.callVoIPEnabled && d.DeviceType == DeviceTypeIOS && d.VoIPToken != "":
		return callPushVoIP
	case d.PushToken == "":
		return callPushNone
	case capable && d.DeviceType == DeviceTypeAndroid && provider == PushProviderFCM:
		return callPushData
	case capable && d.DeviceType == DeviceTypeIOS && provider == PushProviderAPNS:
		return callPushFallback
	}
	return callPushPlain
}

// CallTarget 一台被来电推送叫响、来电结束时要通知的手机。记下当时的 token：
// 响铃期间设备行可能被清掉（退出登录、改密码），手机却还在响。
type CallTarget struct {
	deviceID string
	token    string
	kind     callPushKind
}

// SendCallPush 给被叫全部在用的手机推送来电，不看是否在线。各台同时发，全部发完才返回。
// 返回来电结束时要通知的手机，发送失败的也算：超时的那条可能已经送到了。
func (m *Manager) SendCallPush(call IncomingCall) ([]CallTarget, error) {
	if !m.enabled {
		return nil, nil
	}
	devices, err := callDevices(call.CalleeID)
	if err != nil {
		return nil, fmt.Errorf("获取用户设备失败: %v", err)
	}
	rings := m.rings(call)
	title, body := callNotificationText(call.CallerName)
	// 能响铃的来电发给旧版手机的推送保持原样，其余都按被叫的通知预览设置决定带不带名字
	privateBody := sync.OnceValue(func() string { return m.callBody(call) })
	plainBody := body
	if !rings {
		plainBody = privateBody()
	}
	// type=call：前端收到后只重连 WebSocket，不跳转聊天页
	data := map[string]interface{}{"type": "call", "from_user_id": call.CallerID}

	send := func(d *auth.Device, kind callPushKind) error {
		switch kind {
		case callPushVoIP:
			return m.apns().SendVoIP(d.VoIPToken, call.push())
		case callPushData:
			p := call.push()
			return m.fcm().SendData(d.PushToken, map[string]string{
				"type":         "call",
				"v":            "1",
				"call_id":      p.CallID,
				"from_user_id": strconv.FormatInt(p.CallerID, 10),
				"to":           strconv.FormatInt(p.CalleeID, 10),
				"ttl":          strconv.Itoa(p.TTL),
			}, time.Duration(p.TTL)*time.Second)
		case callPushFallback:
			return m.apns().SendCallFallback(d.PushToken, title, privateBody(), call.push())
		}
		return m.sendToDeviceRecord(d, title, plainBody, data)
	}

	kinds := make([]callPushKind, len(devices))
	eachCallTarget("来电", call.CalleeID, len(devices), func(i int) (bool, error) {
		d := devices[i]
		kinds[i] = m.callPushKind(d, rings)
		if kinds[i] == callPushNone {
			return false, nil
		}
		err := send(d, kinds[i])
		if err == nil || kinds[i] != callPushVoIP {
			return true, err
		}
		if errors.Is(err, ErrPushTokenInvalid) {
			if clearErr := clearVoIPToken(d.ID, d.VoIPToken); clearErr != nil {
				logs.Warn("[Push] 清除失效的 VoIP token 失败: user=%d, err=%v", call.CalleeID, clearErr)
			}
		}
		// VoIP 没发成，有普通 token 的改发通知，总比不响强。已经到期的不用再发
		withoutVoIP := *d
		withoutVoIP.VoIPToken = ""
		retry := m.callPushKind(&withoutVoIP, rings)
		if retry == callPushNone || call.push().validateTTL() != nil {
			return true, err
		}
		logs.Warn("[Push] VoIP 推送失败，改发通知: user=%d, device=%s, err=%v", call.CalleeID, utils.ShortDeviceID(d.DeviceID), err)
		kinds[i] = retry
		return true, send(d, retry)
	})

	var targets []CallTarget
	for i, d := range devices {
		// 走 VoIP 推送的 iPhone 不发「结束」：系统要求每条 VoIP 推送都上报来电，它们靠长连接得知
		if kinds[i] == callPushData || kinds[i] == callPushFallback {
			targets = append(targets, CallTarget{deviceID: callDeviceID(d), token: d.PushToken, kind: kinds[i]})
		}
	}
	return targets, nil
}

// SendCallEnded 来电结束，让 SendCallPush 叫响的手机停下来。targets 是它的返回值，
// exceptDevice 是接听或拒接的那台，没有传空串。
func (m *Manager) SendCallEnded(call IncomingCall, targets []CallTarget, exceptDevice, reason string) {
	if !m.enabled || len(targets) == 0 {
		return
	}
	title, text := "来电", ""
	switch reason {
	case CallEndAnswered:
		text = "已在其他设备接听"
	case CallEndRejected:
		text = "已在其他设备拒接"
	default:
		title = "未接来电"
	}
	body := sync.OnceValue(func() string {
		if text != "" {
			return text
		}
		return m.callBody(call)
	})

	eachCallTarget("来电结束", call.CalleeID, len(targets), func(i int) (bool, error) {
		t := targets[i]
		if exceptDevice != "" && t.deviceID == exceptDevice {
			return false, nil
		}
		if t.kind == callPushFallback {
			return true, m.apns().SendCallFallbackEnded(t.token, title, body(), call.push())
		}
		return true, m.fcm().SendData(t.token, map[string]string{
			"type": "call_end", "call_id": call.CallID, "to": strconv.FormatInt(call.CalleeID, 10), "reason": reason,
		}, callEndTTL)
	})
}

// WillPushVoIP 会不会给这台设备发 VoIP 推送
func (m *Manager) WillPushVoIP(d *auth.Device, call IncomingCall) bool {
	return m.enabled && m.callPushKind(d, m.rings(call)) == callPushVoIP
}

// eachCallTarget 对 n 台设备同时执行 send，一台慢不耽误其他台，全部执行完才返回。send 返回是否真的发了。
func eachCallTarget(what string, userID int64, n int, send func(i int) (bool, error)) {
	var (
		wg           sync.WaitGroup
		mu           sync.Mutex
		sent, failed int
	)
	for i := range n {
		wg.Add(1)
		utils.SafeGo("Push.eachCallTarget", func() {
			defer wg.Done()
			ok, err := send(i)
			mu.Lock()
			defer mu.Unlock()
			if err != nil {
				failed++
				logs.Warn("[Push] %s推送失败: user=%d, err=%v", what, userID, err)
			} else if ok {
				sent++
			}
		})
	}
	wg.Wait()
	logs.Info("[Push] %s推送完成: user=%d, 成功 %d, 失败 %d", what, userID, sent, failed)
}

// callDeviceID 设备行对应的长连接设备号，旧版行算 default-device
func callDeviceID(d *auth.Device) string {
	if d.InstallID == nil {
		return utils.DefaultDeviceID
	}
	return *d.InstallID
}

// apns、fcm 服务没有初始化时返回未启用的，发送会报错而不是空指针
func (m *Manager) apns() *APNsService {
	if m.apnsService == nil {
		return &APNsService{}
	}
	return m.apnsService
}

func (m *Manager) fcm() *FCMService {
	if m.fcmService == nil {
		return &FCMService{}
	}
	return m.fcmService
}

// callBody 来电通知的正文，被叫关闭了通知预览时不带名字
func (m *Manager) callBody(call IncomingCall) string {
	if !callPreviewEnabled(call.CalleeID) {
		return "有人邀请你通话"
	}
	_, body := callNotificationText(call.CallerName)
	return body
}

// callNotificationText 来电推送的标题和正文。服务器不知道是语音还是视频，正文不写类型
func callNotificationText(callerName string) (title, body string) {
	if strings.TrimSpace(callerName) == "" {
		callerName = "新联系人"
	}
	return "来电", fmt.Sprintf("%s 邀请你通话", callerName)
}

// SendChatNotification 发送聊天通知（包含跳转元数据）
func (m *Manager) SendChatNotification(
	toUserID int64,
	fromUserID int64,
	conversationID int64,
	fromUsername,
	messagePreview string,
) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	var title, body string
	if auth.IsNotificationPreviewEnabled(toUserID) {
		title = fromUsername
		body = messagePreview
	} else {
		title = "新消息"
		body = "您收到一条新消息"
	}

	// 自定义数据
	data := map[string]interface{}{
		"type":          "message",
		"from_username": fromUsername,
	}
	if fromUserID > 0 {
		data["from_user_id"] = fromUserID
	}
	if conversationID > 0 {
		data["conversation_id"] = conversationID
	}

	return m.SendToUser(toUserID, title, body, data)
}

// SendFriendRequestNotification 发送好友请求推送
func (m *Manager) SendFriendRequestNotification(toUserID, fromUserID int64, fromUsername string) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	title := "新的好友请求"
	body := fmt.Sprintf("%s 请求添加你为好友", fromUsername)
	data := map[string]interface{}{
		"type":          "friend_request",
		"from_user_id":  fromUserID,
		"from_username": fromUsername,
	}

	return m.SendToUser(toUserID, title, body, data)
}

// SendFriendAcceptedNotification 发送好友请求被接受推送
func (m *Manager) SendFriendAcceptedNotification(toUserID, fromUserID int64, fromUsername string) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	title := "好友请求已通过"
	body := fmt.Sprintf("%s 已同意你的好友请求", fromUsername)
	data := map[string]interface{}{
		"type":          "friend_accepted",
		"from_user_id":  fromUserID,
		"from_username": fromUsername,
	}

	return m.SendToUser(toUserID, title, body, data)
}

// SendFriendRejectedNotification 发送好友请求被拒绝推送
func (m *Manager) SendFriendRejectedNotification(toUserID, fromUserID int64, fromUsername string) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	title := "好友请求被拒绝"
	body := fmt.Sprintf("%s 拒绝了你的好友请求", fromUsername)
	data := map[string]interface{}{
		"type":          "friend_rejected",
		"from_user_id":  fromUserID,
		"from_username": fromUsername,
	}

	return m.SendToUser(toUserID, title, body, data)
}

// SendGroupMessageNotification 发送群消息推送
func (m *Manager) SendGroupMessageNotification(toUserID, fromUserID, groupID int64, fromUsername string) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	var title, body string
	if auth.IsNotificationPreviewEnabled(toUserID) {
		title = "群消息"
		body = fmt.Sprintf("%s 在群里发来新消息", fromUsername)
	} else {
		title = "新消息"
		body = "您收到一条新消息"
	}
	data := map[string]interface{}{
		"type":          "group_message",
		"group_id":      groupID,
		"from_user_id":  fromUserID,
		"from_username": fromUsername,
	}

	return m.SendToUser(toUserID, title, body, data)
}

func (m *Manager) sendToDeviceRecord(device *auth.Device, title, body string, data map[string]interface{}) error {
	provider := normalizeProvider(device.DeviceType, device.PushProvider)
	switch provider {
	case PushProviderAPNS:
		if m.apnsService != nil && m.apnsService.IsEnabled() {
			return m.apnsService.SendNotification(device.PushToken, title, body, data)
		}
		return fmt.Errorf("APNs 服务未启用")
	case PushProviderJPush:
		if m.jpushService != nil && m.jpushService.IsEnabled() {
			return m.jpushService.SendNotification(device.PushToken, title, body, data)
		}
		return fmt.Errorf("JPush 服务未启用")
	case PushProviderFCM:
		if m.fcmService != nil && m.fcmService.IsEnabled() {
			return m.fcmService.SendNotification(device.PushToken, title, body, data)
		}
		return fmt.Errorf("FCM 服务未启用")
	default:
		return fmt.Errorf("不支持的推送通道: %s", provider)
	}
}

func normalizeProvider(deviceType, provider string) string {
	p := strings.ToLower(strings.TrimSpace(provider))
	if p == "" || p == PushProviderAuto {
		switch strings.ToLower(strings.TrimSpace(deviceType)) {
		case DeviceTypeIOS:
			return PushProviderAPNS
		case DeviceTypeAndroid:
			return PushProviderFCM
		default:
			return PushProviderJPush
		}
	}
	return p
}

// SendSystemNotification 发送系统通知
func (m *Manager) SendSystemNotification(userID int64, title, body string) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	data := map[string]interface{}{
		"type": "system",
	}

	return m.SendToUser(userID, title, body, data)
}
