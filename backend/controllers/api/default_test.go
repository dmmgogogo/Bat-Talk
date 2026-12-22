package api

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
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
	// 示例里 macOS 留空，换成有值的才能看出有没有下发
	const empty = `min_macos_version = ""`
	if strings.Count(string(b), empty) != 1 {
		t.Fatalf("示例配置里应有一行 %s", empty)
	}
	path := filepath.Join(t.TempDir(), "app.conf")
	if err := os.WriteFile(path, []byte(strings.Replace(string(b), empty, `min_macos_version = "1.10.0+20"`, 1)), 0o600); err != nil {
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
