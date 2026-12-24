// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/key"
	"secure-chat/utils"

	"secure-chat/pkg/redis"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/server/web"
)

// 待授权 token 的限制、转正挑战、重置身份的接口级测试，环境要求同 key_controller_test.go。

const (
	b2User      = int64(990201)
	b2OtherUser = int64(990202)
	b2DeviceA   = "a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0"
	b2DeviceB   = "b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0"
	b2OtherDev  = "c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0"
)

func clearB2Redis() {
	for _, uid := range []int64{b2User, b2OtherUser} {
		id := strconv.FormatInt(uid, 10)
		for _, pattern := range []string{"user:tv:" + id, "device_sv:" + id + ":*", "activate:*:" + id + ":*", "session_superseded:" + id + ":*"} {
			if keys, _ := redis.RDB().Keys(pattern); len(keys) > 0 {
				_, _ = redis.RDB().Del(keys...)
			}
		}
	}
}

// setupB2Test 两个账号：b2User 有 A、B 两台设备，b2OtherUser 有一台。设备的 session_version 都是 2。
func setupB2Test(t *testing.T) (orm.Ormer, http.Handler) {
	t.Helper()
	o, _ := setupKeyAPITest(t)
	clearB2Redis()
	t.Cleanup(clearB2Redis)
	for uid, phone := range map[int64]string{b2User: "+6590000201", b2OtherUser: "+6590000202"} {
		sessionExec(t, o, `INSERT INTO users (id, phone_number, username, created_at, updated_at, password_hash)
			SELECT ?, ?, 'b2', NOW(), NOW(), password_hash FROM users WHERE id = ?`, uid, phone, keyTestUserID)
	}
	for device, uid := range map[string]int64{b2DeviceA: b2User, b2DeviceB: b2User, b2OtherDev: b2OtherUser} {
		sessionExec(t, o, `INSERT INTO devices (user_id, device_id, install_id, device_type, push_token, session_version, created_at, updated_at)
			VALUES (?, ?, ?, 'ios', ?, 2, NOW(), NOW())`, uid, device, device, "push-"+device)
	}

	cfg := *web.BConfig
	cfg.CopyRequestBody = true
	h := web.NewControllerRegisterWithCfg(&cfg)
	for _, r := range []struct {
		path, method string
		c            web.ControllerInterface
	}{
		{"/auth/activate/challenge", "post:Challenge", &AuthActivateController{}},
		{"/auth/activate", "post:Activate", &AuthActivateController{}},
		{"/auth/password", "post:SetPassword", &AuthController{}},
		{"/auth/refresh-token", "post:RefreshToken", &AuthController{}},
		{"/auth/device-session", "post:DeviceSession", &AuthController{}},
		{"/keys/status", "get:GetKeyStatus", &KeyController{}},
		{"/keys/identity", "post:UploadIdentityKey", &KeyController{}},
		{"/keys/prekeys", "post:UploadPreKeys", &KeyController{}},
		{"/auth/login", "post:Login", &AuthController{}},
		{"/auth/logout", "post:Logout", &AuthController{}},
		{"/devices/register", "post:RegisterDevice", &DeviceController{}},
		{"/devices/push-token", "put:UpdatePushToken", &DeviceController{}},
		{"/devices/:device_type/deactivate", "post:DeactivateDevice", &DeviceController{}},
		{"/devices/list", "get:GetUserDevices", &DeviceController{}},
		{"/devices/remove", "post:RemoveDevice", &DeviceController{}},
		{"/friends/list", "get:GetFriendList", &FriendController{}},
		{"/groups/list", "get:GetUserGroups", &GroupController{}},
		{"/messages/pull", "get:PullNewMessages", &MessageController{}},
	} {
		h.Add("/api/v1"+r.path, r.c, web.WithRouterMethods(r.c, r.method))
	}
	return o, h
}

func b2Token(t *testing.T, p utils.TokenParams) string {
	t.Helper()
	if p.UserID == 0 {
		p.UserID = b2User
	}
	if p.DeviceID != utils.DefaultDeviceID {
		p.DeviceVersion = 2
	}
	token, err := utils.GenerateToken(p)
	if err != nil {
		t.Fatal(err)
	}
	return token
}

func b2Pending(t *testing.T, device string) string {
	return b2Token(t, utils.TokenParams{DeviceID: device, State: utils.TokenStatePending})
}

func b2Formal(t *testing.T, device string) string {
	return b2Token(t, utils.TokenParams{DeviceID: device})
}

