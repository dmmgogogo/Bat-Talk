// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"time"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
)

// 苹果的收据校验地址，测试时换成本机的
var (
	appleVerifyURL        = "https://buy.itunes.apple.com/verifyReceipt"
	appleSandboxVerifyURL = "https://sandbox.itunes.apple.com/verifyReceipt"
)

// appleReceipt 是 verifyReceipt 的响应里用得到的部分
type appleReceipt struct {
	Status  int `json:"status"`
	Receipt struct {
		BundleID string `json:"bundle_id"`
		InApp    []struct {
			ProductID        string `json:"product_id"`
			TransactionID    string `json:"transaction_id"`
			CancellationDate string `json:"cancellation_date"`
		} `json:"in_app"`
	} `json:"receipt"`
}

// verifyAppleReceipt 向苹果核实收据，并确认它是本应用的、里面确实有这一笔。
// 只看 status 不够：别的应用的收据同样是 0，商品和交易号又是客户端自己填的。
// 商品都是一次性付款，不需要共享密钥（那只用于自动续期订阅）。
func verifyAppleReceipt(receiptData, productID, transactionID string) (bool, error) {
	result, err := requestAppleReceipt(appleVerifyURL, receiptData)
	if err != nil {
		return false, err
	}
	if result.Status == 21007 { // 沙盒收据，TestFlight 里的付款也是
		if result, err = requestAppleReceipt(appleSandboxVerifyURL, receiptData); err != nil {
			return false, err
		}
	}
	// 21005、21009 和 21100～21199 是苹果那边暂时有问题；21002 除了格式不对，也可能是临时故障
	if s := result.Status; s == 21002 || s == 21005 || s == 21009 || (s >= 21100 && s <= 21199) {
		return false, fmt.Errorf("苹果暂时无法校验收据: status=%d", s)
	}
	if result.Status != 0 {
		return false, nil
	}

	bundleID := web.AppConfig.DefaultString("ios_bundle_id", "com.battalk.app")
	if result.Receipt.BundleID != bundleID {
		logs.Warn("[verifyAppleReceipt] 收据不是本应用的: bundle_id=%q", result.Receipt.BundleID)
		return false, nil
	}
	for _, item := range result.Receipt.InApp {
		if item.TransactionID == transactionID {
			// 退过款的不算
			return item.ProductID == productID && item.CancellationDate == "", nil
		}
	}
	logs.Warn("[verifyAppleReceipt] 收据里没有这笔交易: product=%s 收据里共 %d 笔", productID, len(result.Receipt.InApp))
	return false, nil
}

func requestAppleReceipt(url, receiptData string) (*appleReceipt, error) {
	start := time.Now()
	body, err := json.Marshal(map[string]string{"receipt-data": receiptData})
	if err != nil {
		return nil, err
	}
	client := &http.Client{Timeout: 12 * time.Second}
	resp, err := client.Post(url, "application/json", bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("苹果返回 HTTP %d", resp.StatusCode)
	}
	// Status 缺省时会是 0，也就是「有效」，所以先填一个不存在的值
	result := &appleReceipt{Status: -1}
	if err := json.NewDecoder(resp.Body).Decode(result); err != nil {
		return nil, err
	}
	logs.Info("[verifyAppleReceipt] url=%s status=%d elapsed_ms=%d", url, result.Status, time.Since(start).Milliseconds())
	return result, nil
}
