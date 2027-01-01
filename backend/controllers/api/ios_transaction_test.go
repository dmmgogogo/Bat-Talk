// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"encoding/base64"
	"encoding/pem"
	"math/big"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v4"
)

// TestAppStoreChain 苹果真实的签名证书能验到内置的根证书，过期以后不行
func TestAppStoreChain(t *testing.T) {
	data, err := os.ReadFile("testdata/apple_store_chain.pem")
	if err != nil {
		t.Fatal(err)
	}
	var certs []*x509.Certificate
	for block, rest := pem.Decode(data); block != nil; block, rest = pem.Decode(rest) {
		cert, err := x509.ParseCertificate(block.Bytes)
		if err != nil {
			t.Fatal(err)
		}
		certs = append(certs, cert)
	}
	if err := verifyAppStoreChain(certs, time.Date(2022, 1, 1, 0, 0, 0, 0, time.UTC)); err != nil {
		t.Error(err)
	}
	if verifyAppStoreChain(certs, time.Date(2024, 1, 1, 0, 0, 0, 0, time.UTC)) == nil {
		t.Error("过期的证书也通过了")
	}
}

type testCert struct {
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
}

// issue 签一张证书，parent 为 nil 时是根证书
func issue(t *testing.T, parent *testCert, ca bool, oid asn1.ObjectIdentifier) *testCert {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tpl := &x509.Certificate{SerialNumber: big.NewInt(time.Now().UnixNano()), Subject: pkix.Name{CommonName: oid.String()},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour), IsCA: ca, BasicConstraintsValid: true}
	if oid != nil {
		tpl.ExtraExtensions = []pkix.Extension{{Id: oid, Value: []byte{5, 0}}}
	}
	signer := &testCert{tpl, key}
	if parent != nil {
		signer = parent
	}
	der, err := x509.CreateCertificate(rand.Reader, tpl, signer.cert, &key.PublicKey, signer.key)
	if err != nil {
		t.Fatal(err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return &testCert{cert, key}
}

func TestVerifyAppleTransaction(t *testing.T) {
	const product, id = "com.battalk.support.vip.10", "2000000001"
	leafOID, caOID := asn1.ObjectIdentifier{1, 2, 840, 113635, 100, 6, 11, 1}, asn1.ObjectIdentifier{1, 2, 840, 113635, 100, 6, 2, 1}
	root := issue(t, nil, true, nil)
	ca := issue(t, root, true, caOID)
	leaf := issue(t, ca, false, leafOID)
	saved := appleRoots
	appleRoots = x509.NewCertPool()
	appleRoots.AddCert(root.cert)
	t.Cleanup(func() { appleRoots = saved })

	sign := func(chain []*testCert, change func(jwt.MapClaims)) string {
		claims := jwt.MapClaims{"bundleId": "com.battalk.app", "productId": product, "transactionId": id,
			"environment": "Sandbox", "signedDate": time.Now().UnixMilli()}
		change(claims)
		token := jwt.NewWithClaims(jwt.SigningMethodES256, claims)
		var x5c []string
		for _, c := range chain {
			x5c = append(x5c, base64.StdEncoding.EncodeToString(c.cert.Raw))
		}
		token.Header["x5c"] = x5c
		s, err := token.SignedString(chain[0].key)
		if err != nil {
			t.Fatal(err)
		}
		return s
	}
	set := func(key string, v interface{}) func(jwt.MapClaims) {
		return func(c jwt.MapClaims) { c[key] = v }
	}
	chain := []*testCert{leaf, ca, root}
	good := sign(chain, func(jwt.MapClaims) {})
	parts := strings.Split(good, ".")
	other := strings.Split(sign(chain, set("transactionId", "999")), ".")
	fakeRoot := issue(t, nil, true, nil)
	fakeCA := issue(t, fakeRoot, true, caOID)
	plainLeaf := issue(t, ca, false, nil)
	unsigned, err := jwt.NewWithClaims(jwt.SigningMethodNone, jwt.MapClaims{"bundleId": "com.battalk.app", "productId": product, "transactionId": id}).
		SignedString(jwt.UnsafeAllowNoneSignatureType)
	if err != nil {
		t.Fatal(err)
	}

	for _, c := range []struct {
		name, jws string
		want      bool
	}{
		{"正常", good, true},
		{"别的应用", sign(chain, set("bundleId", "com.other.app")), false},
		{"别的商品", sign(chain, set("productId", "com.battalk.support.vip.1")), false},
		{"别的交易", sign(chain, set("transactionId", "1")), false},
		{"退过款", sign(chain, set("revocationDate", time.Now().UnixMilli())), false},
		{"改过内容", other[0] + "." + parts[1] + "." + other[2], false},
		{"自己签的根证书", sign([]*testCert{issue(t, fakeCA, false, leafOID), fakeCA, fakeRoot}, func(jwt.MapClaims) {}), false},
		{"不是 App Store 用的证书", sign([]*testCert{plainLeaf, ca, root}, func(jwt.MapClaims) {}), false},
		{"证书不够", sign([]*testCert{leaf, ca}, func(jwt.MapClaims) {}), false},
		{"没有签名", unsigned, false},
		{"乱写的", "a.b.c", false},
	} {
		if got := verifyAppleTransaction(c.jws, product, id); got != c.want {
			t.Errorf("%s: %t, want %t", c.name, got, c.want)
		}
	}
}
