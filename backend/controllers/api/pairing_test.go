// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"secure-chat/conf"
	"secure-chat/models/key"
	"secure-chat/services/ratelimit"
	"secure-chat/utils"

	"secure-chat/pkg/redis"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/server/web"
)

// 扫码授权、公钥记录同步、公钥查询的接口级测试，环境要求同 key_controller_test.go。

const (
	b5User  = int64(990502)
	b5Other = int64(990501) // 另一个账号

	b5NewDevice   = "0123456789abcdef0123456789abcd00" // N
	b5OldDevice   = "0123456789abcdef0123456789abcd01" // O
	b5ThirdDevice = "0123456789abcdef0123456789abcd02" // 同账号的另一台新设备
)

func keyFP(b byte) string { return key.ComputeKeyFingerprint(testKeyBase64(b)) }

func b64(b byte, n int) string { return base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{b}, n)) }

func setupB5Test(t *testing.T) (orm.Ormer, http.Handler) {
	t.Helper()
	o, _ := setupKeyAPITest(t)

	clearCache := func() {
		for _, uid := range []int64{b5User, b5Other} {
			_, _ = redis.RDB().Del(fmt.Sprintf("user:tv:%d", uid))
			for _, d := range []string{b5NewDevice, b5OldDevice, b5ThirdDevice} {
				_, _ = redis.RDB().Del(fmt.Sprintf("device_sv:%d:%s", uid, d), pairingPointerKey(uid, d))
			}
		}
	}
	clearCache()
	t.Cleanup(clearCache)

	for _, uid := range []int64{b5User, b5Other} {
		sessionExec(t, o, `INSERT INTO users (id, phone_number, username, created_at, updated_at, password_hash) VALUES (?, ?, ?, NOW(), NOW(), 'x')`,
			uid, fmt.Sprint(uid), fmt.Sprint("u", uid))
		for _, d := range []string{b5NewDevice, b5OldDevice, b5ThirdDevice} {
			sessionExec(t, o, `INSERT INTO devices (user_id, device_id, install_id, device_name, device_type, created_at, updated_at) VALUES (?, ?, ?, '新手机', 'ios', NOW(), NOW())`,
				uid, d, d)
		}
	}
	pairingSessionLimiter = ratelimit.New(pairingSessionMaxPerHour, time.Hour)
	keyLookupLimiter = ratelimit.New(keyLookupUserMaxPerMin, rateLimitWindow)

	cfg := *web.BConfig
	cfg.CopyRequestBody = true
	h := web.NewControllerRegisterWithCfg(&cfg)
	for path, m := range map[string]string{
		"": "post:CreateSession", "/:id": "get:GetSession", "/:id/received": "post:MarkReceived", "/:id/complete": "post:Complete",
		"/:id/peer": "get:GetPeer", "/:id/payload": "post:SubmitPayload", "/:id/cancel": "post:Cancel",
	} {
		h.Add("/api/v1/pairing/sessions"+path, &PairingController{}, web.WithRouterMethods(&PairingController{}, m))
	}
	h.Add("/api/v1/keys/record-sync", &RecordSyncController{}, web.WithRouterMethods(&RecordSyncController{}, "get:GetRecordSync;put:PutRecordSync"))
	h.Add("/api/v1/keys/identity/lookup", &KeyLookupController{}, web.WithRouterMethods(&KeyLookupController{}, "post:LookupIdentityKeys"))
	for _, p := range bodyLimitPatterns {
		if err := h.InsertFilter(p, web.BeforeStatic, limitRequestBody); err != nil {
			t.Fatal(err)
		}
	}
	return o, h
}

func b5Token(t *testing.T, uid int64, deviceID string, pending bool) string {
	t.Helper()
	params := utils.TokenParams{UserID: uid, DeviceID: deviceID}
	if pending {
		params.State = utils.TokenStatePending
	}
	token, err := utils.GenerateToken(params)
	if err != nil {
		t.Fatal(err)
	}
	return token
}

// b5Call 可以在 goroutine 里用，不调 t.Fatal
func b5Call(h http.Handler, method, path, token string, body interface{}) keyTestResp {
	b, _ := json.Marshal(body)
	req := httptest.NewRequest(method, "/api/v1"+path, bytes.NewReader(b))
	req.Header.Set("Authorization", "Bearer "+token)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	resp := keyTestResp{Code: -1}
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	return resp
}

type pairingEnv struct {
	t       *testing.T
	h       http.Handler
	n, o    string // token
	id      string
	payload map[string]string
}

func newPairing(t *testing.T, h http.Handler) *pairingEnv {
	t.Helper()
	p := &pairingEnv{t: t, h: h, n: b5Token(t, b5User, b5NewDevice, true), o: b5Token(t, b5User, b5OldDevice, false),
		payload: map[string]string{"eph_pub_o": b64(1, 32), "ciphertext": b64(2, 200)}}
	p.id = p.create(p.n)
	return p
}

