// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package key

import (
	"errors"
	"os"
	"strconv"
	"testing"
	"time"

	"secure-chat/pkg/redis"

	"secure-chat/utils/testenv"

	"github.com/beego/beego/v2/client/orm"
)

// 集成测试：UploadIdentityKey（需真实 MySQL 和 Redis，TEST_MYSQL_DSN / TEST_REDIS_ADDR，未设置则跳过）。
// 会重建 users 等表，和其他包共用测试库，跑全量时要加 -p 1。

const (
	uploadTestUserID   = int64(990001)
	uploadTestPassHash = "test-password-hash"
	// testIdentityKeyC 第三把钥，用于并发用例
	testIdentityKeyC = "QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8="
)

func strPtr(s string) *string { return &s }

func uploadTestCacheKey() string { return "user:tv:" + strconv.FormatInt(uploadTestUserID, 10) }

// setupUploadTestDB 建表并放入一个 token_version=5 的用户，同时预埋 token 版本缓存。
// identity_keys 沿用现有测试的建表：和本地真实库一样没有 (user_id, device_id) 唯一键，
// 并发首次上传只能靠 users 行锁防重。
func setupUploadTestDB(t *testing.T) orm.Ormer {
	t.Helper()
	addr := os.Getenv("TEST_REDIS_ADDR")
	if addr == "" {
		t.Skip("未设置 TEST_REDIS_ADDR，跳过需要真实 Redis 的集成测试")
	}
	o := setupIdentityKeysTestDB(t)
	for _, stmt := range []string{
		`DROP TABLE IF EXISTS identity_key_history`,
		`CREATE TABLE identity_key_history (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			user_id BIGINT NOT NULL,
			device_id VARCHAR(64) NOT NULL,
			identity_key LONGTEXT NOT NULL,
			key_fingerprint VARCHAR(16) NOT NULL,
			created_at DATETIME NOT NULL,
			replaced_at DATETIME NOT NULL
		) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS prekeys`,
		`CREATE TABLE prekeys (id BIGINT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT NOT NULL, device_id VARCHAR(100) NOT NULL) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS identity_record_sync`,
		`CREATE TABLE identity_record_sync (
			user_id BIGINT NOT NULL PRIMARY KEY, version BIGINT NOT NULL, identity_fp VARCHAR(16) NOT NULL,
			` + "`blob`" + ` MEDIUMTEXT NOT NULL, updated_at DATETIME NOT NULL
		) ENGINE=InnoDB`,
		// models/social 的用例会留下这张表，它的外键会挡住下一句
		`DROP TABLE IF EXISTS tx_test_gek_blocker`,
		`DROP TABLE IF EXISTS group_encrypted_keys`,
		`CREATE TABLE group_encrypted_keys (
			id BIGINT PRIMARY KEY AUTO_INCREMENT, group_id BIGINT NOT NULL, user_id BIGINT NOT NULL, encrypted_key TEXT NOT NULL,
			distributor_user_id BIGINT NOT NULL, key_version INT NOT NULL DEFAULT 1, created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
			UNIQUE KEY uk_group_user_version (group_id, user_id, key_version), INDEX idx_gek_user_id (user_id)
		) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS signed_prekeys`,
		`CREATE TABLE signed_prekeys (id BIGINT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT NOT NULL, device_id VARCHAR(100) NOT NULL) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS users`,
		`DROP TABLE IF EXISTS devices`,
		`CREATE TABLE devices (
			id BIGINT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT NOT NULL, device_id VARCHAR(100) NOT NULL,
			device_name VARCHAR(100), device_type VARCHAR(50), push_provider VARCHAR(20) NOT NULL DEFAULT 'auto',
			push_token VARCHAR(500), is_active TINYINT(1) NOT NULL DEFAULT 1, created_at DATETIME NOT NULL,
			updated_at DATETIME NOT NULL, last_seen_at DATETIME, install_id CHAR(32), session_version INT NOT NULL DEFAULT 0,
			identity_fp VARCHAR(16) NOT NULL DEFAULT '', voip_token VARCHAR(200) NOT NULL DEFAULT '',
			call_push TINYINT NOT NULL DEFAULT 0, UNIQUE KEY uk_devices_user_install (user_id, install_id)
		) ENGINE=InnoDB`,
		`CREATE TABLE users (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			password_hash VARCHAR(255) NULL,
			token_version INT NOT NULL DEFAULT 0, ban_base_tv INT,
			updated_at DATETIME NULL
		) ENGINE=InnoDB`,
	} {
		mustExec(t, o, stmt)
	}
	mustExec(t, o, `INSERT INTO users (id, password_hash, token_version) VALUES (?, ?, 5)`, uploadTestUserID, uploadTestPassHash)

	redis.Init(&redis.Opt{AliasName: "default", Addrs: []string{addr}, DB: testenv.RedisDB(), PoolSize: 5})
	if err := redis.RDB().Set(uploadTestCacheKey(), "5", time.Minute); err != nil {
		t.Fatalf("预埋 token 版本缓存失败: %v", err)
	}
	t.Cleanup(func() { _, _ = redis.RDB().Del(uploadTestCacheKey()) })
	return o
}

