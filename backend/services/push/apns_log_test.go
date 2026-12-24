// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package push

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/beego/beego/v2/core/logs"
	"github.com/sideshow/apns2"
)

// TestAPNsSuccessLog_ShortToken 推送成功的日志只留推送 token 前 8 位
func TestAPNsSuccessLog_ShortToken(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusOK) }))
	t.Cleanup(srv.Close)
	path := filepath.Join(t.TempDir(), "push.log")
	cfg, _ := json.Marshal(map[string]string{"filename": path})
	if err := logs.SetLogger(logs.AdapterFile, string(cfg)); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = logs.GetBeeLogger().DelLogger(logs.AdapterFile) })

	const deviceToken = "0123456789abcdef0123456789abcdef"
	s := &APNsService{enabled: true, client: &apns2.Client{Host: srv.URL, HTTPClient: srv.Client()}}
	if err := s.SendNotification(deviceToken, "标题", "正文", nil); err != nil {
		t.Fatal(err)
	}
	logs.GetBeeLogger().Flush()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if got := string(b); !strings.Contains(got, "Token="+deviceToken[:8]+",") || strings.Contains(got, deviceToken[:9]) {
		t.Fatalf("日志不符: %s", got)
	}
}