func (p *pairingEnv) create(token string) string {
	p.t.Helper()
	r := b5Call(p.h, "POST", "/pairing/sessions", token, nil)
	id, _ := r.Data["pairing_id"].(string)
	if r.Code != conf.SUCCESS || !pairingIDPattern.MatchString(id) || r.Data["expires_in"] != float64(pairingWaitingTTL) {
		p.t.Fatalf("建会话失败: %+v", r)
	}
	p.t.Cleanup(func() { _, _ = redis.RDB().Del(pairingKey(id)) })
	return id
}

func (p *pairingEnv) call(step, token string) keyTestResp {
	base := "/pairing/sessions/" + p.id
	switch step {
	case "get":
		return b5Call(p.h, "GET", base, token, nil)
	case "peer":
		return b5Call(p.h, "GET", base+"/peer", token, nil)
	case "payload":
		return b5Call(p.h, "POST", base+"/payload", token, p.payload)
	case "received":
		return b5Call(p.h, "POST", base+"/received", token, map[string]string{"nonce": b64(3, 16)})
	case "complete":
		return b5Call(p.h, "POST", base+"/complete", token, map[string]string{"confirm": b64(4, 32)})
	case "cancel":
		return b5Call(p.h, "POST", base+"/cancel", token, nil)
	}
	panic(step)
}

func (p *pairingEnv) want(step, token string, code int64) keyTestResp {
	p.t.Helper()
	r := p.call(step, token)
	if r.Code != code {
		p.t.Fatalf("%s: code got %d want %d (%s)", step, r.Code, code, r.Msg)
	}
	return r
}

func (p *pairingEnv) wantTTL(max int) {
	p.t.Helper()
	ttl, err := redis.RDB().TTL(pairingKey(p.id))
	if err != nil || ttl > time.Duration(max)*time.Second || ttl < time.Duration(max-5)*time.Second {
		p.t.Fatalf("TTL got %v want 约 %d 秒 (err=%v)", ttl, max, err)
	}
}

func TestPairing_EachStepOnlyOnce(t *testing.T) {
	_, h := setupB5Test(t)
	p := newPairing(t, h)
	p.wantTTL(120)

	// waiting：没有密文，不能跳步
	if r := p.want("get", p.n, conf.SUCCESS); r.Data["status"] != "waiting" || r.Data["ciphertext"] != nil || r.Data["eph_pub_o"] != nil {
		t.Fatalf("waiting: %+v", r.Data)
	}
	if r := p.want("peer", p.o, conf.SUCCESS); r.Data["device_name"] != "新手机" || r.Data["device_type"] != "ios" || r.Data["status"] != "waiting" || r.Data["nonce"] != "" {
		t.Fatalf("peer: %+v", r.Data)
	}
	p.want("received", p.n, conf.PAIRING_STATE_INVALID)
	p.want("complete", p.n, conf.PAIRING_STATE_INVALID)

	// delivered：重设有效期，可以重复读，不能再提交
	if _, err := redis.RDB().Expire(pairingKey(p.id), 30*time.Second); err != nil {
		t.Fatal(err)
	}
	first := p.payload
	p.want("payload", p.o, conf.SUCCESS)
	p.wantTTL(120)
	p.payload = map[string]string{"eph_pub_o": b64(8, 32), "ciphertext": b64(9, 200)}
	p.want("payload", p.o, conf.PAIRING_STATE_INVALID)
	for range 2 {
		if r := p.want("get", p.n, conf.SUCCESS); r.Data["status"] != "delivered" || r.Data["ciphertext"] != first["ciphertext"] || r.Data["eph_pub_o"] != first["eph_pub_o"] {
			t.Fatal("delivered 后读到的不是第一次提交的载荷")
		}
	}
	p.want("complete", p.n, conf.PAIRING_STATE_INVALID)

	// acknowledged：不重新计时
	if _, err := redis.RDB().Expire(pairingKey(p.id), 100*time.Second); err != nil {
		t.Fatal(err)
	}
	p.want("received", p.n, conf.SUCCESS)
	p.wantTTL(100)
	p.want("received", p.n, conf.PAIRING_STATE_INVALID)
	p.want("payload", p.o, conf.PAIRING_STATE_INVALID)
	if r := p.want("peer", p.o, conf.SUCCESS); r.Data["nonce"] != b64(3, 16) || r.Data["confirm"] != "" {
		t.Fatalf("peer: %+v", r.Data)
	}
	if r := p.want("get", p.n, conf.SUCCESS); r.Data["ciphertext"] != first["ciphertext"] {
		t.Fatal("acknowledged 时应仍能读密文")
	}

	// done：密文删除，确认值留 60 秒，不能作废
	p.want("complete", p.n, conf.SUCCESS)
	p.wantTTL(60)
	p.want("complete", p.n, conf.PAIRING_STATE_INVALID)
	p.want("cancel", p.o, conf.PAIRING_STATE_INVALID)
	if r := p.want("get", p.n, conf.SUCCESS); r.Data["status"] != "done" || r.Data["ciphertext"] != nil {
		t.Fatalf("done: %+v", r.Data)
	}
	if ok, err := redis.RDB().HExists(pairingKey(p.id), "ciphertext"); ok || err != nil {
		t.Fatalf("done 后 Redis 里仍有密文: %v", err)
	}
	if r := p.want("peer", p.o, conf.SUCCESS); r.Data["confirm"] != b64(4, 32) {
		t.Fatalf("peer: %+v", r.Data)
	}
}

