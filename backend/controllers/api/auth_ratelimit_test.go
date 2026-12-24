// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"secure-chat/pkg/redis"

	"secure-chat/conf"
	"secure-chat/models/auth"
	"secure-chat/services/ratelimit"
	"secure-chat/utils"
)

// 登录、注册去掉口算题之后的兼容与限流。环境要求同 key_controller_test.go。

// asNewClient 补上新版客户端都会带的设备字段，不改动 [body]
func asNewClient(body map[string]interface{}) map[string]interface{} {
	all := deviceBody(sessionDeviceB)
	for k, v := range body {
		all[k] = v
	}
	return all
}

// postFrom 从指定来源发请求，remoteAddr 为空时用 httptest 默认的外网地址。
func postFrom(t *testing.T, h http.Handler, path, remoteAddr string, header map[string]string, body map[string]interface{}) keyTestResp {
	t.Helper()
	b, err := json.Marshal(asNewClient(body))
	if err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodPost, "/api/v1"+path, strings.NewReader(string(b)))
	if remoteAddr != "" {
		req.RemoteAddr = remoteAddr
	}
	for k, v := range header {
		req.Header.Set(k, v)
	}
	return doKeyTestRequest(t, h, req, "")
}

// TestAuth_MathAnswerIgnored 新版不带答案；旧版先取题，再带对的、错的、作废的答案，都照常登录和注册。
func TestAuth_MathAnswerIgnored(t *testing.T) {
	allowLegacyDevice(t) // 只有旧版会带答案
	_, h := setupSessionTest(t)
	challenge := func(phone string) string {
		r := post(t, h, "/auth/math-challenge", "", map[string]interface{}{"phone_number": phone, "scene": "login"})
		token, _ := r.Data["math_token"].(string)
		if problem, _ := r.Data["problem"].(string); r.Code != conf.SUCCESS || token == "" || problem == "" {
			t.Fatalf("旧版取题失败: %d", r.Code)
		}
		return token
	}
	cases := []map[string]interface{}{
		{},
		{"answer": -9999, "math_token": challenge(sessionTestPhone)}, // 答案不可能是负数
		{"answer": 1, "math_token": "已过期"},
		{"answer": "不是数字", "math_token": nil},
	}
	for i, extra := range cases {
		if r := login(t, h, extra); r.Code != conf.SUCCESS {
			t.Errorf("登录 %v: code got %d", extra, r.Code)
		}
		if r := login(t, h, map[string]interface{}{"answer": extra["answer"], "math_token": extra["math_token"], "password": "wrong-pass-1"}); r.Code != conf.PASSWORD_INCORRECT {
			t.Errorf("密码错误 %v: code got %d", extra, r.Code)
		}
		body := map[string]interface{}{"phone_number": fmt.Sprintf("+659000030%d", i), "username": fmt.Sprintf("mathuser%d", i), "password": keyTestPassword}
		for k, v := range extra {
			body[k] = v
		}
		if r := post(t, h, "/auth/verify-sms", "", body); r.Code != conf.SUCCESS || r.Data["has_password"] != true {
			t.Errorf("注册 %v: code got %d", extra, r.Code)
		}
	}
}

// resetAuthMinuteLimiters 当作过了一分钟，小时桶不动
func resetAuthMinuteLimiters() {
	authIPLimiter = ratelimit.New(authIPMaxPerMin, rateLimitWindow)
	authPhoneIPLimiter = ratelimit.New(authPhoneIPMaxPerMin, rateLimitWindow)
	authPhoneLimiter = ratelimit.New(authPhoneMaxPerMin, rateLimitWindow)
}

// TestAuth_RateLimitedByPhone 同一来源对同一号码、同一号码所有来源合计，各有上限。
func TestAuth_RateLimitedByPhone(t *testing.T) {
	for _, path := range []string{"/auth/login", "/auth/verify-sms"} {
		for name, c := range map[string]struct {
			limit int
			from  func(i int) string
		}{
			"同一来源": {authPhoneIPMaxPerMin, func(int) string { return "198.51.100.1:1000" }},
			"换来源":  {authPhoneMaxPerMin, func(i int) string { return fmt.Sprintf("198.51.100.%d:1000", i+1) }},
		} {
			t.Run(path+"_"+name, func(t *testing.T) {
				_, h := setupSessionTest(t)
				for i := 0; i <= c.limit; i++ {
					// 用户名留空：注册停在参数校验，不真的建账号
					r := postFrom(t, h, path, c.from(i), nil,
						map[string]interface{}{"phone_number": "+6590000401", "password": "wrong-pass-1"})
					if limited := r.Code == conf.SMS_SEND_TOO_FREQUENT; limited != (i == c.limit) {
						t.Fatalf("第 %d 次 code got %d", i+1, r.Code)
					}
				}
			})
		}
	}
}

