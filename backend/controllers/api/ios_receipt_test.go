// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestVerifyAppleReceipt(t *testing.T) {
	const (
		product = "com.battalk.support.vip.10"
		tx      = "2000000001"
	)
	good := `{"status":0,"receipt":{"bundle_id":"com.battalk.app","in_app":[
		{"product_id":"com.battalk.support.vip.1","transaction_id":"1999999999"},
		{"product_id":"com.battalk.support.vip.10","transaction_id":"2000000001"}]}}`
	cases := []struct {
		name, prod, sandbox string
		code                int
		ok, wantErr         bool
	}{
		{name: "正常付款", prod: good, ok: true},
		{name: "沙盒收据转到沙盒地址", prod: `{"status":21007}`, sandbox: good, ok: true},
		{name: "别的应用的收据", prod: `{"status":0,"receipt":{"bundle_id":"com.other.app","in_app":[{"product_id":"com.battalk.support.vip.10","transaction_id":"2000000001"}]}}`},
		{name: "收据里没有这笔交易", prod: `{"status":0,"receipt":{"bundle_id":"com.battalk.app","in_app":[]}}`},
		{name: "买的是便宜的，报贵的", prod: `{"status":0,"receipt":{"bundle_id":"com.battalk.app","in_app":[{"product_id":"com.battalk.support.vip.1","transaction_id":"2000000001"}]}}`},
		{name: "已经退款", prod: `{"status":0,"receipt":{"bundle_id":"com.battalk.app","in_app":[{"product_id":"com.battalk.support.vip.10","transaction_id":"2000000001","cancellation_date":"2026-12-24 05:00:00 Etc/GMT"}]}}`},
		{name: "收据没通过认证", prod: `{"status":21003}`},
		{name: "格式不对或临时故障", prod: `{"status":21002}`, wantErr: true},
		{name: "苹果内部错误", prod: `{"status":21150}`, wantErr: true},
		{name: "沙盒那边暂时不可用", prod: `{"status":21007}`, sandbox: `{"status":21005}`, wantErr: true},
		{name: "响应里没有 status", prod: `{}`},
		{name: "苹果暂时不可用", prod: `{"status":21005}`, wantErr: true},
		{name: "苹果返回 503", prod: `{}`, code: 503, wantErr: true},
		{name: "响应不是 JSON", prod: `<html>`, wantErr: true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			serve := func(body string) *httptest.Server {
				s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					raw, _ := io.ReadAll(r.Body)
					var sent map[string]any
					if json.Unmarshal(raw, &sent) != nil || len(sent) != 1 || sent["receipt-data"] != "cmVjZWlwdA==" {
						t.Errorf("发给苹果的内容不对: %s", raw)
					}
					if c.code != 0 {
						w.WriteHeader(c.code)
					}
					_, _ = io.WriteString(w, body)
				}))
				t.Cleanup(s.Close)
				return s
			}
			oldProd, oldSandbox := appleVerifyURL, appleSandboxVerifyURL
			t.Cleanup(func() { appleVerifyURL, appleSandboxVerifyURL = oldProd, oldSandbox })
			appleVerifyURL, appleSandboxVerifyURL = serve(c.prod).URL, serve(c.sandbox).URL

			ok, err := verifyAppleReceipt("cmVjZWlwdA==", product, tx)
			if ok != c.ok || (err != nil) != c.wantErr {
				t.Fatalf("得到 ok=%v err=%v，应为 ok=%v 出错=%v", ok, err, c.ok, c.wantErr)
			}
		})
	}
}