func TestPairing_ConcurrentSubmitOnlyOneWins(t *testing.T) {
	_, h := setupB5Test(t)
	p := newPairing(t, h)

	const workers = 12
	race := func(fn func(i int) keyTestResp) (winner int) {
		winner = -1
		codes := make([]int64, workers)
		var wg sync.WaitGroup
		for i := range workers {
			wg.Add(1)
			go func() { defer wg.Done(); codes[i] = fn(i).Code }()
		}
		wg.Wait()
		for i, code := range codes {
			if code == conf.SUCCESS && winner < 0 {
				winner = i
			} else if code != conf.PAIRING_STATE_INVALID {
				t.Fatalf("codes=%v", codes)
			}
		}
		if winner < 0 {
			t.Fatalf("没有一个成功: %v", codes)
		}
		return winner
	}

	w := race(func(i int) keyTestResp {
		return b5Call(h, "POST", "/pairing/sessions/"+p.id+"/payload", p.o,
			map[string]string{"eph_pub_o": b64(byte(i), 32), "ciphertext": b64(byte(i), 100)})
	})
	if r := p.want("get", p.n, conf.SUCCESS); r.Data["eph_pub_o"] != b64(byte(w), 32) || r.Data["ciphertext"] != b64(byte(w), 100) {
		t.Fatal("存下的不是成功那次的载荷")
	}
	w = race(func(i int) keyTestResp {
		return b5Call(h, "POST", "/pairing/sessions/"+p.id+"/received", p.n, map[string]string{"nonce": b64(byte(i), 16)})
	})
	if r := p.want("peer", p.o, conf.SUCCESS); r.Data["nonce"] != b64(byte(w), 16) {
		t.Fatal("存下的不是成功那次的 nonce")
	}
}

func TestPairing_OnlyTheRightCaller(t *testing.T) {
	_, h := setupB5Test(t)
	p := newPairing(t, h)
	nSteps, oSteps := []string{"get", "received", "complete"}, []string{"peer", "payload"}

	for _, tc := range []struct {
		name         string
		token        string
		nWant, oWant int64
		cancelWant   int64
	}{
		{"别的账号，设备号相同，正式", b5Token(t, b5Other, b5NewDevice, false), conf.PAIRING_NOT_FOUND, conf.PAIRING_NOT_FOUND, conf.PAIRING_NOT_FOUND},
		{"别的账号，待授权", b5Token(t, b5Other, b5NewDevice, true), conf.PAIRING_NOT_FOUND, conf.DEVICE_NOT_AUTHORIZED, conf.PAIRING_NOT_FOUND},
		{"同账号的另一台待授权设备", b5Token(t, b5User, b5ThirdDevice, true), conf.PAIRING_NOT_FOUND, conf.DEVICE_NOT_AUTHORIZED, conf.PAIRING_NOT_FOUND},
		{"建会话的设备自己，待授权", p.n, 0, conf.DEVICE_NOT_AUTHORIZED, 0},
		{"建会话的设备自己，正式", b5Token(t, b5User, b5NewDevice, false), 0, conf.PAIRING_NOT_FOUND, 0},
		{"已登录设备", p.o, conf.PAIRING_NOT_FOUND, 0, 0},
	} {
		// 两种状态都试，确认不是被状态检查挡下的
		for _, state := range []string{"waiting", "delivered"} {
			if state == "delivered" {
				p.id = p.create(p.n)
				p.want("payload", p.o, conf.SUCCESS)
			}
			check := func(steps []string, want int64) {
				for _, step := range steps {
					if want == 0 {
						continue
					}
					if r := p.call(step, tc.token); r.Code != want || len(r.Data) != 0 {
						t.Errorf("%s/%s/%s: code got %d want %d", tc.name, state, step, r.Code, want)
					}
				}
			}
			check(nSteps, tc.nWant)
			check(oSteps, tc.oWant)
			check([]string{"cancel"}, tc.cancelWant)
		}
		pairingSessionLimiter = ratelimit.New(pairingSessionMaxPerHour, time.Hour)
		p.id = p.create(p.n)
	}

	// 旧版的正式 token 可以当 O，不能建会话
	legacy := b5Token(t, b5User, utils.DefaultDeviceID, false)
	p.want("peer", legacy, conf.CLIENT_UPGRADE_REQUIRED)
	allowLegacyDevice(t)
	p.want("peer", legacy, conf.SUCCESS)
	if r := b5Call(h, "POST", "/pairing/sessions", legacy, nil); r.Code != conf.PARAMS_ERROR {
		t.Errorf("default-device 建会话: code got %d", r.Code)
	}
	// 会话号不合法不进 Redis。待授权 token 更早就被挡下：路径白名单只认 32 位十六进制的会话号
	p.id = "*"
	p.want("get", b5Token(t, b5User, b5NewDevice, false), conf.PAIRING_NOT_FOUND)
	p.want("get", p.n, conf.DEVICE_NOT_AUTHORIZED)
}