// TestAuth_OneSourceCannotLockPhone 一个来源不管怎么打，号码的主人换个来源仍能登录。
func TestAuth_OneSourceCannotLockPhone(t *testing.T) {
	const attacker = "203.0.113.77:1"
	victim := func(t *testing.T, h http.Handler) {
		t.Helper()
		r := postFrom(t, h, "/auth/login", "198.51.100.200:1", nil, map[string]interface{}{"phone_number": sessionTestPhone, "password": keyTestPassword})
		if r.Code != conf.SUCCESS {
			t.Errorf("号码主人登录 code got %d", r.Code)
		}
	}
	for _, path := range []string{"/auth/login", "/auth/verify-sms"} {
		t.Run("来源已被限"+path, func(t *testing.T) {
			_, h := setupSessionTest(t)
			for i := 0; i < authIPMaxPerMin; i++ {
				postFrom(t, h, path, attacker, nil, map[string]interface{}{"phone_number": fmt.Sprintf("+65930%05d", i), "password": "wrong-pass-1"})
			}
			for i := 0; i < authPhoneMaxPerMin; i++ {
				postFrom(t, h, path, attacker, nil, map[string]interface{}{"phone_number": sessionTestPhone, "password": "wrong-pass-1"})
			}
			// 只看状态码看不出来：来源的桶拒绝了，号码的桶必须一次都没用
			for i := 0; i < authPhoneIPMaxPerMin; i++ {
				if !authPhoneIPLimiter.Allow("auth:phone:" + sessionTestPhone + "|203.0.113.77") {
					t.Fatalf("被来源桶拒绝的请求占用了号码的桶（第 %d 次）", i+1)
				}
			}
			victim(t, h)
		})
	}
	t.Run("持续打一小时", func(t *testing.T) {
		_, h := setupSessionTest(t)
		for m := 0; m < 60; m++ {
			resetAuthMinuteLimiters()
			for i := 0; i < authPhoneIPMaxPerMin; i++ {
				allowAuthAttempt(sessionTestPhone, "203.0.113.77")
			}
		}
		victim(t, h)
	})
	t.Run("口算题", func(t *testing.T) {
		_, h := setupSessionTest(t)
		body := map[string]interface{}{"phone_number": sessionTestPhone, "scene": "login"}
		for i := 0; i <= mathChallengePhoneMaxPerMin; i++ {
			postFrom(t, h, "/auth/math-challenge", attacker, nil, body)
		}
		if r := postFrom(t, h, "/auth/math-challenge", "198.51.100.200:1", nil, body); r.Code != conf.SUCCESS {
			t.Errorf("旧版取题 code got %d", r.Code)
		}
	})
}

// TestSetPassword_OldPasswordRateLimited 带 token 连猜旧密码会被限，之后填对也不行。
func TestSetPassword_OldPasswordRateLimited(t *testing.T) {
	_, h := setupSessionTest(t)
	tok, _ := signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID})
	for i := 0; i < authPhoneIPMaxPerMin; i++ {
		if r := post(t, h, "/auth/password", tok, map[string]interface{}{"old_password": "guess-1-xx", "new_password": "Whatever-pass-1"}); r.Code != conf.PASSWORD_INCORRECT {
			t.Fatalf("第 %d 次 code got %d", i+1, r.Code)
		}
	}
	if r := post(t, h, "/auth/password", tok, map[string]interface{}{"old_password": keyTestPassword, "new_password": "Whatever-pass-1"}); r.Code != conf.SMS_SEND_TOO_FREQUENT {
		t.Errorf("应被限流 got %d", r.Code)
	}
}