func mustExec(t *testing.T, o orm.Ormer, query string, args ...interface{}) {
	t.Helper()
	if _, err := o.Raw(query, args...).Exec(); err != nil {
		t.Fatalf("执行 SQL 失败: %v\nSQL: %s", err, query)
	}
}

func queryInt(t *testing.T, o orm.Ormer, query string, args ...interface{}) int {
	t.Helper()
	var n int
	if err := o.Raw(query, args...).QueryRow(&n); err != nil {
		t.Fatalf("查询失败: %v\nSQL: %s", err, query)
	}
	return n
}

// assertUploadState 核对落库结果；wantKey 为空表示不应有任何身份公钥
func assertUploadState(t *testing.T, o orm.Ormer, wantKey string, wantHistory, wantTV int) {
	t.Helper()
	wantRows := 1
	if wantKey == "" {
		wantRows = 0
	}
	if n := queryInt(t, o, `SELECT COUNT(*) FROM identity_keys WHERE user_id = ?`, uploadTestUserID); n != wantRows {
		t.Fatalf("identity_keys 行数 got %d, want %d", n, wantRows)
	}
	if wantKey != "" {
		if n := queryInt(t, o, `SELECT COUNT(*) FROM identity_keys WHERE user_id = ? AND device_id = ? AND identity_key = ? AND key_fingerprint = ?`,
			uploadTestUserID, DefaultDeviceID, wantKey, ComputeKeyFingerprint(wantKey)); n != 1 {
			t.Fatalf("当前公钥或指纹不符预期")
		}
	}
	if n := queryInt(t, o, `SELECT COUNT(*) FROM identity_key_history WHERE user_id = ?`, uploadTestUserID); n != wantHistory {
		t.Fatalf("历史表行数 got %d, want %d", n, wantHistory)
	}
	if tv := queryInt(t, o, `SELECT token_version FROM users WHERE id = ?`, uploadTestUserID); tv != wantTV {
		t.Fatalf("token_version got %d, want %d", tv, wantTV)
	}
	// token_version 变了缓存就必须被删，没变就不该动
	cached, _ := redis.RDB().Get(uploadTestCacheKey())
	if wantCached := map[bool]string{true: "5", false: ""}[wantTV == 5]; cached != wantCached {
		t.Fatalf("token 版本缓存 got %q, want %q", cached, wantCached)
	}
}