func TestPairing_Expiry(t *testing.T) {
	_, h := setupB5Test(t)
	w, d := pairingWaitingTTL, pairingDeliveredTTL
	t.Cleanup(func() { pairingWaitingTTL, pairingDeliveredTTL = w, d })

	pairingWaitingTTL = 1
	p := newPairing(t, h)
	time.Sleep(1200 * time.Millisecond)
	p.want("payload", p.o, conf.PAIRING_NOT_FOUND)
	if ok, _ := redis.RDB().Exists(pairingKey(p.id)); ok {
		t.Fatal("过期后提交不应重新建出键")
	}

	pairingWaitingTTL, pairingDeliveredTTL = w, 1
	p.id = p.create(p.n)
	p.want("payload", p.o, conf.SUCCESS)
	time.Sleep(1200 * time.Millisecond)
	if r := p.want("get", p.n, conf.PAIRING_NOT_FOUND); len(r.Data) != 0 {
		t.Fatal("过期后读到了内容")
	}
	p.want("received", p.n, conf.PAIRING_NOT_FOUND)
	p.want("peer", p.o, conf.PAIRING_NOT_FOUND)
	p.want("cancel", p.o, conf.PAIRING_NOT_FOUND)
}

func TestPairing_CancelFromEachState(t *testing.T) {
	_, h := setupB5Test(t)
	p := newPairing(t, h)
	for i, steps := range [][]string{{}, {"payload"}, {"payload", "received"}} {
		for _, token := range []string{p.n, p.o} {
			p.id = p.create(p.n)
			for _, s := range steps {
				p.want(s, map[string]string{"payload": p.o, "received": p.n}[s], conf.SUCCESS)
			}
			p.want("cancel", token, conf.SUCCESS)
			for _, s := range []string{"get", "received", "complete", "cancel"} {
				p.want(s, p.n, conf.PAIRING_NOT_FOUND)
			}
			p.want("payload", p.o, conf.PAIRING_NOT_FOUND)
		}
		if i == 1 {
			pairingSessionLimiter = ratelimit.New(pairingSessionMaxPerHour, time.Hour)
		}
	}
}

func TestPairing_CreateReplacesOldAndLimits(t *testing.T) {
	o, h := setupB5Test(t)
	p := newPairing(t, h)
	third := b5Token(t, b5User, b5ThirdDevice, true)
	thirdID := p.create(third)
	p.want("payload", p.o, conf.SUCCESS)

	// 并发建 5 个，只剩一个可用，之前那个也作废；别的设备的不受影响
	ids := make([]string, 5)
	var wg sync.WaitGroup
	for i := range ids {
		wg.Add(1)
		go func() {
			defer wg.Done()
			ids[i], _ = b5Call(h, "POST", "/pairing/sessions", p.n, nil).Data["pairing_id"].(string)
		}()
	}
	wg.Wait()
	p.want("get", p.n, conf.PAIRING_NOT_FOUND)
	live := 0
	for _, id := range ids {
		if ok, _ := redis.RDB().Exists(pairingKey(id)); ok {
			live++
		}
	}
	if live != 1 {
		t.Fatalf("剩余会话 got %d want 1", live)
	}
	p.id = thirdID
	p.want("get", third, conf.SUCCESS)

	// 已建 7 次，上限按账号累计
	for range pairingSessionMaxPerHour - 7 {
		p.create(third)
	}
	if r := b5Call(h, "POST", "/pairing/sessions", p.n, nil); r.Code != conf.SMS_SEND_TOO_FREQUENT {
		t.Fatalf("超出上限: code got %d", r.Code)
	}

	sessionExec(t, o, `UPDATE users SET password_hash = NULL WHERE id = ?`, b5Other)
	if r := b5Call(h, "POST", "/pairing/sessions", b5Token(t, b5Other, b5NewDevice, true), nil); r.Code != conf.PASSWORD_NOT_SET {
		t.Fatalf("没有密码: code got %d", r.Code)
	}
}

func TestPairing_RejectsMalformedFields(t *testing.T) {
	_, h := setupB5Test(t)
	p := newPairing(t, h)
	for name, body := range map[string]map[string]string{
		"缺 eph_pub_o": {"ciphertext": b64(1, 100)},
		"公钥 31 字节":    {"eph_pub_o": b64(1, 31), "ciphertext": b64(1, 100)},
		"密文过短":        {"eph_pub_o": b64(1, 32), "ciphertext": b64(1, 28)},
		"密文带换行":       {"eph_pub_o": b64(1, 32), "ciphertext": b64(1, 100) + "\n"},
		"密文超 1 字节":    {"eph_pub_o": b64(1, 32), "ciphertext": b64(1, pairingMaxCiphertext+1)},
	} {
		p.payload = body
		if r := p.call("payload", p.o); r.Code != conf.PARAMS_ERROR {
			t.Errorf("%s: code got %d", name, r.Code)
		}
	}
	p.payload = map[string]string{"eph_pub_o": b64(1, 32), "ciphertext": b64(1, pairingMaxCiphertext)}
	p.want("payload", p.o, conf.SUCCESS)
	if r := b5Call(h, "POST", "/pairing/sessions/"+p.id+"/received", p.n, map[string]string{"nonce": b64(1, 15)}); r.Code != conf.PARAMS_ERROR {
		t.Errorf("nonce 15 字节: code got %d", r.Code)
	}
	p.want("received", p.n, conf.SUCCESS)
	if r := b5Call(h, "POST", "/pairing/sessions/"+p.id+"/complete", p.n, map[string]string{"confirm": ""}); r.Code != conf.PARAMS_ERROR {
		t.Errorf("confirm 为空: code got %d", r.Code)
	}
}