// TestFirstPassword_RateLimited 默认配置下首次设密码：同一出口多个账号互不影响，单个账号换来源也只有 5 次。
func TestFirstPassword_RateLimited(t *testing.T) {
	o, h := setupSessionTest(t)
	const from = "203.0.113.40:1"
	setFirst := func(userID int64, remote string) int64 {
		t.Helper()
		sessionExec(t, o, `UPDATE users SET password_hash = NULL, token_version = 0 WHERE id = ?`, userID)
		_, _ = redis.RDB().Del(fmt.Sprintf("user:tv:%d", userID))
		token, err := utils.GenerateToken(utils.TokenParams{UserID: userID, DeviceID: sessionDeviceB})
		if err != nil {
			t.Fatal(err)
		}
		req := httptest.NewRequest(http.MethodPost, "/api/v1/auth/password", strings.NewReader(`{"new_password":"First-pass-1"}`))
		req.RemoteAddr = remote
		return doKeyTestRequest(t, h, req, token).Code
	}
	const first = int64(990501)
	for id := first; id <= first+passwordlessIPMaxPerHour; id++ {
		sessionExec(t, o, `INSERT INTO users (id, phone_number, username, created_at, updated_at) VALUES (?, ?, ?, NOW(), NOW())`, id, fmt.Sprintf("+65%d", id), fmt.Sprintf("u%d", id))
		sessionExec(t, o, `INSERT INTO devices (user_id, device_id, install_id, device_type, created_at, updated_at) VALUES (?, ?, ?, 'ios', NOW(), NOW())`, id, sessionDeviceB, sessionDeviceB)
		clearCache := func() {
			_, _ = redis.RDB().Del(fmt.Sprintf("user:tv:%d", id))
			_, _ = redis.RDB().Del(fmt.Sprintf("device_sv:%d:%s", id, sessionDeviceB))
		}
		clearCache()
		t.Cleanup(clearCache)
		if code := setFirst(id, from); code != conf.SUCCESS {
			t.Fatalf("同一出口第 %d 个账号 code got %d", id-first+1, code)
		}
	}
	for i := 1; i <= firstPasswordUserMaxPerHour; i++ { // 上面已用掉 1 次
		want := int64(conf.SUCCESS)
		if i == firstPasswordUserMaxPerHour {
			want = conf.SMS_SEND_TOO_FREQUENT
		}
		if code := setFirst(first, fmt.Sprintf("203.0.113.%d:1", 50+i)); code != want {
			t.Fatalf("同一账号第 %d 次 code got %d, want %d", i+1, code, want)
		}
	}
}

// TestFirstPassword_IPTotal 每个来源另有总上限；被拒的账号继续发不占总上限。
func TestFirstPassword_IPTotal(t *testing.T) {
	reset := func() {
		firstPasswordLimiter = ratelimit.New(passwordlessIPMaxPerHour, time.Hour)
		firstPasswordUserLimiter = ratelimit.New(firstPasswordUserMaxPerHour, time.Hour)
		firstPasswordIPLimiter = ratelimit.New(firstPasswordIPMaxPerHour, time.Hour)
	}
	reset()
	t.Cleanup(reset)
	for i := 0; i < 2*firstPasswordIPMaxPerHour; i++ {
		if got := allowFirstPassword(1, "a"); got != (i < firstPasswordUserMaxPerHour) {
			t.Fatalf("同一账号第 %d 次 got %v", i+1, got)
		}
	}
	for i := firstPasswordUserMaxPerHour; i <= firstPasswordIPMaxPerHour; i++ {
		if got := allowFirstPassword(int64(1000+i), "a"); got != (i < firstPasswordIPMaxPerHour) {
			t.Fatalf("同一来源第 %d 次 got %v", i+1, got)
		}
	}
	if !allowFirstPassword(9999, "b") {
		t.Error("别的来源不应受影响")
	}

	switchOff(t, "reject_login_without_password")
	for i := 0; i <= passwordlessIPMaxPerHour; i++ {
		if got := allowFirstPassword(int64(2000+i), "a"); got != (i < passwordlessIPMaxPerHour) {
			t.Errorf("显式关掉后同一来源第 %d 次 got %v", i+1, got)
		}
	}
}

// TestPasswordless_RateLimitedByIP 显式关掉 reject_login_without_password 时：无密码登录、首次设密码，同一来源每小时各 5 次；弱密码不占次数。
func TestPasswordless_RateLimitedByIP(t *testing.T) {
	switchOff(t, "reject_login_without_password")
	o, h := setupSessionTest(t)
	clear := func() { sessionExec(t, o, `UPDATE users SET password_hash = NULL WHERE id = ?`, keyTestUserID) }
	clear()
	const from = "203.0.113.30:1"
	body := map[string]interface{}{"phone_number": sessionTestPhone, "password": "any"}
	var tok string
	for i := 0; i <= passwordlessIPMaxPerHour; i++ {
		r := postFrom(t, h, "/auth/login", from, nil, body)
		want := int64(conf.SUCCESS)
		if i == passwordlessIPMaxPerHour {
			want = conf.SMS_SEND_TOO_FREQUENT
		}
		if r.Code != want {
			t.Fatalf("第 %d 次登录 code got %d", i+1, r.Code)
		}
	}
	r := postFrom(t, h, "/auth/login", "203.0.113.31:1", nil, body)
	if r.Code != conf.SUCCESS {
		t.Fatalf("别的来源 code got %d", r.Code)
	}
	tok, _ = r.Data["token"].(string)
	if r := post(t, h, "/auth/password", tok, map[string]interface{}{"new_password": "123"}); r.Code != conf.PASSWORD_WEAK {
		t.Fatalf("弱密码 code got %d", r.Code)
	}
	for i := 0; i <= passwordlessIPMaxPerHour; i++ {
		clear()
		r := post(t, h, "/auth/password", tok, map[string]interface{}{"new_password": "First-pass-1"})
		if i == passwordlessIPMaxPerHour {
			if r.Code != conf.SMS_SEND_TOO_FREQUENT {
				t.Errorf("超出后 code got %d", r.Code)
			}
			break
		}
		if r.Code != conf.SUCCESS {
			t.Fatalf("第 %d 次首设 code got %d", i+1, r.Code)
		}
		tok, _ = r.Data["token"].(string)
	}
}

