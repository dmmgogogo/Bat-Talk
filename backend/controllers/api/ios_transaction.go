// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"crypto/x509"
	"encoding/base64"
	"errors"
	"fmt"
	"time"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
	"github.com/golang-jwt/jwt/v4"
)

// appleRootPEM 苹果的根证书 Apple Root CA - G3，2039 年到期。
// SHA-256：63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179
const appleRootPEM = `-----BEGIN CERTIFICATE-----
MIICQzCCAcmgAwIBAgIILcX8iNLFS5UwCgYIKoZIzj0EAwMwZzEbMBkGA1UEAwwS
QXBwbGUgUm9vdCBDQSAtIEczMSYwJAYDVQQLDB1BcHBsZSBDZXJ0aWZpY2F0aW9u
IEF1dGhvcml0eTETMBEGA1UECgwKQXBwbGUgSW5jLjELMAkGA1UEBhMCVVMwHhcN
MTQwNDMwMTgxOTA2WhcNMzkwNDMwMTgxOTA2WjBnMRswGQYDVQQDDBJBcHBsZSBS
b290IENBIC0gRzMxJjAkBgNVBAsMHUFwcGxlIENlcnRpZmljYXRpb24gQXV0aG9y
aXR5MRMwEQYDVQQKDApBcHBsZSBJbmMuMQswCQYDVQQGEwJVUzB2MBAGByqGSM49
AgEGBSuBBAAiA2IABJjpLz1AcqTtkyJygRMc3RCV8cWjTnHcFBbZDuWmBSp3ZHtf
TjjTuxxEtX/1H7YyYl3J6YRbTzBPEVoA/VhYDKX1DyxNB0cTddqXl5dvMVztK517
IDvYuVTZXpmkOlEKMaNCMEAwHQYDVR0OBBYEFLuw3qFYM4iapIqZ3r6966/ayySr
MA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMAoGCCqGSM49BAMDA2gA
MGUCMQCD6cHEFl4aXTQY2e3v9GwOAEZLuN+yRhHFD/3meoyhpmvOwgPUnPWTxnS4
at+qIxUCMG1mihDK1A3UT82NQz60imOlM27jbdoXt2QfyFMm+YhidDkLF1vLUagM
6BgD56KyKA==
-----END CERTIFICATE-----`

// appleRoots 验签时信任的根证书，测试时换成自己签的
var appleRoots = func() *x509.CertPool {
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM([]byte(appleRootPEM)) {
		panic("苹果根证书解析失败")
	}
	return pool
}()

// 只认苹果给 App Store 签名用的证书。苹果根证书下面还有别的用途的证书，开发者自己也能申请到
const (
	appStoreLeafOID         = "1.2.840.113635.100.6.11.1"
	appStoreIntermediateOID = "1.2.840.113635.100.6.2.1"
)

// appleTransaction StoreKit 2 交易里用得到的部分
type appleTransaction struct {
	BundleID       string `json:"bundleId"`
	ProductID      string `json:"productId"`
	TransactionID  string `json:"transactionId"`
	Environment    string `json:"environment"`
	SignedDate     int64  `json:"signedDate"`     // 毫秒
	RevocationDate int64  `json:"revocationDate"` // 毫秒，退过款才有
}

// Valid 让 jwt 库不检查 exp 之类的字段，交易里没有
func (*appleTransaction) Valid() error { return nil }

// verifyAppleTransaction 核对苹果签过名的交易（JWS），并确认是本应用的、就是这一笔。
// 全在本机验，不用联网问苹果，手机上也不用再刷新收据。沙盒付款也算，TestFlight 和审核都走沙盒。
func verifyAppleTransaction(jws, productID, transactionID string) bool {
	tx := &appleTransaction{}
	_, err := jwt.NewParser(jwt.WithValidMethods([]string{"ES256"})).ParseWithClaims(jws, tx, func(t *jwt.Token) (interface{}, error) {
		certs, err := parseX5C(t.Header["x5c"])
		if err != nil {
			return nil, err
		}
		// 按签名那天算证书有没有过期：没处理完的付款可能过很久才送来。日期也在签名里，改了就对不上
		return certs[0].PublicKey, verifyAppStoreChain(certs, time.UnixMilli(tx.SignedDate))
	})
	if err != nil {
		logs.Warn("[verifyAppleTransaction] 签名不对: %v", err)
		return false
	}
	bundleID := web.AppConfig.DefaultString("ios_bundle_id", "com.battalk.app")
	logs.Info("[verifyAppleTransaction] env=%s bundle=%q product=%s tx=%s revoked=%t",
		tx.Environment, tx.BundleID, tx.ProductID, tx.TransactionID, tx.RevocationDate != 0)
	return tx.BundleID == bundleID && tx.ProductID == productID && tx.TransactionID == transactionID && tx.RevocationDate == 0
}

// parseX5C 签名用的证书，顺序是自己、上级、根
func parseX5C(header interface{}) ([]*x509.Certificate, error) {
	list, _ := header.([]interface{})
	if len(list) != 3 {
		return nil, fmt.Errorf("x5c 应有 3 张证书，实际 %d", len(list))
	}
	certs := make([]*x509.Certificate, len(list))
	for i, v := range list {
		s, _ := v.(string)
		der, err := base64.StdEncoding.DecodeString(s)
		if err != nil {
			return nil, err
		}
		if certs[i], err = x509.ParseCertificate(der); err != nil {
			return nil, err
		}
	}
	return certs, nil
}

// verifyAppStoreChain 前两张证书要能一路验到 appleRoots，并且是 App Store 专用的
func verifyAppStoreChain(certs []*x509.Certificate, at time.Time) error {
	intermediates := x509.NewCertPool()
	intermediates.AddCert(certs[1])
	if _, err := certs[0].Verify(x509.VerifyOptions{
		Roots: appleRoots, Intermediates: intermediates, CurrentTime: at, KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageAny},
	}); err != nil {
		return err
	}
	if !hasExtension(certs[0], appStoreLeafOID) || !hasExtension(certs[1], appStoreIntermediateOID) {
		return errors.New("不是 App Store 的签名证书")
	}
	return nil
}

func hasExtension(cert *x509.Certificate, oid string) bool {
	for _, e := range cert.Extensions {
		if e.Id.String() == oid {
			return true
		}
	}
	return false
}