// countingBody 记录被读走的字节数
type countingBody struct {
	r    io.Reader
	read int
}

func (b *countingBody) Read(p []byte) (int, error) {
	n, err := b.r.Read(p)
	b.read += n
	return n, err
}
func (b *countingBody) Close() error { return nil }

// 过滤器不依赖数据库，用 init 里注册到的正式处理器测，漏注册也能发现
func TestBodyLimit_RejectsBeforeReading(t *testing.T) {
	for _, tc := range []struct {
		path  string
		limit int
	}{
		{"/pairing/sessions/x/payload", payloadRequestBodyLimit},
		{"/pairing/sessions/x/received", smallRequestBodyLimit},
		{"/pairing/sessions", smallRequestBodyLimit},
		{"/keys/record-sync", recordSyncBodyLimit},
		{"/keys/identity/lookup", smallRequestBodyLimit},
	} {
		send := func(contentLength int64, encoding string) (*httptest.ResponseRecorder, *countingBody) {
			body := &countingBody{r: strings.NewReader(strings.Repeat("a", tc.limit*3))}
			req := httptest.NewRequest(http.MethodPost, "/api/v1"+tc.path, nil)
			req.Body, req.ContentLength = body, contentLength
			if encoding != "" {
				req.Header.Set("Content-Encoding", encoding)
			}
			rec := httptest.NewRecorder()
			web.BeeApp.Handlers.ServeHTTP(rec, req)
			return rec, body
		}
		rec, body := send(int64(tc.limit+1), "")
		var resp keyTestResp
		if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil || rec.Code != 413 || resp.Code != conf.PARAMS_ERROR || body.read != 0 {
			t.Errorf("%s 超限: status=%d code=%d read=%d", tc.path, rec.Code, resp.Code, body.read)
		}
		if rec, body := send(100, "gzip"); rec.Code != 415 || body.read != 0 {
			t.Errorf("%s gzip: status=%d read=%d", tc.path, rec.Code, body.read)
		}
		// 恰好等于上限的放行（正式处理器没有注册路由，走到 404）
		if rec, _ := send(int64(tc.limit), ""); rec.Code != 404 {
			t.Errorf("%s 等于上限: status=%d", tc.path, rec.Code)
		}
	}
}

func TestBodyLimit_ChunkedIsTruncated(t *testing.T) {
	_, h := setupB5Test(t)
	p := newPairing(t, h)
	b, _ := json.Marshal(map[string]string{"eph_pub_o": b64(1, 32), "ciphertext": b64(1, 100), "pad": strings.Repeat("a", 3*payloadRequestBodyLimit)})
	body := &countingBody{r: bytes.NewReader(b)}
	req := httptest.NewRequest(http.MethodPost, "/api/v1/pairing/sessions/"+p.id+"/payload", nil)
	req.Body, req.ContentLength = body, -1
	if r := doKeyTestRequest(t, h, req, p.o); r.Code != conf.PARAMS_ERROR || body.read > payloadRequestBodyLimit+4096 {
		t.Fatalf("code=%d read=%d", r.Code, body.read)
	}
}

// ==================== 公钥记录同步 ====================

func setupRecordSyncTest(t *testing.T) (orm.Ormer, http.Handler, string) {
	t.Helper()
	o, h := setupB5Test(t)
	ddl, err := os.ReadFile("../../database/migrations/023_create_identity_record_sync.sql")
	if err != nil {
		t.Fatal(err)
	}
	sessionExec(t, o, `DROP TABLE IF EXISTS identity_record_sync`)
	sessionExec(t, o, string(ddl))
	sessionExec(t, o, string(ddl)) // 可重复执行
	return o, h, insertKey(t, o, b5User, 5, true)
}

func insertKey(t *testing.T, o orm.Ormer, uid int64, b byte, withFP bool) string {
	t.Helper()
	sum := keyFP(b)
	stored := sum
	if !withFP {
		stored = ""
	}
	sessionExec(t, o, `INSERT INTO identity_keys (user_id, device_id, identity_key, key_fingerprint, created_at, updated_at) VALUES (?, 'default-device', ?, ?, NOW(), NOW())`,
		uid, testKeyBase64(b), stored)
	return sum
}

func recordBody(base, version int64, fp, blob string) map[string]interface{} {
	return map[string]interface{}{"base_version": base, "version": version, "identity_fp": fp, "blob": blob}
}