// TestSetUserPassword_Conditional 库里的密码不是调用方读到的那个就不写，也不误报成功。
func TestSetUserPassword_Conditional(t *testing.T) {
	o, _ := setupSessionTest(t)
	state := func() (hash string, tv int) {
		t.Helper()
		if err := o.Raw(`SELECT COALESCE(password_hash, ''), token_version FROM users WHERE id = ?`, keyTestUserID).QueryRow(&hash, &tv); err != nil {
			t.Fatal(err)
		}
		return
	}
	for _, empty := range []string{"NULL", "''"} {
		sessionExec(t, o, `UPDATE users SET password_hash = `+empty+` WHERE id = ?`, keyTestUserID)
		if _, err := auth.SetUserPassword(keyTestUserID, "", "HashA", keyTestDeviceID); err != nil {
			t.Fatalf("首次设置（%s）: %v", empty, err)
		}
	}
	_, tv := state()
	for what, old := range map[string]string{"首次设置但已有密码": "", "旧密码不对": "HashX", "只差大小写": "hasha"} {
		if _, err := auth.SetUserPassword(keyTestUserID, old, "HashB", keyTestDeviceID); !errors.Is(err, auth.ErrPasswordChanged) {
			t.Errorf("%s: err=%v", what, err)
		}
		if h, v := state(); h != "HashA" || v != tv {
			t.Errorf("%s: 不应写入，hash=%s tv=%d", what, h, v)
		}
	}
	if got, err := auth.SetUserPassword(keyTestUserID, "HashA", "HashB", keyTestDeviceID); err != nil || got != tv+1 {
		t.Errorf("改密码: tv=%d err=%v", got, err)
	}
}

// TestRegister_TakenUsernameHidesPhone 拿已占用的用户名去注册，看不出手机号有没有注册。
func TestRegister_TakenUsernameHidesPhone(t *testing.T) {
	o, h := setupSessionTest(t)
	sessionExec(t, o, `UPDATE users SET username = 'takenname' WHERE id = ?`, keyTestUserID)
	for _, phone := range []string{sessionTestPhone, "+6590000777"} {
		if r := post(t, h, "/auth/verify-sms", "", asNewClient(map[string]interface{}{"phone_number": phone, "username": "takenname", "password": "Probe-pass-1"})); r.Code != conf.USERNAME_TAKEN {
			t.Errorf("%s code got %d", phone, r.Code)
		}
	}
}

// TestAuth_RateLimitedByIP 同一来源不断换手机号、伪造请求头，到上限后被拒；别的来源不受影响。
func TestAuth_RateLimitedByIP(t *testing.T) {
	const real = "203.0.113.9"
	sources := map[string]struct {
		remote string
		header func(i int) map[string]string
	}{
		"直连后端": {real + ":5000", func(i int) map[string]string {
			return map[string]string{"X-Forwarded-For": fmt.Sprintf("10.1.2.%d", i), "X-Real-IP": fmt.Sprintf("10.1.2.%d", i)}
		}},
		"经过nginx": {"127.0.0.1:5000", func(i int) map[string]string {
			return map[string]string{"X-Forwarded-For": fmt.Sprintf("10.1.2.%d, %s", i, real), "X-Real-IP": real}
		}},
		"nginx只设XFF": {"127.0.0.1:5000", func(i int) map[string]string {
			return map[string]string{"X-Forwarded-For": fmt.Sprintf("10.1.2.%d, %s", i, real), "X-Real-IP": fmt.Sprintf("10.1.2.%d", i)}
		}},
	}
	for path, limit := range map[string]int{"/auth/login": authIPMaxPerMin, "/auth/verify-sms": registerIPMaxPerHour} {
		for name, src := range sources {
			t.Run(path+"_"+name, func(t *testing.T) {
				_, h := setupSessionTest(t)
				for i := 0; i <= limit; i++ {
					r := postFrom(t, h, path, src.remote, src.header(i),
						map[string]interface{}{"phone_number": fmt.Sprintf("+65910%05d", i), "password": "wrong-pass-1"})
					if limited := r.Code == conf.SMS_SEND_TOO_FREQUENT; limited != (i == limit) {
						t.Fatalf("第 %d 次 code got %d", i+1, r.Code)
					}
				}
				r := postFrom(t, h, path, "198.51.100.7:1000", nil, map[string]interface{}{"phone_number": "+6591099999", "password": "wrong-pass-1"})
				if r.Code == conf.SMS_SEND_TOO_FREQUENT {
					t.Error("别的来源不应被限")
				}
			})
		}
	}
}

