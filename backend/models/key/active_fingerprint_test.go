// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package key

import (
	"os"
	"sync"
	"testing"

	"github.com/beego/beego/v2/client/orm"
	_ "github.com/go-sql-driver/mysql"
)

// 集成测试：GetActiveIdentityKeyFingerprint（需真实 MySQL，TEST_MYSQL_DSN，未设置则跳过）。
// 换机迁移导入前，新机用 /keys/status 的这个字段核对载荷是不是服务器当前的钥：
// 「没有在用的钥」必须返回空串，「查询出错」必须返回 error，两者不能混。

var registerKeyTestDB sync.Once

func setupIdentityKeysTestDB(t *testing.T) orm.Ormer {
	t.Helper()
	dsn := os.Getenv("TEST_MYSQL_DSN")
	if dsn == "" {
		t.Skip("未设置 TEST_MYSQL_DSN，跳过 MySQL 集成测试")
	}
	registerKeyTestDB.Do(func() {
		if err := orm.RegisterDataBase("default", "mysql", dsn); err != nil {
			t.Fatalf("注册测试数据库失败: %v", err)
		}
	})
	o := orm.NewOrm()
	ddl := []string{
		`DROP TABLE IF EXISTS identity_keys`,
		`CREATE TABLE identity_keys (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			user_id BIGINT NOT NULL,
			device_id VARCHAR(64) NOT NULL,
			registration_id INT NOT NULL DEFAULT 0,
			identity_key TEXT NOT NULL,
			key_fingerprint VARCHAR(16) NULL,
			is_active TINYINT(1) NOT NULL DEFAULT 1,
			created_at DATETIME NOT NULL,
			updated_at DATETIME NOT NULL
		)`,
	}
	for _, stmt := range ddl {
		if _, err := o.Raw(stmt).Exec(); err != nil {
			t.Fatalf("初始化 identity_keys 表失败: %v\nSQL: %s", err, stmt)
		}
	}
	return o
}

func seedIdentityKey(t *testing.T, o orm.Ormer, userID int64, deviceID, identityKey string, fingerprint interface{}, active bool) {
	t.Helper()
	_, err := o.Raw(
		`INSERT INTO identity_keys (user_id, device_id, identity_key, key_fingerprint, is_active, created_at, updated_at) VALUES (?, ?, ?, ?, ?, NOW(), NOW())`,
		userID, deviceID, identityKey, fingerprint, active,
	).Exec()
	if err != nil {
		t.Fatalf("预埋身份钥失败: %v", err)
	}
}

// 32 字节公钥的 base64（内容无所谓，只要能解出来算指纹）
const testIdentityKeyA = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
const testIdentityKeyB = "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8="

func TestGetActiveIdentityKeyFingerprint(t *testing.T) {
	o := setupIdentityKeysTestDB(t)
	const dev = "default-device"

	fpA := ComputeKeyFingerprint(testIdentityKeyA)
	fpB := ComputeKeyFingerprint(testIdentityKeyB)
	if fpA == "" || fpB == "" || fpA == fpB {
		t.Fatalf("测试数据有误: fpA=%q fpB=%q", fpA, fpB)
	}

	// 用户 1：有在用的钥，库里存了指纹
	seedIdentityKey(t, o, 1, dev, testIdentityKeyA, fpA, true)
	// 用户 2：旧数据，key_fingerprint 为 NULL，要按 identity_key 现算
	seedIdentityKey(t, o, 2, dev, testIdentityKeyB, nil, true)
	// 用户 3：旧数据，key_fingerprint 为空串
	seedIdentityKey(t, o, 3, dev, testIdentityKeyB, "", true)
	// 用户 4：只有停用的钥
	seedIdentityKey(t, o, 4, dev, testIdentityKeyA, fpA, false)
	// 用户 5：钥在另一个设备上
	seedIdentityKey(t, o, 5, "other-device", testIdentityKeyA, fpA, true)

	cases := []struct {
		name   string
		userID int64
		want   string
	}{
		{"在用的钥返回库里的指纹", 1, fpA},
		{"指纹为 NULL 时现算", 2, fpB},
		{"指纹为空串时现算", 3, fpB},
		{"只有停用的钥返回空串", 4, ""},
		{"别的设备上的钥不算", 5, ""},
		{"没有任何钥返回空串", 6, ""},
	}
	for _, tc := range cases {
		got, err := GetActiveIdentityKeyFingerprint(tc.userID, dev)
		if err != nil {
			t.Fatalf("%s: 不应报错, got %v", tc.name, err)
		}
		if got != tc.want {
			t.Fatalf("%s: got %q, want %q", tc.name, got, tc.want)
		}
	}
}

// 查询出错（这里用删表模拟）必须返回 error，不能返回 ("", nil) 让客户端当成「服务器没有钥」。
func TestGetActiveIdentityKeyFingerprint_QueryErrorIsNotNoKey(t *testing.T) {
	o := setupIdentityKeysTestDB(t)
	if _, err := o.Raw(`DROP TABLE identity_keys`).Exec(); err != nil {
		t.Fatalf("删表失败: %v", err)
	}
	got, err := GetActiveIdentityKeyFingerprint(1, "default-device")
	if err == nil {
		t.Fatalf("查询出错时应返回 error, got (%q, nil)", got)
	}
}