func TestRecordSync_ConditionalWrite(t *testing.T) {
	_, h, fp := setupRecordSyncTest(t)
	token := b5Token(t, b5User, b5OldDevice, false)
	put := func(base, version int64, blob string) keyTestResp {
		return b5Call(h, "PUT", "/keys/record-sync", token, recordBody(base, version, fp, blob))
	}
	wantStored := func(version int64, blob string) {
		t.Helper()
		r := b5Call(h, "GET", "/keys/record-sync", token, nil)
		wantFP := fp
		if version == 0 {
			wantFP = ""
		}
		if r.Code != conf.SUCCESS || r.Data["version"] != float64(version) || r.Data["blob"] != blob || r.Data["identity_fp"] != wantFP {
			t.Fatalf("库里的记录不对: %+v", r)
		}
	}
	wantConflict := func(r keyTestResp, current int64) {
		t.Helper()
		if r.Code != conf.RECORD_SYNC_CONFLICT || r.Data["version"] != float64(current) {
			t.Fatalf("应冲突并带当前版本 %d: %+v", current, r)
		}
	}
	a, b, c := b64(1, 50), b64(2, 50), b64(3, 50)

	wantStored(0, "")
	wantConflict(put(3, 4, a), 0) // 没有记录却带了 base
	if r := put(0, 5, a); r.Code != conf.SUCCESS || r.Data["version"] != float64(5) {
		t.Fatalf("首次写入: %+v", r)
	}
	wantConflict(put(0, 9, b), 5)
	wantConflict(put(4, 9, b), 5)
	wantStored(5, a)
	if r := put(5, 6, b); r.Code != conf.SUCCESS {
		t.Fatalf("更新: %+v", r)
	}
	wantConflict(put(5, 7, c), 6)
	wantStored(6, b)

	// 同一个 base 并发写，只有一个成功
	codes := make([]int64, 10)
	var wg sync.WaitGroup
	for i := range codes {
		wg.Add(1)
		go func() { defer wg.Done(); codes[i] = put(6, int64(7+i), b64(byte(10+i), 50)).Code }()
	}
	wg.Wait()
	won := -1
	for i, code := range codes {
		if code == conf.SUCCESS && won < 0 {
			won = i
		} else if code != conf.RECORD_SYNC_CONFLICT {
			t.Fatalf("codes=%v", codes)
		}
	}
	if won < 0 {
		t.Fatalf("没有一个成功: %v", codes)
	}
	wantStored(int64(7+won), b64(byte(10+won), 50))
}

func TestRecordSync_Rejects(t *testing.T) {
	_, h, fp := setupRecordSyncTest(t)
	token := b5Token(t, b5User, b5OldDevice, false)
	ok := b64(1, 50)
	big := strings.Repeat("A", recordSyncMaxBlob)
	for _, tc := range []struct {
		name  string
		token string
		body  map[string]interface{}
		want  int64
	}{
		{"指纹不是当前的", token, recordBody(0, 1, keyFP(6), ok), conf.IDENTITY_KEY_CONFLICT},
		{"服务器没有钥", b5Token(t, b5Other, b5OldDevice, false), recordBody(0, 1, fp, ok), conf.IDENTITY_KEY_CONFLICT},
		{"指纹为空", token, recordBody(0, 1, "", ok), conf.PARAMS_ERROR},
		{"版本等于 base", token, recordBody(1, 1, fp, ok), conf.PARAMS_ERROR},
		{"base 为负", token, recordBody(-1, 1, fp, ok), conf.PARAMS_ERROR},
		{"blob 为空", token, recordBody(0, 1, fp, ""), conf.PARAMS_ERROR},
		{"blob 不是 Base64", token, recordBody(0, 1, fp, "***"), conf.PARAMS_ERROR},
		{"blob 超限", token, recordBody(0, 1, fp, big+"AAAA"), conf.PARAMS_ERROR},
		{"待授权", b5Token(t, b5User, b5NewDevice, true), recordBody(0, 1, fp, ok), conf.DEVICE_NOT_AUTHORIZED},
		{"blob 等于上限", token, recordBody(0, 1, fp, big), conf.SUCCESS},
	} {
		if r := b5Call(h, "PUT", "/keys/record-sync", tc.token, tc.body); r.Code != tc.want {
			t.Errorf("%s: code got %d want %d", tc.name, r.Code, tc.want)
		}
	}
	if r := b5Call(h, "GET", "/keys/record-sync", b5Token(t, b5User, b5NewDevice, true), nil); r.Code != conf.DEVICE_NOT_AUTHORIZED {
		t.Errorf("待授权读取: code got %d", r.Code)
	}
}

// 设备已被移除但会话缓存还是旧值：能过入口校验，锁内要拦下
func TestRecordSync_RemovedDeviceStaleCache(t *testing.T) {
	o, h, fp := setupRecordSyncTest(t)
	token := b5Token(t, b5User, b5OldDevice, false)
	if _, err := ValidateTokenFully(token); err != nil {
		t.Fatal(err)
	}
	sessionExec(t, o, `UPDATE devices SET session_version = 1 WHERE user_id = ? AND install_id = ?`, b5User, b5OldDevice)
	if _, err := ValidateTokenFully(token); err != nil {
		t.Fatalf("前提不成立，入口已经拦下: %v", err)
	}
	if r := b5Call(h, "PUT", "/keys/record-sync", token, recordBody(0, 1, fp, b64(1, 50))); r.Code != conf.TOKEN_INVALID {
		t.Errorf("code got %d", r.Code)
	}
	// 旧版没有自己的设备行，照常可写
	allowLegacyDevice(t)
	legacy := b5Token(t, b5User, utils.DefaultDeviceID, false)
	if r := b5Call(h, "PUT", "/keys/record-sync", legacy, recordBody(0, 1, fp, b64(1, 50))); r.Code != conf.SUCCESS {
		t.Errorf("旧版: code got %d", r.Code)
	}
}

