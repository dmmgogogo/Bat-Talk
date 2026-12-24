// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// voippush 用现有的 .p8 密钥向一台 iPhone 发一条测试推送，用来验证 VoIP 推送和密钥是否可用。
// 走的是线上同一套发送代码（services/push），不连数据库。
//
// 用法（在 backend 目录下）：
//
//	APNS_KEY_PATH=… APNS_KEY_ID=… APNS_TEAM_ID=… APNS_BUNDLE_ID=… APNS_DEVICE_TOKEN=… \
//	  go run ./cmd/voippush -env production -to 用户号          只检查参数和密钥，不发送
//	  go run ./cmd/voippush -env production -to 用户号 -send    真的发送
//
// 发 VoIP 推送要用 PushKit token，发普通推送（-type alert）要用普通推送 token，两者不通用。
// TestFlight 和商店包用 production，Xcode 直接装的包用 sandbox。
// 不打印密钥，推送 token 只显示前 8 位。推送 token 只从环境变量读，免得留在进程列表里。
package main

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"regexp"

	"secure-chat/services/push"
)

type options struct {
	config push.PushConfig
	token  string
	kind   string
	env    string
	call   push.CallPush
	send   bool
}

var (
	callIDPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)
	tokenPattern  = regexp.MustCompile(`^[0-9a-fA-F]{64,200}$`)
)

func main() {
	opts, err := parse(os.Args[1:], os.Getenv, os.Stderr)
	if errors.Is(err, flag.ErrHelp) {
		return
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "参数错误:", err)
		os.Exit(2)
	}
	if err := run(opts); err != nil {
		fmt.Fprintln(os.Stderr, "失败:", err)
		os.Exit(1)
	}
}

func parse(args []string, getenv func(string) string, output io.Writer) (*options, error) {
	o := &options{token: getenv("APNS_DEVICE_TOKEN")}
	fs := flag.NewFlagSet("voippush", flag.ContinueOnError)
	fs.SetOutput(output)
	fs.StringVar(&o.config.APNsKeyPath, "key", getenv("APNS_KEY_PATH"), ".p8 密钥文件路径，或环境变量 APNS_KEY_PATH")
	fs.StringVar(&o.config.APNsKeyID, "key-id", getenv("APNS_KEY_ID"), "密钥号，或环境变量 APNS_KEY_ID")
	fs.StringVar(&o.config.APNsTeamID, "team-id", getenv("APNS_TEAM_ID"), "团队号，或环境变量 APNS_TEAM_ID")
	fs.StringVar(&o.config.APNsBundleID, "bundle-id", getenv("APNS_BUNDLE_ID"), "应用包名（不带 .voip），或环境变量 APNS_BUNDLE_ID")
	fs.StringVar(&o.env, "env", "", "必填，sandbox 或 production")
	fs.StringVar(&o.kind, "type", "voip", "voip 或 alert")
	fs.StringVar(&o.call.CallID, "call-id", "", "32 位十六进制，不填就随机生成")
	fs.Int64Var(&o.call.CallerID, "from", 0, "主叫用户号")
	fs.Int64Var(&o.call.CalleeID, "to", 0, "被叫用户号，发 VoIP 推送必填：要和手机上登录的账号一致，否则手机不响")
	fs.IntVar(&o.call.TTL, "ttl", 45, "剩余响铃秒数")
	fs.BoolVar(&o.send, "send", false, "真的发送；不加只检查")
	if err := fs.Parse(args); err != nil {
		return nil, err
	}
	if fs.NArg() > 0 {
		return nil, errors.New("有多余的参数")
	}

	c := &o.config
	for _, f := range []struct{ name, value string }{
		{"-key", c.APNsKeyPath}, {"-key-id", c.APNsKeyID}, {"-team-id", c.APNsTeamID}, {"-bundle-id", c.APNsBundleID},
	} {
		if f.value == "" {
			return nil, fmt.Errorf("缺少 %s", f.name)
		}
	}
	if !tokenPattern.MatchString(o.token) {
		return nil, errors.New("环境变量 APNS_DEVICE_TOKEN 为空，或不是 64 到 200 位的十六进制")
	}
	if o.env != "sandbox" && o.env != "production" {
		return nil, errors.New("-env 只能是 sandbox 或 production")
	}
	if o.kind != "voip" && o.kind != "alert" {
		return nil, errors.New("-type 只能是 voip 或 alert")
	}
	if o.kind == "voip" && o.call.CalleeID <= 0 {
		return nil, errors.New("缺少 -to")
	}
	if o.call.TTL < 1 || o.call.TTL > push.MaxCallPushTTL {
		return nil, fmt.Errorf("-ttl 要在 1 到 %d 之间", push.MaxCallPushTTL)
	}
	if o.call.CallID == "" {
		b := make([]byte, 16)
		if _, err := rand.Read(b); err != nil {
			return nil, err
		}
		o.call.CallID = hex.EncodeToString(b)
	}
	if !callIDPattern.MatchString(o.call.CallID) {
		return nil, errors.New("-call-id 要是 32 位小写十六进制")
	}
	c.APNsEnabled = true
	c.APNsProduction = o.env == "production"
	return o, nil
}

func run(o *options) error {
	service, err := push.NewAPNsService(&o.config)
	if err != nil {
		return err
	}
	fmt.Printf("类型 %s，环境 %s，包名 %s，token %.8s…，call_id %s，主叫 %d，被叫 %d，ttl %d\n",
		o.kind, o.env, o.config.APNsBundleID, o.token, o.call.CallID, o.call.CallerID, o.call.CalleeID, o.call.TTL)
	if !o.send {
		fmt.Println("参数和密钥文件没有问题，没有发送。加 -send 才会发送")
		return nil
	}
	if o.kind == "alert" {
		err = service.SendNotification(o.token, "测试推送", "这是一条测试推送", map[string]interface{}{"type": "system"})
	} else {
		err = service.SendVoIP(o.token, o.call)
	}
	if err != nil {
		return err
	}
	fmt.Println("苹果已接收，手机是否收到以手机为准")
	return nil
}