func TestUploadIdentityKey_DecisionTable(t *testing.T) {
	fpA := ComputeKeyFingerprint(testIdentityKeyA)
	const wrongFP = "0000000000000000"

	cases := []struct {
		name        string
		current     string // 空表示服务器没有钥
		upload      string
		expected    *string
		reset       bool
		passHash    string
		reject      bool
		wantErr     error
		wantReset   bool
		wantKey     string
		wantHistory int
	}{
		{name: "公钥 31 字节", upload: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHg==", wantErr: ErrInvalidIdentityKey},
		{name: "公钥 33 字节", upload: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8g", wantErr: ErrInvalidIdentityKey},
		{name: "公钥不是 Base64", upload: "***", wantErr: ErrInvalidIdentityKey},

		{name: "同钥幂等_旧版", current: testIdentityKeyA, upload: testIdentityKeyA, wantKey: testIdentityKeyA},
		{name: "同钥幂等_旧版且开关打开", current: testIdentityKeyA, upload: testIdentityKeyA, reject: true, wantKey: testIdentityKeyA},
		{name: "同钥幂等_期望值不符也成功", current: testIdentityKeyA, upload: testIdentityKeyA, expected: strPtr(wrongFP), wantKey: testIdentityKeyA},
		{name: "同钥幂等_带重置标志不作废token", current: testIdentityKeyA, upload: testIdentityKeyA, expected: &fpA, reset: true, passHash: uploadTestPassHash, wantKey: testIdentityKeyA},

		{name: "首次上传_旧版", upload: testIdentityKeyA, wantKey: testIdentityKeyA},
		{name: "首次上传_旧版且开关打开", upload: testIdentityKeyA, reject: true, wantKey: testIdentityKeyA},
		{name: "首次上传_期望空串", upload: testIdentityKeyA, expected: strPtr(""), wantKey: testIdentityKeyA},
		{name: "首次上传_带重置标志只是插入", upload: testIdentityKeyA, expected: strPtr(""), reset: true, passHash: uploadTestPassHash, wantKey: testIdentityKeyA},
		{name: "没有当前钥但期望非空", upload: testIdentityKeyA, expected: &fpA, wantErr: ErrIdentityKeyConflict},
		{name: "没有当前钥但期望非空_重置", upload: testIdentityKeyA, expected: &fpA, reset: true, passHash: uploadTestPassHash, wantErr: ErrIdentityKeyConflict},

		{name: "重置成功", current: testIdentityKeyA, upload: testIdentityKeyB, expected: &fpA, reset: true, passHash: uploadTestPassHash, wantReset: true, wantKey: testIdentityKeyB, wantHistory: 1},
		{name: "重置成功_开关打开", current: testIdentityKeyA, upload: testIdentityKeyB, expected: &fpA, reset: true, passHash: uploadTestPassHash, reject: true, wantReset: true, wantKey: testIdentityKeyB, wantHistory: 1},
		{name: "重置_密码校验后被改", current: testIdentityKeyA, upload: testIdentityKeyB, expected: &fpA, reset: true, passHash: "old-hash", wantErr: ErrPasswordChanged, wantKey: testIdentityKeyA},
		{name: "重置_没有校验过密码", current: testIdentityKeyA, upload: testIdentityKeyB, expected: &fpA, reset: true, wantErr: ErrPasswordChanged, wantKey: testIdentityKeyA},

		{name: "冲突_期望正确但没有重置标志", current: testIdentityKeyA, upload: testIdentityKeyB, expected: &fpA, wantErr: ErrIdentityKeyConflict, wantKey: testIdentityKeyA},
		{name: "冲突_重置但期望不符", current: testIdentityKeyA, upload: testIdentityKeyB, expected: strPtr(wrongFP), reset: true, passHash: uploadTestPassHash, wantErr: ErrIdentityKeyConflict, wantKey: testIdentityKeyA},
		{name: "冲突_期望空串不等于没传", current: testIdentityKeyA, upload: testIdentityKeyB, expected: strPtr(""), wantErr: ErrIdentityKeyConflict, wantKey: testIdentityKeyA},
		{name: "冲突_重置但期望空串", current: testIdentityKeyA, upload: testIdentityKeyB, expected: strPtr(""), reset: true, passHash: uploadTestPassHash, wantErr: ErrIdentityKeyConflict, wantKey: testIdentityKeyA},

		{name: "旧版覆盖_开关关闭", current: testIdentityKeyA, upload: testIdentityKeyB, wantKey: testIdentityKeyB, wantHistory: 1},
		{name: "旧版覆盖_开关打开", current: testIdentityKeyA, upload: testIdentityKeyB, reject: true, wantErr: ErrClientUpgradeRequired, wantKey: testIdentityKeyA},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			o := setupUploadTestDB(t)
			if tc.current != "" {
				// 指纹留空，顺带覆盖旧数据：判断要按现算的指纹，落库后要补齐
				seedIdentityKey(t, o, uploadTestUserID, DefaultDeviceID, tc.current, "", true)
			}
			mustExec(t, o, `INSERT INTO prekeys (user_id, device_id) VALUES (?, ?)`, uploadTestUserID, DefaultDeviceID)
			mustExec(t, o, `INSERT INTO signed_prekeys (user_id, device_id) VALUES (?, ?)`, uploadTestUserID, DefaultDeviceID)

			res, err := UploadIdentityKey(UploadIdentityKeyParams{
				UserID: uploadTestUserID, TokenVersion: 5, RegistrationID: 7, IdentityKey: tc.upload,
				ExpectedFingerprint: tc.expected, ResetIdentity: tc.reset,
				VerifiedPasswordHash: tc.passHash, RejectOverwrite: tc.reject,
			})
			if !errors.Is(err, tc.wantErr) {
				t.Fatalf("err got %v, want %v", err, tc.wantErr)
			}
			wantTV := 5
			if tc.wantErr == nil {
				if res.Fingerprint != ComputeKeyFingerprint(tc.upload) || res.Reset != tc.wantReset {
					t.Fatalf("结果不符预期: %+v", res)
				}
				if tc.wantReset {
					wantTV = 6
					if res.TokenVersion != 6 {
						t.Fatalf("返回的 TokenVersion got %d, want 6", res.TokenVersion)
					}
				}
			}
			if tc.wantErr != nil && tc.wantKey != "" {
				// 被拒绝时整行都不能动（指纹仍是预埋的空串）
				if n := queryInt(t, o, `SELECT COUNT(*) FROM identity_keys WHERE identity_key = ? AND key_fingerprint = '' AND registration_id = 0`, tc.wantKey); n != 1 {
					t.Fatalf("请求被拒绝，公钥行却被改动")
				}
				mustExec(t, o, `UPDATE identity_keys SET key_fingerprint = ?`, ComputeKeyFingerprint(tc.wantKey))
			}
			assertUploadState(t, o, tc.wantKey, tc.wantHistory, wantTV)
			if tc.wantHistory == 1 {
				if n := queryInt(t, o, `SELECT COUNT(*) FROM identity_key_history WHERE identity_key = ? AND key_fingerprint = ?`, testIdentityKeyA, fpA); n != 1 {
					t.Fatalf("历史表里应是旧公钥")
				}
			}
			// 任何情况都不删 PreKey 和签名 PreKey
			if queryInt(t, o, `SELECT COUNT(*) FROM prekeys`) != 1 || queryInt(t, o, `SELECT COUNT(*) FROM signed_prekeys`) != 1 {
				t.Fatalf("PreKey / 签名 PreKey 不应被删除")
			}
		})
	}
}

