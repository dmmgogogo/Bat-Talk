package api

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"secure-chat/conf"
	"secure-chat/services/ratelimit"
)

// 登录、注册去掉口算题之后的兼容与限流。环境要求同 key_controller_test.go。

// postFrom 从指定来源发请求，remoteAddr 为空时用 httptest 默认的外网地址。
func postFrom(t *testing.T, h http.Handler, path, remoteAddr string, header map[string]string, body map[string]interface{}) keyTestResp {
	t.Helper()
	b, err := json.Marshal(body)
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

// TestAuth_RateLimitedByPhone 同一手机号换 IP 也会被拒。
func TestAuth_RateLimitedByPhone(t *testing.T) {
	for _, path := range []string{"/auth/login", "/auth/verify-sms", "/auth/register"} {
		t.Run(path, func(t *testing.T) {
			_, h := setupSessionTest(t)
			for i := 0; i <= authPhoneMaxPerMin; i++ {
				// 用户名留空：注册停在参数校验，不真的建账号
				r := postFrom(t, h, path, fmt.Sprintf("198.51.100.%d:1000", i+1), nil,
					map[string]interface{}{"phone_number": "+6590000401", "password": "wrong-pass-1"})
				if limited := r.Code == conf.SMS_SEND_TOO_FREQUENT; limited != (i == authPhoneMaxPerMin) {
					t.Fatalf("第 %d 次 code got %d", i+1, r.Code)
				}
			}
		})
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
	for path, limit := range map[string]int{"/auth/login": authIPMaxPerMin, "/auth/verify-sms": registerIPMaxPerMin, "/auth/register": registerIPMaxPerMin} {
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
		post(t, h, "/auth/verify-sms", "", map[string]interface{}{"phone_number": fmt.Sprintf("+65920%05d", i)})
	}
	if r := login(t, h, nil); r.Code != conf.SUCCESS {
		t.Errorf("登录 code got %d", r.Code)
	}
}

// TestLogin_LimitDoesNotRevealAccount 限流先于查用户：号码注册没注册，错误码和被限的次数都一样。
func TestLogin_LimitDoesNotRevealAccount(t *testing.T) {
	codes := map[string][]int64{}
	for _, phone := range []string{sessionTestPhone, "+6590000499"} {
		_, h := setupSessionTest(t)
		for i := 0; i <= authPhoneMaxPerMin; i++ {
			codes[phone] = append(codes[phone], post(t, h, "/auth/login", "", map[string]interface{}{"phone_number": phone, "password": "wrong-pass-1"}).Code)
		}
	}
	if a, b := fmt.Sprint(codes[sessionTestPhone]), fmt.Sprint(codes["+6590000499"]); a != b {
		t.Errorf("已注册 %s，未注册 %s", a, b)
	}
}

func TestAllowRegisterByIP_HourLimit(t *testing.T) {
	oldMin, oldHour := registerIPLimiter, registerIPHourLimiter
	t.Cleanup(func() { registerIPLimiter, registerIPHourLimiter = oldMin, oldHour })
	registerIPHourLimiter = ratelimit.New(registerIPMaxPerHour, time.Hour)
	for i := 0; i <= registerIPMaxPerHour; i++ {
		registerIPLimiter = ratelimit.New(registerIPMaxPerMin, rateLimitWindow) // 每次都当作新的一分钟
		if ok := allowRegisterByIP("203.0.113.9"); ok != (i < registerIPMaxPerHour) {
			t.Fatalf("第 %d 次 got %v", i+1, ok)
		}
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