// 重置身份的事务持有 users 行锁时，上传必须等它提交，再按新指纹判断。
func TestRecordSync_WaitsForIdentityReset(t *testing.T) {
	o, h, fp := setupRecordSyncTest(t)
	token := b5Token(t, b5User, b5OldDevice, false)

	tx, err := orm.NewOrm().Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = tx.RollbackUnlessCommit() }()
	for _, q := range []string{
		`SELECT id FROM users WHERE id = 990502 FOR UPDATE`,
		`UPDATE identity_keys SET identity_key = '` + testKeyBase64(6) + `', key_fingerprint = '` + keyFP(6) + `' WHERE user_id = 990502`,
		`DELETE FROM identity_record_sync WHERE user_id = 990502`,
	} {
		if _, err := tx.Raw(q).Exec(); err != nil {
			t.Fatal(err)
		}
	}
	done := make(chan keyTestResp, 1)
	go func() { done <- b5Call(h, "PUT", "/keys/record-sync", token, recordBody(0, 1, fp, b64(1, 50))) }()
	select {
	case r := <-done:
		t.Fatalf("没有等重置提交就返回了: %+v", r)
	case <-time.After(500 * time.Millisecond):
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	if r := <-done; r.Code != conf.IDENTITY_KEY_CONFLICT {
		t.Fatalf("code got %d", r.Code)
	}
	var n int
	if err := o.Raw(`SELECT COUNT(*) FROM identity_record_sync`).QueryRow(&n); err != nil || n != 0 {
		t.Fatalf("旧钥的数据写进去了: n=%d err=%v", n, err)
	}
}

// ==================== 公钥查询 ====================

func setupLookupTest(t *testing.T) (orm.Ormer, http.Handler) {
	t.Helper()
	o, h := setupB5Test(t)
	// 索引与线上一致：都是单列索引，只有 conversations 有用户对唯一键
	for _, stmt := range []string{
		`DROP TABLE IF EXISTS friendships`,
		`CREATE TABLE friendships (id BIGINT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT NOT NULL, friend_id BIGINT NOT NULL, status VARCHAR(20) NOT NULL,
			initiator_id BIGINT NOT NULL DEFAULT 0, message LONGTEXT, created_at DATETIME, updated_at DATETIME, KEY (friend_id), KEY (status), KEY (user_id)) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS conversations`,
		`CREATE TABLE conversations (id BIGINT PRIMARY KEY AUTO_INCREMENT, user_1_id BIGINT NOT NULL, user_2_id BIGINT NOT NULL,
			KEY (user_1_id), KEY (user_2_id), UNIQUE KEY uk_conversations_pair (user_1_id, user_2_id)) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS group_members`,
		`CREATE TABLE group_members (id BIGINT PRIMARY KEY AUTO_INCREMENT, group_id BIGINT NOT NULL, user_id BIGINT NOT NULL,
			is_banned TINYINT(1) NOT NULL DEFAULT 0, KEY (group_id), KEY (user_id)) ENGINE=InnoDB`,
	} {
		sessionExec(t, o, stmt)
	}
	return o, h
}