// 归档失败必须整体回滚，重置和旧版覆盖都一样：公钥、token 版本、缓存都不能动。
func TestUploadIdentityKey_ArchiveFailureRollsBack(t *testing.T) {
	fpA := ComputeKeyFingerprint(testIdentityKeyA)
	for name, params := range map[string]UploadIdentityKeyParams{
		"重置":   {ExpectedFingerprint: &fpA, ResetIdentity: true, VerifiedPasswordHash: uploadTestPassHash},
		"旧版覆盖": {},
	} {
		t.Run(name, func(t *testing.T) {
			o := setupUploadTestDB(t)
			seedIdentityKey(t, o, uploadTestUserID, DefaultDeviceID, testIdentityKeyA, fpA, true)
			// 让 COUNT 正常、INSERT 失败
			mustExec(t, o, `ALTER TABLE identity_key_history ADD CONSTRAINT ck_no_insert CHECK (user_id < 0)`)

			params.UserID, params.TokenVersion, params.IdentityKey = uploadTestUserID, 5, testIdentityKeyB
			if _, err := UploadIdentityKey(params); err == nil {
				t.Fatal("归档失败时应返回错误")
			}
			assertUploadState(t, o, testIdentityKeyA, 0, 5)
		})
	}
}

// 归档和换钥之后的步骤失败，前面的写入也要回滚。
func TestUploadIdentityKey_TokenVersionFailureRollsBack(t *testing.T) {
	o := setupUploadTestDB(t)
	fpA := ComputeKeyFingerprint(testIdentityKeyA)
	seedIdentityKey(t, o, uploadTestUserID, DefaultDeviceID, testIdentityKeyA, fpA, true)
	mustExec(t, o, `ALTER TABLE users ADD CONSTRAINT ck_tv CHECK (token_version <= 5)`)

	_, err := UploadIdentityKey(UploadIdentityKeyParams{
		UserID: uploadTestUserID, TokenVersion: 5, IdentityKey: testIdentityKeyB, ExpectedFingerprint: &fpA,
		ResetIdentity: true, VerifiedPasswordHash: uploadTestPassHash,
	})
	if err == nil {
		t.Fatal("token_version 更新失败时应返回错误")
	}
	assertUploadState(t, o, testIdentityKeyA, 0, 5)
}