// callCode 只取响应码；/devices/list 的 data 是数组，不能用 doKeyTestRequest
func callCode(t *testing.T, h http.Handler, method, path, token string) int64 {
	t.Helper()
	req := httptest.NewRequest(method, path, strings.NewReader(`{}`))
	req.Header.Set("Authorization", "Bearer "+token)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	var resp struct {
		Code int64 `json:"code"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		return int64(rec.Code)
	}
	return resp.Code
}

func b2Identity(t *testing.T, b byte) (*ecdh.PrivateKey, string) {
	t.Helper()
	priv, err := ecdh.X25519().NewPrivateKey(bytes.Repeat([]byte{b}, 32))
	if err != nil {
		t.Fatal(err)
	}
	return priv, base64.StdEncoding.EncodeToString(priv.PublicKey().Bytes())
}

func seedB2Key(t *testing.T, o orm.Ormer, uid int64, pub string) string {
	t.Helper()
	fp := key.ComputeKeyFingerprint(pub)
	sessionExec(t, o, `INSERT INTO identity_keys (user_id, device_id, identity_key, key_fingerprint, created_at, updated_at) VALUES (?, 'default-device', ?, ?, NOW(), NOW())`, uid, pub, fp)
	return fp
}

func deviceFP(t *testing.T, o orm.Ormer, device string) string {
	t.Helper()
	var fp string
	if err := o.Raw(`SELECT identity_fp FROM devices WHERE install_id = ?`, device).QueryRow(&fp); err != nil {
		t.Fatal(err)
	}
	return fp
}

func b2Count(t *testing.T, o orm.Ormer, query string, args ...interface{}) int {
	t.Helper()
	var n int
	if err := o.Raw(query, args...).QueryRow(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

type b2Challenge struct {
	ID         string
	Pub, Nonce []byte
}

func getChallenge(t *testing.T, h http.Handler, token string) b2Challenge {
	t.Helper()
	r := post(t, h, "/auth/activate/challenge", token, nil)
	if r.Code != conf.SUCCESS || r.Data["expires_in"] != float64(60) {
		t.Fatalf("取挑战 got code=%d expires_in=%v", r.Code, r.Data["expires_in"])
	}
	field := func(name string) []byte {
		s, _ := r.Data[name].(string)
		b, err := base64.StdEncoding.DecodeString(s)
		if err != nil || len(b) != 32 {
			t.Fatalf("%s 应为 32 字节的 Base64", name)
		}
		return b
	}
	id, _ := r.Data["challenge_id"].(string)
	return b2Challenge{ID: id, Pub: field("server_pub"), Nonce: field("nonce")}
}

// clientProof 客户端一侧的计算：身份私钥配服务器临时公钥
func clientProof(t *testing.T, priv *ecdh.PrivateKey, uid int64, device string, ch b2Challenge) string {
	t.Helper()
	proof, err := activateProof(priv, ch.Pub, activateContext{
		UserID: uid, DeviceID: device, ChallengeID: ch.ID, ServerPub: ch.Pub, Nonce: ch.Nonce,
		Fingerprint: key.ComputeKeyFingerprint(base64.StdEncoding.EncodeToString(priv.PublicKey().Bytes())),
	})
	if err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(proof)
}

func activate(t *testing.T, h http.Handler, token, id, proof string) keyTestResp {
	t.Helper()
	return post(t, h, "/auth/activate", token, map[string]interface{}{"challenge_id": id, "proof": proof})
}

// 期望值由 Python cryptography 按规格独立算出
func TestActivateProof_Vectors(t *testing.T) {
	raw, err := os.ReadFile("testdata/activate_vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var file struct {
		Vectors []struct {
			Name         string `json:"name"`
			UID          string `json:"uid"`
			DeviceID     string `json:"device_id"`
			ChallengeID  string `json:"challenge_id"`
			IdentityPriv []byte `json:"identity_priv"`
			IdentityPub  []byte `json:"identity_pub"`
			ServerPriv   []byte `json:"server_priv"`
			ServerPub    []byte `json:"server_pub"`
			Nonce        []byte `json:"nonce"`
			Fingerprint  string `json:"fingerprint"`
			InfoHex      string `json:"info_hex"`
			MessageHex   string `json:"message_hex"`
			Proof        []byte `json:"proof"`
		} `json:"vectors"`
		LowOrderPubs [][]byte `json:"low_order_pubs"`
	}
	if err := json.Unmarshal(raw, &file); err != nil || len(file.Vectors) != 2 || len(file.LowOrderPubs) != 2 {
		t.Fatalf("向量文件不完整: %v", err)
	}
	for _, v := range file.Vectors {
		uid, err := strconv.ParseInt(v.UID, 10, 64)
		if err != nil {
			t.Fatal(err)
		}
		ac := activateContext{UserID: uid, DeviceID: v.DeviceID, ChallengeID: v.ChallengeID, ServerPub: v.ServerPub, Nonce: v.Nonce, Fingerprint: v.Fingerprint}
		if got := hex.EncodeToString(activateInfo(ac)); got != v.InfoHex {
			t.Errorf("%s: info got %s", v.Name, got)
		}
		if got := hex.EncodeToString(activateMessage(ac)); got != v.MessageHex {
			t.Errorf("%s: 消息 got %s", v.Name, got)
		}
		for side, pair := range map[string][2][]byte{"服务器": {v.ServerPriv, v.IdentityPub}, "客户端": {v.IdentityPriv, v.ServerPub}} {
			priv, err := ecdh.X25519().NewPrivateKey(pair[0])
			if err != nil {
				t.Fatal(err)
			}
			got, err := activateProof(priv, pair[1], ac)
			if err != nil || !bytes.Equal(got, v.Proof) {
				t.Errorf("%s %s: proof 不符 err=%v", v.Name, side, err)
			}
		}
	}
	priv, _ := b2Identity(t, 7)
	for _, pub := range file.LowOrderPubs {
		if _, err := activateProof(priv, pub, activateContext{}); err == nil {
			t.Errorf("低阶公钥 %x 应被拒绝", pub)
		}
	}
}

func TestIsPendingAllowed(t *testing.T) {
	const id = "0123456789abcdef0123456789abcdef"
	allowed := []string{
		"POST /api/v1/auth/activate/challenge", "POST /api/v1/auth/activate", "GET /api/v1/keys/status",
		"POST /api/v1/keys/identity", "POST /api/v1/auth/password", "POST /api/v1/pairing/sessions",
		"GET /api/v1/pairing/sessions/" + id, "POST /api/v1/pairing/sessions/" + id + "/received",
		"POST /api/v1/pairing/sessions/" + id + "/complete", "POST /api/v1/pairing/sessions/" + id + "/cancel",
	}
	denied := []string{
		// 方法不对
		"GET /api/v1/keys/identity", "POST /api/v1/keys/status", "HEAD /api/v1/keys/status", "GET /api/v1/pairing/sessions",
		"POST /api/v1/pairing/sessions/" + id, "GET /api/v1/pairing/sessions/" + id + "/received",
		// 已登录设备一侧的配对接口
		"GET /api/v1/pairing/sessions/" + id + "/peer", "POST /api/v1/pairing/sessions/" + id + "/payload",
		// 路径变形
		"POST /api/v1/auth/activate/", "POST //api/v1/auth/activate", "POST /API/v1/auth/activate", "POST /api/v1/auth/activate.json",
		"GET /api/v1/keys/status/../../friends/list", "GET /api/v1/pairing/sessions/../../friends/list",
		"GET /api/v1/pairing/sessions/" + id + "/../../../friends/list", "GET /api/v1/pairing/sessions/" + id + "\n",
		"GET /api/v1/pairing/sessions/" + strings.ToUpper(id), "GET /api/v1/pairing/sessions/abc",
		"GET /x/api/v1/keys/status", "GET /api/v1/ws/connect", "GET /api/v1/friends/list",
	}
	for want, list := range map[bool][]string{true: allowed, false: denied} {
		for _, route := range list {
			method, path, _ := strings.Cut(route, " ")
			if got := isPendingAllowed(method, path); got != want {
				t.Errorf("%q got %v, want %v", route, got, want)
			}
		}
	}
}

func TestPendingToken_OnlyWhitelistedRoutes(t *testing.T) {
	_, h := setupB2Test(t)
	pending, formal := b2Pending(t, b2DeviceA), b2Formal(t, b2DeviceA)
	for _, route := range []string{
		"GET /api/v1/friends/list", "GET /api/v1/groups/list", "GET /api/v1/messages/pull", "GET /api/v1/devices/list",
		"POST /api/v1/devices/remove", "POST /api/v1/keys/prekeys", "POST /api/v1/auth/device-session",
		// 路由会把这几条整理成 /devices/list
		"GET /api/v1/keys/status/../../devices/list", "GET //api/v1/devices/list", "GET /api/v1/devices/list/",
		"GET /api/v1/pairing/sessions/0123456789abcdef0123456789abcdef/../../../devices/list",
	} {
		method, path, _ := strings.Cut(route, " ")
		if got := callCode(t, h, method, path, pending); got != conf.DEVICE_NOT_AUTHORIZED {
			t.Errorf("待授权 %s: code got %d", route, got)
		}
		if strings.HasSuffix(strings.TrimSuffix(path, "/"), "/devices/list") {
			if got := callCode(t, h, method, path, formal); got != conf.SUCCESS {
				t.Errorf("前提不成立：正式 token 应能走到 %s, got %d", route, got)
			}
		}
	}
	if got := callCode(t, h, http.MethodGet, "/api/v1/keys/status", pending); got != conf.SUCCESS {
		t.Errorf("/keys/status 应放行, got %d", got)
	}
}

func TestPrepare_RequireDeviceID(t *testing.T) {
	_, h := setupB2Test(t)
	legacy := b2Formal(t, utils.DefaultDeviceID)
	t.Run("显式关掉", func(t *testing.T) {
		allowLegacyDevice(t)
		if got := callCode(t, h, http.MethodGet, "/api/v1/devices/list", legacy); got != conf.SUCCESS {
			t.Fatalf("旧版应放行, got %d", got)
		}
	})
	if got := callCode(t, h, http.MethodGet, "/api/v1/devices/list", legacy); got != conf.CLIENT_UPGRADE_REQUIRED {
		t.Errorf("旧版应要求升级, got %d", got)
	}
	if r := post(t, h, "/auth/device-session", legacy, deviceBody(sessionDeviceB)); r.Code != conf.SUCCESS {
		t.Errorf("换设备号的接口应放行, got %d", r.Code)
	}
	if got := callCode(t, h, http.MethodGet, "/api/v1/devices/list", b2Formal(t, b2DeviceA)); got != conf.SUCCESS {
		t.Errorf("带设备号的应放行, got %d", got)
	}
}

func TestActivate_Success(t *testing.T) {
	o, h := setupB2Test(t)
	priv, pub := b2Identity(t, 1)
	fp := seedB2Key(t, o, b2User, pub)
	pending := b2Pending(t, b2DeviceA)

	ch := getChallenge(t, h, pending)
	challengeKey := activateChallengeKey(&utils.Claims{UserID: b2User, DeviceID: b2DeviceA}, ch.ID)
	if ttl, err := redis.RDB().TTL(challengeKey); err != nil || ttl <= 0 || ttl > time.Minute {
		t.Fatalf("挑战应在 60 秒内过期, got %v %v", ttl, err)
	}
	proof := clientProof(t, priv, b2User, b2DeviceA, ch)
	r := activate(t, h, pending, ch.ID, proof)
	if r.Code != conf.SUCCESS || r.Data["auth_state"] != dto.AuthStateFull || r.Data["device_id"] != b2DeviceA {
		t.Fatalf("got code=%d state=%v", r.Code, r.Data["auth_state"])
	}
	for _, f := range []string{"token", "refresh_token"} {
		s, claims := tokenClaims(t, r, f)
		if claims.IsPending() || claims.DeviceID != b2DeviceA || claims.DeviceVersion != 2 || claims.UserID != b2User {
			t.Fatalf("%s 的声明不符: st=%d dv=%d", f, claims.State, claims.DeviceVersion)
		}
		if got := callCode(t, h, http.MethodGet, "/api/v1/devices/list", s); got != conf.SUCCESS {
			t.Fatalf("%s 应是正式的, got %d", f, got)
		}
	}
	if got := deviceFP(t, o, b2DeviceA); got != fp {
		t.Fatalf("设备行指纹 got %q", got)
	}
	if deviceFP(t, o, b2DeviceB) != "" {
		t.Fatal("不应改动另一台设备")
	}
	if r := activate(t, h, pending, ch.ID, proof); r.Code != conf.ACTIVATE_FAILED || r.Data != nil {
		t.Fatalf("同一挑战不能用两次, got %d", r.Code)
	}
}

func TestActivate_Rejected(t *testing.T) {
	o, h := setupB2Test(t)
	priv, pub := b2Identity(t, 1)
	wrong, _ := b2Identity(t, 2)
	seedB2Key(t, o, b2User, pub)
	seedB2Key(t, o, b2OtherUser, pub)
	pendingA, pendingB := b2Pending(t, b2DeviceA), b2Pending(t, b2DeviceB)
	other := b2Token(t, utils.TokenParams{UserID: b2OtherUser, DeviceID: b2OtherDev, State: utils.TokenStatePending})
	mustFail := func(name string, r keyTestResp) {
		t.Helper()
		if r.Code != conf.ACTIVATE_FAILED || r.Data != nil {
			t.Errorf("%s: code got %d", name, r.Code)
		}
	}

	ch := getChallenge(t, h, pendingA)
	mustFail("私钥不对", activate(t, h, pendingA, ch.ID, clientProof(t, wrong, b2User, b2DeviceA, ch)))
	mustFail("失败后再交正确的", activate(t, h, pendingA, ch.ID, clientProof(t, priv, b2User, b2DeviceA, ch)))

	ch = getChallenge(t, h, pendingA)
	keyName := activateChallengeKey(&utils.Claims{UserID: b2User, DeviceID: b2DeviceA}, ch.ID)
	if ok, err := redis.RDB().Cli().PExpire(context.Background(), keyName, time.Millisecond).Result(); err != nil || !ok {
		t.Fatalf("设置过期失败: %v %v", ok, err)
	}
	time.Sleep(20 * time.Millisecond)
	mustFail("已过期", activate(t, h, pendingA, ch.ID, clientProof(t, priv, b2User, b2DeviceA, ch)))

	ch = getChallenge(t, h, pendingA)
	mustFail("另一台设备", activate(t, h, pendingB, ch.ID, clientProof(t, priv, b2User, b2DeviceB, ch)))
	mustFail("另一个账号", activate(t, h, other, ch.ID, clientProof(t, priv, b2OtherUser, b2OtherDev, ch)))
	for _, d := range []string{b2DeviceA, b2DeviceB, b2OtherDev} {
		if deviceFP(t, o, d) != "" {
			t.Errorf("被拒绝时不应写 %s 的指纹", d)
		}
	}
	if r := activate(t, h, pendingA, ch.ID, clientProof(t, priv, b2User, b2DeviceA, ch)); r.Code != conf.SUCCESS {
		t.Errorf("别人拿着挑战号不应消耗掉它, got %d", r.Code)
	}

	ok := base64.StdEncoding.EncodeToString(make([]byte, 32))
	for name, body := range map[string][2]string{
		"挑战号带冒号": {"0123456789abcdef:0123456789abcde", ok}, "挑战号为空": {"", ok},
		"proof 太短": {ch.ID, "AAAA"}, "proof 不是 Base64": {ch.ID, "***"},
	} {
		if r := activate(t, h, pendingB, body[0], body[1]); r.Code != conf.PARAMS_ERROR {
			t.Errorf("%s: code got %d", name, r.Code)
		}
	}
	allowLegacyDevice(t)
	for name, token := range map[string]string{"正式": b2Formal(t, b2DeviceA), "旧版": b2Formal(t, utils.DefaultDeviceID)} {
		if r := post(t, h, "/auth/activate/challenge", token, nil); r.Code != conf.PARAMS_ERROR {
			t.Errorf("%s token 不需要授权, got %d", name, r.Code)
		}
	}
}

// 服务器上的公钥是低阶点时 dh 恒为零，任何人都能算出 proof
func TestActivate_LowOrderIdentityKey(t *testing.T) {
	o, h := setupB2Test(t)
	seedB2Key(t, o, b2User, base64.StdEncoding.EncodeToString(make([]byte, 32)))
	pending := b2Pending(t, b2DeviceA)
	ch := getChallenge(t, h, pending)
	if r := activate(t, h, pending, ch.ID, base64.StdEncoding.EncodeToString(make([]byte, 32))); r.Code != conf.ACTIVATE_FAILED {
		t.Fatalf("code got %d", r.Code)
	}
}

func TestActivate_FailureLimit(t *testing.T) {
	o, h := setupB2Test(t)
	priv, pub := b2Identity(t, 1)
	seedB2Key(t, o, b2User, pub)
	pending := b2Pending(t, b2DeviceA)
	bad := base64.StdEncoding.EncodeToString(make([]byte, 32))
	failKey := activateFailureKey(&utils.Claims{UserID: b2User, DeviceID: b2DeviceA})

	for i := 0; i < activateMaxFailures-1; i++ {
		if r := activate(t, h, pending, getChallenge(t, h, pending).ID, bad); r.Code != conf.ACTIVATE_FAILED {
			t.Fatalf("第 %d 次 got %d", i+1, r.Code)
		}
	}
	if ttl, err := redis.RDB().TTL(failKey); err != nil || ttl <= 0 || ttl > time.Hour {
		t.Fatalf("失败计数应在一小时内过期, got %v %v", ttl, err)
	}
	ch := getChallenge(t, h, pending)
	if r := activate(t, h, pending, ch.ID, clientProof(t, priv, b2User, b2DeviceA, ch)); r.Code != conf.SUCCESS {
		t.Fatalf("没到上限应能成功, got %d", r.Code)
	}
	sessionExec(t, o, `UPDATE devices SET identity_fp = '' WHERE install_id = ?`, b2DeviceA)

	// 并发提交也不能超过上限
	const n = 20
	ids := make([]string, n)
	for i := range ids {
		ids[i] = getChallenge(t, h, pending).ID
	}
	codes := make([]int64, n)
	var wg sync.WaitGroup
	for i := range ids {
		wg.Add(1)
		go func() {
			defer wg.Done()
			codes[i] = activate(t, h, pending, ids[i], bad).Code
		}()
	}
	wg.Wait()
	count := map[int64]int{}
	for _, c := range codes {
		count[c]++
	}
	if count[conf.ACTIVATE_FAILED] != activateMaxFailures || count[conf.SMS_SEND_TOO_FREQUENT] != n-activateMaxFailures {
		t.Fatalf("并发失败的结果分布不符: %v", count)
	}
	ch = getChallenge(t, h, pending)
	if r := activate(t, h, pending, ch.ID, clientProof(t, priv, b2User, b2DeviceA, ch)); r.Code != conf.SMS_SEND_TOO_FREQUENT {
		t.Fatalf("到上限后正确的也应被拒, got %d", r.Code)
	}
	if deviceFP(t, o, b2DeviceA) != "" {
		t.Fatal("被限次时不应写指纹")
	}
	pendingB := b2Pending(t, b2DeviceB)
	ch = getChallenge(t, h, pendingB)
	if r := activate(t, h, pendingB, ch.ID, clientProof(t, priv, b2User, b2DeviceB, ch)); r.Code != conf.SUCCESS {
		t.Fatalf("另一台设备不受影响, got %d", r.Code)
	}
}

func TestActivate_ConcurrentReuse(t *testing.T) {
	o, h := setupB2Test(t)
	priv, pub := b2Identity(t, 1)
	seedB2Key(t, o, b2User, pub)
	pending := b2Pending(t, b2DeviceA)
	ch := getChallenge(t, h, pending)
	proof := clientProof(t, priv, b2User, b2DeviceA, ch)
	codes := make([]int64, activateMaxFailures)
	var wg sync.WaitGroup
	for i := range codes {
		wg.Add(1)
		go func() {
			defer wg.Done()
			codes[i] = activate(t, h, pending, ch.ID, proof).Code
		}()
	}
	wg.Wait()
	ok := 0
	for _, c := range codes {
		if c == conf.SUCCESS {
			ok++
		}
	}
	if ok != 1 {
		t.Fatalf("同一挑战并发提交应只成功一次, got %v", codes)
	}
}

// 缓存里还是旧会话版本时，已被移除的设备能通过入口校验，但不能转正、不能动公钥。
func TestRemovedDevice_StaleCacheCannotWrite(t *testing.T) {
	o, h := setupB2Test(t)
	priv, pub := b2Identity(t, 1)
	fp := seedB2Key(t, o, b2User, pub)
	pending := b2Pending(t, b2DeviceA)
	ch := getChallenge(t, h, pending) // 顺带把缓存写热
	sessionExec(t, o, `UPDATE devices SET session_version = 3 WHERE install_id = ?`, b2DeviceA)
	if _, err := ValidateTokenFully(pending); err != nil {
		t.Fatalf("前提不成立：缓存应仍是旧值, got %v", err)
	}
	if r := activate(t, h, pending, ch.ID, clientProof(t, priv, b2User, b2DeviceA, ch)); r.Code != conf.TOKEN_INVALID {
		t.Errorf("转正 code got %d", r.Code)
	}
	_, pub2 := b2Identity(t, 2)
	if r := post(t, h, "/keys/identity", pending, resetBody(pub2, fp)); r.Code != conf.TOKEN_INVALID {
		t.Errorf("重置 code got %d", r.Code)
	}
	if deviceFP(t, o, b2DeviceA) != "" || b2Count(t, o, `SELECT COUNT(*) FROM identity_keys WHERE identity_key = ?`, pub) != 1 {
		t.Error("不应有任何改动")
	}
}

func resetBody(pub, expected string) map[string]interface{} {
	return map[string]interface{}{"registration_id": 1, "identity_key": pub, "expected_fingerprint": expected,
		"reset_identity": true, "password": keyTestPassword}
}

func seedResetData(t *testing.T, o orm.Ormer) {
	t.Helper()
	for _, uid := range []int64{b2User, b2OtherUser} {
		sessionExec(t, o, "INSERT INTO identity_record_sync (user_id, version, identity_fp, `blob`, updated_at) VALUES (?, 1, '', 'x', NOW())", uid)
		// 两行互为分发者：只能按收件人删
		for _, group := range []int{1, 2} {
			sessionExec(t, o, `INSERT INTO group_encrypted_keys (group_id, user_id, encrypted_key, distributor_user_id) VALUES (?, ?, 'x', ?)`,
				group, uid, b2User+b2OtherUser-uid)
		}
	}
}

func TestResetIdentity_FromPendingDevice(t *testing.T) {
	o, h := setupB2Test(t)
	_, pub1 := b2Identity(t, 1)
	_, pub2 := b2Identity(t, 2)
	fp1 := seedB2Key(t, o, b2User, pub1)
	sessionExec(t, o, `UPDATE devices SET identity_fp = ? WHERE install_id = ?`, fp1, b2DeviceB)
	seedResetData(t, o)
	pending, formalB := b2Pending(t, b2DeviceA), b2Formal(t, b2DeviceB)

	without := func(field string) map[string]interface{} {
		b := resetBody(pub2, fp1)
		delete(b, field)
		return b
	}
	for name, body := range map[string]map[string]interface{}{
		"没带重置标志": without("reset_identity"), "没带期望指纹": without("expected_fingerprint"),
	} {
		if r := post(t, h, "/keys/identity", pending, body); r.Code != conf.DEVICE_NOT_AUTHORIZED {
			t.Errorf("%s: code got %d", name, r.Code)
		}
	}
	if r := post(t, h, "/keys/identity", pending, without("password")); r.Code != conf.PASSWORD_REQUIRED {
		t.Errorf("没带密码: code got %d", r.Code)
	}
	// 重传当前公钥：公钥是公开的，不能算作证明
	if r := post(t, h, "/keys/identity", pending, resetBody(pub1, fp1)); r.Code != conf.SUCCESS || r.Data["token"] != nil {
		t.Errorf("重传同一把钥应幂等且不给 token, got %d", r.Code)
	}
	if deviceFP(t, o, b2DeviceA) != "" || b2Count(t, o, `SELECT COUNT(*) FROM identity_keys WHERE identity_key = ?`, pub1) != 1 ||
		b2Count(t, o, `SELECT COUNT(*) FROM identity_record_sync`) != 2 || b2Count(t, o, `SELECT COUNT(*) FROM group_encrypted_keys`) != 4 {
		t.Fatal("真正重置之前不应有任何改动")
	}

	r := post(t, h, "/keys/identity", pending, resetBody(pub2, fp1))
	if r.Code != conf.SUCCESS {
		t.Fatalf("重置应成功, got %d", r.Code)
	}
	for _, f := range []string{"token", "refresh_token"} {
		s, claims := tokenClaims(t, r, f)
		if claims.IsPending() || claims.DeviceID != b2DeviceA || claims.DeviceVersion != 2 || claims.TokenVersion != 1 {
			t.Fatalf("%s 的声明不符: st=%d dv=%d tv=%d", f, claims.State, claims.DeviceVersion, claims.TokenVersion)
		}
		if got := callCode(t, h, http.MethodGet, "/api/v1/devices/list", s); got != conf.SUCCESS {
			t.Fatalf("%s 应是正式的, got %d", f, got)
		}
	}
	if deviceFP(t, o, b2DeviceA) != key.ComputeKeyFingerprint(pub2) || deviceFP(t, o, b2DeviceB) != fp1 {
		t.Fatal("只应把当前设备的指纹写为新指纹")
	}
	if got := callCode(t, h, http.MethodGet, "/api/v1/devices/list", formalB); got != conf.TOKEN_INVALID {
		t.Fatalf("其他设备应下线, got %d", got)
	}
	for _, table := range []string{"identity_record_sync", "group_encrypted_keys"} {
		mine := b2Count(t, o, `SELECT COUNT(*) FROM `+table+` WHERE user_id = ?`, b2User)
		others := b2Count(t, o, `SELECT COUNT(*) FROM `+table+` WHERE user_id = ?`, b2OtherUser)
		if mine != 0 || others == 0 {
			t.Errorf("%s: 自己的剩 %d 行, 别人的剩 %d 行", table, mine, others)
		}
	}
}

func TestResetIdentity_CleanupFailureRollsBack(t *testing.T) {
	o, h := setupB2Test(t)
	_, pub1 := b2Identity(t, 1)
	_, pub2 := b2Identity(t, 2)
	fp1 := seedB2Key(t, o, b2User, pub1)
	seedResetData(t, o)
	sessionExec(t, o, `DROP TABLE group_encrypted_keys`)
	if r := post(t, h, "/keys/identity", b2Pending(t, b2DeviceA), resetBody(pub2, fp1)); r.Code != conf.SERVER_ERROR {
		t.Fatalf("code got %d", r.Code)
	}
	if deviceFP(t, o, b2DeviceA) != "" || b2Count(t, o, `SELECT COUNT(*) FROM identity_keys WHERE identity_key = ?`, pub1) != 1 ||
		b2Count(t, o, `SELECT COUNT(*) FROM identity_record_sync`) != 2 || b2Count(t, o, `SELECT token_version FROM users WHERE id = ?`, b2User) != 0 {
		t.Fatal("清理失败必须整体回滚")
	}
}

func TestFirstUpload_MarksUploadingDevice(t *testing.T) {
	_, pub := b2Identity(t, 1)
	fp := key.ComputeKeyFingerprint(pub)
	body := map[string]interface{}{"registration_id": 1, "identity_key": pub, "expected_fingerprint": ""}
	allowLegacyDevice(t)
	for device, want := range map[string]string{b2DeviceA: fp, utils.DefaultDeviceID: ""} {
		o, h := setupB2Test(t)
		if r := post(t, h, "/keys/identity", b2Formal(t, device), body); r.Code != conf.SUCCESS {
			t.Fatalf("首次上传 got %d", r.Code)
		}
		if got := deviceFP(t, o, b2DeviceA); got != want {
			t.Errorf("%s 上传后设备 A 的指纹 got %q, want %q", device, got, want)
		}
		if deviceFP(t, o, b2DeviceB) != "" {
			t.Error("不应改动另一台设备")
		}
	}
}

// TestLegacyExchange_PasswordlessActivates 没有密码的老账号升级后：只剩 refresh token，续期 → 换证（待授权）→
// 挑战转正 → 设密码 → 用新密码登录。换证之后、转正之前读不到任何内容；没有身份私钥的转不了正。
func TestLegacyExchange_PasswordlessActivates(t *testing.T) {
	o, h := setupB2Test(t)
	priv, pub := b2Identity(t, 1)
	other, _ := b2Identity(t, 2)
	fp := seedB2Key(t, o, b2User, pub)
	sessionExec(t, o, `UPDATE users SET password_hash = NULL WHERE id = ?`, b2User)
	const device = sessionDeviceB

	refresh, err := utils.GenerateRefreshToken(utils.TokenParams{UserID: b2User, DeviceID: utils.DefaultDeviceID})
	if err != nil {
		t.Fatal(err)
	}
	legacy, _ := tokenClaims(t, refreshWith(t, h, refresh), "token")
	r := post(t, h, "/auth/device-session", legacy, deviceBody(device))
	pending, _ := tokenClaims(t, r, "token")
	if r.Data["auth_state"] != dto.AuthStatePending || deviceFP(t, o, device) != "" {
		t.Fatalf("换证后应待授权且不记指纹, got %v", r.Data["auth_state"])
	}
	if got := callCode(t, h, http.MethodGet, "/api/v1/devices/list", pending); got != conf.DEVICE_NOT_AUTHORIZED {
		t.Errorf("转正之前 got %d", got)
	}

	ch := getChallenge(t, h, pending)
	if r = activate(t, h, pending, ch.ID, clientProof(t, other, b2User, device, ch)); r.Code != conf.ACTIVATE_FAILED {
		t.Errorf("别的私钥 got %d", r.Code)
	}
	ch = getChallenge(t, h, pending)
	r = activate(t, h, pending, ch.ID, clientProof(t, priv, b2User, device, ch))
	full, _ := tokenClaims(t, r, "token")
	if r.Data["auth_state"] != dto.AuthStateFull || deviceFP(t, o, device) != fp {
		t.Fatalf("转正后 got %v", r.Data["auth_state"])
	}
	if r = post(t, h, "/auth/password", full, map[string]interface{}{"new_password": keyTestPassword}); r.Code != conf.SUCCESS {
		t.Fatalf("设密码 got %d", r.Code)
	}
	if token, _ := tokenClaims(t, r, "token"); callCode(t, h, http.MethodGet, "/api/v1/devices/list", token) != conf.SUCCESS {
		t.Error("设密码后应能继续使用")
	}
}

// TestLegacyExchange_NoServerKey 从没登记过公钥的账号：换证直接正式，能首次上传公钥，这台设备随之记上指纹。
func TestLegacyExchange_NoServerKey(t *testing.T) {
	o, h := setupB2Test(t)
	_, pub := b2Identity(t, 1)
	r := post(t, h, "/auth/device-session", b2Formal(t, utils.DefaultDeviceID), deviceBody(sessionDeviceB))
	token, _ := tokenClaims(t, r, "token")
	if r.Data["auth_state"] != dto.AuthStateFull {
		t.Fatalf("got %v", r.Data["auth_state"])
	}
	if r = post(t, h, "/keys/identity", token, map[string]interface{}{"registration_id": 1, "identity_key": pub, "expected_fingerprint": ""}); r.Code != conf.SUCCESS {
		t.Fatalf("首次上传 got %d", r.Code)
	}
	if deviceFP(t, o, sessionDeviceB) != key.ComputeKeyFingerprint(pub) {
		t.Error("上传后应记上指纹")
	}
}

// TestFirstUpload_SupersedesOthers 账号还没有公钥时，几台设备都直接拿到正式登录。其中一台首次登记公钥后，
// 其他的要重新登录、证明持有这把钥；登记的这台和重传都不受影响。
func TestFirstUpload_SupersedesOthers(t *testing.T) {
	o, h := setupB2Test(t)
	_, pub := b2Identity(t, 1)
	body := map[string]interface{}{"registration_id": 1, "identity_key": pub, "expected_fingerprint": ""}
	session := func(device string) (string, string) {
		r := post(t, h, "/auth/device-session", b2Formal(t, utils.DefaultDeviceID), deviceBody(device))
		if r.Data["auth_state"] != dto.AuthStateFull {
			t.Fatalf("前提不成立: %v", r.Data["auth_state"])
		}
		token, _ := tokenClaims(t, r, "token")
		refresh, _ := tokenClaims(t, r, "refresh_token")
		return token, refresh
	}
	const mine, other = sessionDeviceB, macTestDevice
	token, _ := session(mine)
	otherToken, otherRefresh := session(other)
	sessionExec(t, o, `UPDATE devices SET push_token = 'p' WHERE install_id IN (?, ?)`, mine, other)
	if got := callCode(t, h, http.MethodGet, "/api/v1/devices/list", otherToken); got != conf.SUCCESS { // 顺带写进会话缓存
		t.Fatalf("登记之前 got %d", got)
	}
	for i := 0; i < 2; i++ {
		if r := post(t, h, "/keys/identity", token, body); r.Code != conf.SUCCESS {
			t.Fatalf("第 %d 次上传 got %d", i+1, r.Code)
		}
		if got := callCode(t, h, http.MethodGet, "/api/v1/devices/list", token); got != conf.SUCCESS {
			t.Errorf("登记的这台 got %d", got)
		}
	}
	if got := callCode(t, h, http.MethodGet, "/api/v1/devices/list", otherToken); got != conf.SESSION_SUPERSEDED {
		t.Errorf("另一台 got %d", got)
	}
	if r := refreshWith(t, h, otherRefresh); r.Code != conf.SESSION_SUPERSEDED {
		t.Errorf("另一台续期 got %d", r.Code)
	}
	if pushTokenOf(t, o, other) != "" || pushTokenOf(t, o, mine) != "p" {
		t.Error("只应清掉另一台的推送凭据")
	}
	// 之后重新登录过又被移除：那次登录不能说成是这个原因，客户端要清本机记录
	r := login(t, h, map[string]interface{}{"phone_number": "+6590000201", "device_id": other, "device_type": "ios"})
	again, _ := tokenClaims(t, r, "token")
	if code := remove(t, h, token, other); code != conf.SUCCESS {
		t.Fatalf("移除 got %d", code)
	}
	if got := callCode(t, h, http.MethodGet, "/api/v1/devices/list", again); got != conf.TOKEN_INVALID {
		t.Errorf("被移除的 got %d", got)
	}
}