func TestKeyLookup_OnlyRelatedUsers(t *testing.T) {
	o, h := setupLookupTest(t)
	const (
		friend, convLow, convHigh, groupMate, noFP, multi       = 990510, 990500, 990511, 990512, 990513, 990514
		stranger, pendingReq, exFriend, noKey, banned, inactive = 990520, 990521, 990522, 990523, 990524, 990525
	)
	for i, uid := range []int64{b5User, friend, convLow, convHigh, groupMate, multi, stranger, pendingReq, exFriend, banned} {
		insertKey(t, o, uid, byte(20+i), true)
	}
	insertKey(t, o, noFP, 40, false)
	insertKey(t, o, multi, 41, true) // 第二行，应取 id 小的
	insertKey(t, o, inactive, 42, true)
	sessionExec(t, o, `UPDATE identity_keys SET is_active = 0 WHERE user_id = ?`, inactive)
	for uid, status := range map[int64]string{friend: "accepted", noFP: "accepted", multi: "accepted", noKey: "accepted", inactive: "accepted",
		pendingReq: "pending", exFriend: "deleted"} {
		sessionExec(t, o, `INSERT INTO friendships (user_id, friend_id, status) VALUES (?, ?, ?), (?, ?, ?)`, b5User, uid, status, uid, b5User, status)
	}
	sessionExec(t, o, `INSERT INTO conversations (user_1_id, user_2_id) VALUES (?, ?), (?, ?), (?, ?)`, convLow, b5User, b5User, convHigh, convHigh, stranger)
	sessionExec(t, o, `INSERT INTO group_members (group_id, user_id, is_banned) VALUES (1, ?, 0), (1, ?, 0), (1, ?, 1), (2, ?, 0), (2, ?, 0)`,
		b5User, groupMate, banned, friend, stranger)
	sessionExec(t, o, `INSERT INTO prekeys (user_id, device_id, prekey_id, prekey_data, created_at) VALUES (?, 'default-device', 1, 'x', NOW())`, friend)

	r := b5Call(h, "POST", "/keys/identity/lookup", b5Token(t, b5User, b5OldDevice, false), map[string]interface{}{"user_ids": []int64{
		b5User, friend, friend, convLow, convHigh, groupMate, noFP, multi, stranger, pendingReq, exFriend, noKey, banned, inactive, 990598, 0, -1}})
	if r.Code != conf.SUCCESS {
		t.Fatalf("%+v", r)
	}
	got := map[int64]byte{}
	for _, k := range r.Data["keys"].([]interface{}) {
		m := k.(map[string]interface{})
		if len(m) != 3 {
			t.Fatalf("多出字段: %v", m)
		}
		raw, _ := base64.StdEncoding.DecodeString(m["identity_key"].(string))
		if len(raw) != 32 || m["fingerprint"] != keyFP(raw[0]) {
			t.Fatalf("公钥或指纹不对: %v", m)
		}
		got[int64(m["user_id"].(float64))] = raw[0]
	}
	want := map[int64]byte{friend: 21, convLow: 22, convHigh: 23, groupMate: 24, multi: 25, noFP: 40}
	if fmt.Sprint(got) != fmt.Sprint(want) || len(r.Data["keys"].([]interface{})) != len(want) {
		t.Fatalf("got %v want %v", got, want)
	}
	var unused int
	if err := o.Raw(`SELECT COUNT(*) FROM prekeys WHERE is_used = 0`).QueryRow(&unused); err != nil || unused != 1 {
		t.Fatalf("消耗了 PreKey: unused=%d err=%v", unused, err)
	}
}

func TestKeyLookup_Limits(t *testing.T) {
	_, h := setupLookupTest(t)
	token := b5Token(t, b5User, b5OldDevice, false)
	call := func(token string, n int) keyTestResp {
		ids := make([]int64, n)
		for i := range ids {
			ids[i] = 9000000000000000000 + int64(i) // 最长的 id 也不能撞请求体上限
		}
		return b5Call(h, "POST", "/keys/identity/lookup", token, map[string]interface{}{"user_ids": ids})
	}
	if r := call(token, 101); r.Code != conf.PARAMS_ERROR {
		t.Errorf("101 个: code got %d", r.Code)
	}
	if r := call(token, 0); r.Code != conf.PARAMS_ERROR {
		t.Errorf("0 个: code got %d", r.Code)
	}
	if r := call(b5Token(t, b5User, b5NewDevice, true), 1); r.Code != conf.DEVICE_NOT_AUTHORIZED {
		t.Errorf("待授权: code got %d", r.Code)
	}
	r := call(token, 100)
	if keys, ok := r.Data["keys"].([]interface{}); r.Code != conf.SUCCESS || !ok || len(keys) != 0 {
		t.Errorf("100 个: %+v", r)
	}
	for i := 4; i <= keyLookupUserMaxPerMin; i++ {
		if r := call(token, 1); r.Code != conf.SUCCESS {
			t.Fatalf("第 %d 次: code got %d", i, r.Code)
		}
	}
	if r := call(token, 1); r.Code != conf.SMS_SEND_TOO_FREQUENT {
		t.Errorf("超出上限: code got %d", r.Code)
	}
}

// 数据量足够时每张表都要走索引，不能全表扫描
func TestKeyLookup_UsesIndexes(t *testing.T) {
	o, _ := setupLookupTest(t)
	for _, q := range []string{
		`INSERT INTO friendships (user_id, friend_id, status) SELECT 1 + seq DIV 50, seq, 'accepted' FROM seq_1_to_20000`,
		`INSERT INTO conversations (user_1_id, user_2_id) SELECT 1 + seq DIV 50, 100000 + seq FROM seq_1_to_20000`,
		`INSERT INTO group_members (group_id, user_id) SELECT seq DIV 50, 1 + seq MOD 5000 FROM seq_1_to_20000`,
		`ANALYZE TABLE friendships, conversations, group_members`,
	} {
		sessionExec(t, o, q)
	}
	ids := make([]int64, 100)
	for i := range ids {
		ids[i] = int64(1000 + i)
	}
	in, idArgs := inClause(ids)
	var args []interface{}
	for range 4 {
		args = append(append(args, int64(7)), idArgs...)
	}
	var plan []orm.ParamsList
	if _, err := o.Raw("EXPLAIN "+strings.ReplaceAll(relatedUsersSQL, "%IN%", in), args...).ValuesList(&plan); err != nil {
		t.Fatal(err)
	}
	for _, row := range plan { // 列：id, select_type, table, type, possible_keys, key, ..., rows
		t.Logf("table=%v type=%v key=%v rows=%v", row[2], row[3], row[5], row[8])
		if table := fmt.Sprint(row[2]); !strings.HasPrefix(table, "<union") && (row[3] == "ALL" || row[3] == "index") {
			t.Errorf("%s 没有走索引", table)
		}
	}
}