// TestRegister_DoesNotUseUpLoginQuota 同一出口有人批量注册，不影响别人登录。
func TestRegister_DoesNotUseUpLoginQuota(t *testing.T) {
	_, h := setupSessionTest(t)
	for i := 0; i <= authIPMaxPerMin; i++ {
		post(t, h, "/auth/verify-sms", "", asNewClient(map[string]interface{}{"phone_number": fmt.Sprintf("+65920%05d", i)}))
	}
	if r := login(t, h, deviceBody(sessionDeviceB)); r.Code != conf.SUCCESS {
		t.Errorf("登录 code got %d", r.Code)
	}
}

// TestLogin_LimitDoesNotRevealAccount 限流先于查用户：号码注册没注册，错误码和被限的次数都一样。
func TestLogin_LimitDoesNotRevealAccount(t *testing.T) {
	codes := map[string][]int64{}
	for _, phone := range []string{sessionTestPhone, "+6590000499"} {
		_, h := setupSessionTest(t)
		for i := 0; i <= authPhoneIPMaxPerMin; i++ {
			codes[phone] = append(codes[phone], post(t, h, "/auth/login", "", map[string]interface{}{"phone_number": phone, "password": "wrong-pass-1"}).Code)
		}
	}
	if a, b := fmt.Sprint(codes[sessionTestPhone]), fmt.Sprint(codes["+6590000499"]); a != b {
		t.Errorf("已注册 %s，未注册 %s", a, b)
	}
}

func TestRateLimitIP(t *testing.T) {
	for name, c := range map[string]struct {
		remote, xff, real, want string
	}{
		"直连不看请求头":        {"203.0.113.9:1", "1.1.1.1", "1.1.1.1", "203.0.113.9"},
		"内网地址也不算同机nginx": {"10.0.0.5:1", "1.1.1.1", "", "10.0.0.5"},
		"取最后一段":          {"127.0.0.1:1", "1.1.1.1, 203.0.113.9", "203.0.113.9", "203.0.113.9"},
		"只有X-Real-IP":    {"127.0.0.1:1", "", "203.0.113.9", "203.0.113.9"},
		"两个头不一致":         {"127.0.0.1:1", "203.0.113.9", "1.1.1.1", "127.0.0.1"},
		"不是地址":           {"127.0.0.1:1", "abc", "", "127.0.0.1"},
		"没有请求头":          {"[::1]:1", "", "", "::/64"},
		"IPv6按64位归并":     {"127.0.0.1:1", "2001:db8:1:2:3::4", "", "2001:db8:1:2::/64"},
		"IPv4映射地址":       {"127.0.0.1:1", "::ffff:203.0.113.9", "", "203.0.113.9"},
	} {
		r := httptest.NewRequest(http.MethodPost, "/", nil)
		r.RemoteAddr = c.remote
		if c.xff != "" {
			r.Header.Set("X-Forwarded-For", c.xff)
		}
		if c.real != "" {
			r.Header.Set("X-Real-IP", c.real)
		}
		if got := rateLimitIP(r); got != c.want {
			t.Errorf("%s: got %s, want %s", name, got, c.want)
		}
	}
	// 同名请求头发两行，等同于逗号拼接
	r := httptest.NewRequest(http.MethodPost, "/", nil)
	r.RemoteAddr = "127.0.0.1:1"
	r.Header["X-Forwarded-For"] = []string{"1.1.1.1", "203.0.113.9"}
	if got := rateLimitIP(r); got != "203.0.113.9" {
		t.Errorf("两行请求头: got %s", got)
	}
}