func TestUploadIdentityKey_UserNotExist(t *testing.T) {
	o := setupUploadTestDB(t)
	if _, err := UploadIdentityKey(UploadIdentityKeyParams{UserID: uploadTestUserID + 1, IdentityKey: testIdentityKeyA}); err == nil {
		t.Fatal("用户不存在时应返回错误")
	}
	if n := queryInt(t, o, `SELECT COUNT(*) FROM identity_keys`); n != 0 {
		t.Fatalf("不应写入公钥, got %d 行", n)
	}
}

// runBlockedUploads 先由测试占住 users 行锁，让所有上传都停在锁上，再同时放行。
// 这样竞争必然发生，不靠运气。beforeRelease 可为 nil，用于在放行前以持锁事务改数据。
func runBlockedUploads(t *testing.T, o orm.Ormer, params []UploadIdentityKeyParams, beforeRelease func(tx orm.TxOrmer)) []error {
	t.Helper()
	holder, err := o.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = holder.RollbackUnlessCommit() }()
	var id int64
	if err := holder.Raw(`SELECT id FROM users WHERE id = ? FOR UPDATE`, uploadTestUserID).QueryRow(&id); err != nil {
		t.Fatal(err)
	}

	ch := make(chan error, len(params))
	for _, p := range params {
		go func() {
			_, err := UploadIdentityKey(p)
			ch <- err
		}()
	}
	time.Sleep(500 * time.Millisecond)
	if n := len(ch); n != 0 {
		t.Errorf("users 行被锁住时不应有上传完成, 却完成了 %d 个", n)
	}
	if beforeRelease != nil {
		beforeRelease(holder)
	}
	if err := holder.Commit(); err != nil {
		t.Fatal(err)
	}

	errs := make([]error, 0, len(params))
	for range params {
		select {
		case err := <-ch:
			errs = append(errs, err)
		case <-time.After(20 * time.Second):
			t.Fatal("并发上传超时")
		}
	}
	return errs
}

// assertOneWinner 恰好一个成功，其余都是 wantLoser
func assertOneWinner(t *testing.T, errs []error, wantLoser error) {
	t.Helper()
	success, rejected := 0, 0
	for _, err := range errs {
		switch {
		case err == nil:
			success++
		case errors.Is(err, wantLoser):
			rejected++
		default:
			t.Errorf("只应成功或 %v, got %v", wantLoser, err)
		}
	}
	if success != 1 || rejected != len(errs)-1 {
		t.Fatalf("应恰好 1 个成功、其余被拒, got 成功=%d 被拒=%d", success, rejected)
	}
}

