// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/beego/beego/v2/core/config"
	"github.com/beego/beego/v2/server/web"

	"secure-chat/conf"
)

// TestHealth_UpgradeMatchesExampleConf 用 app.example.conf 跑接口：[upgrade] 的每一项都要原样下发，
// 接口里的每一项也都要在示例配置里。
func TestHealth_UpgradeMatchesExampleConf(t *testing.T) {
	b, err := os.ReadFile("../../conf/app.example.conf")
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "app.conf")
	if err := os.WriteFile(path, b, 0o600); err != nil {
		t.Fatal(err)
	}
	c, err := config.NewConfig("ini", path)
	if err != nil {
		t.Fatal(err)
	}
	want, err := c.GetSection("upgrade")
	if err != nil {
		t.Fatal(err)
	}

	originalConfig, originalBConfig := web.AppConfig, *web.BConfig
	t.Cleanup(func() { web.AppConfig = originalConfig })
	err = web.LoadAppConfig("ini", path)
	*web.BConfig = originalBConfig // 只要 AppConfig，框架参数不跟着变
	if err != nil {
		t.Fatal(err)
	}

	cfg := *web.BConfig
	h := web.NewControllerRegisterWithCfg(&cfg)
	h.Add("/api/health", &DefaultController{}, web.WithRouterMethods(&DefaultController{}, "get:Get"))
	r := doKeyTestRequest(t, h, httptest.NewRequest(http.MethodGet, "/api/health", nil), "")
	got, _ := r.Data["upgrade"].(map[string]interface{})
	if r.Code != conf.SUCCESS || len(got) != len(want) {
		t.Fatalf("code=%d, upgrade 有 %d 项, want %d", r.Code, len(got), len(want))
	}
	for k, v := range want {
		if k == "force" {
			if got[k] != (v == "true") {
				t.Errorf("force got %v, want %s", got[k], v)
			}
		} else if got[k] != v {
			t.Errorf("%s got %v, want %q", k, got[k], v)
		}
	}
}

// TestExampleConf_OnlyNewClients 示例配置：四个开关都在默认段里打开，低于 1.10.0 的一律强制升级。
func TestExampleConf_OnlyNewClients(t *testing.T) {
	c, err := config.NewConfig("ini", "../../conf/app.example.conf")
	if err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"reject_login_without_password", "reject_register_without_password", "reject_identity_overwrite", "require_device_id", "upgrade::force"} {
		if v, err := c.Bool(k); err != nil || !v {
			t.Errorf("%s got %v err=%v", k, v, err)
		}
	}
	for _, k := range []string{"min_ios_version", "min_android_version", "min_macos_version"} {
		if v, _ := c.String("upgrade::" + k); v != "1.10.0+20" {
			t.Errorf("%s got %q", k, v)
		}
	}
}