func TestUploadIdentityKey_ConcurrentReset(t *testing.T) {
	o := setupUploadTestDB(t)
	fpA := ComputeKeyFingerprint(testIdentityKeyA)
	seedIdentityKey(t, o, uploadTestUserID, DefaultDeviceID, testIdentityKeyA, fpA, true)

	var params []UploadIdentityKeyParams
	for _, k := range []string{testIdentityKeyB, testIdentityKeyC} {
		params = append(params, UploadIdentityKeyParams{
			UserID: uploadTestUserID, TokenVersion: 5, IdentityKey: k, ExpectedFingerprint: &fpA,
			ResetIdentity: true, VerifiedPasswordHash: uploadTestPassHash,
		})
	}
	// 先提交的重置作废了旧 token，另一个因此按 token 失效被拒
	assertOneWinner(t, runBlockedUploads(t, o, params, nil), ErrTokenVersionStale)

	current, err := getActiveIdentityKey(o, uploadTestUserID, DefaultDeviceID)
	if err != nil {
		t.Fatal(err)
	}
	if current.IdentityKey == testIdentityKeyA {
		t.Fatal("公钥应已更换")
	}
	assertUploadState(t, o, current.IdentityKey, 1, 6)
}

func TestUploadIdentityKey_ConcurrentFirstUpload(t *testing.T) {
	o := setupUploadTestDB(t)
	var params []UploadIdentityKeyParams
	for _, k := range []string{testIdentityKeyA, testIdentityKeyB, testIdentityKeyC} {
		params = append(params, UploadIdentityKeyParams{UserID: uploadTestUserID, TokenVersion: 5, IdentityKey: k, ExpectedFingerprint: strPtr("")})
	}
	assertOneWinner(t, runBlockedUploads(t, o, params, nil), ErrIdentityKeyConflict)

	current, err := getActiveIdentityKey(o, uploadTestUserID, DefaultDeviceID)
	if err != nil {
		t.Fatal(err)
	}
	assertUploadState(t, o, current.IdentityKey, 0, 5)
}

// 旧 token 的请求已通过入口校验、正在等锁时重置提交：放行后必须失败，公钥不变。
func TestUploadIdentityKey_ResetWhileWaitingForLock(t *testing.T) {
	o := setupUploadTestDB(t)
	seedIdentityKey(t, o, uploadTestUserID, DefaultDeviceID, testIdentityKeyA, ComputeKeyFingerprint(testIdentityKeyA), true)

	legacy := UploadIdentityKeyParams{UserID: uploadTestUserID, TokenVersion: 5, IdentityKey: testIdentityKeyC}
	errs := runBlockedUploads(t, o, []UploadIdentityKeyParams{legacy}, func(tx orm.TxOrmer) {
		// 等价于一次重置：换钥并自增 token_version
		if _, err := tx.Raw(`UPDATE identity_keys SET identity_key = ?, key_fingerprint = ? WHERE user_id = ?`,
			testIdentityKeyB, ComputeKeyFingerprint(testIdentityKeyB), uploadTestUserID).Exec(); err != nil {
			t.Error(err)
		}
		if _, err := tx.Raw(`UPDATE users SET token_version = 6 WHERE id = ?`, uploadTestUserID).Exec(); err != nil {
			t.Error(err)
		}
	})
	if !errors.Is(errs[0], ErrTokenVersionStale) {
		t.Fatalf("err got %v, want %v", errs[0], ErrTokenVersionStale)
	}
	_, _ = redis.RDB().Del(uploadTestCacheKey())
	assertUploadState(t, o, testIdentityKeyB, 0, 6)
}

// token 版本复核对首次上传和相同公钥同样生效。
func TestUploadIdentityKey_StaleTokenRejectedOnEveryBranch(t *testing.T) {
	for name, current := range map[string]string{"首次上传": "", "相同公钥": testIdentityKeyA} {
		t.Run(name, func(t *testing.T) {
			o := setupUploadTestDB(t)
			if current != "" {
				seedIdentityKey(t, o, uploadTestUserID, DefaultDeviceID, current, ComputeKeyFingerprint(current), true)
			}
			_, err := UploadIdentityKey(UploadIdentityKeyParams{UserID: uploadTestUserID, TokenVersion: 4, IdentityKey: testIdentityKeyA})
			if !errors.Is(err, ErrTokenVersionStale) {
				t.Fatalf("err got %v, want %v", err, ErrTokenVersionStale)
			}
			assertUploadState(t, o, current, 0, 5)
		})
	}
}
