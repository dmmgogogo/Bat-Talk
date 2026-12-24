<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/banner-dark.svg">
    <img src="docs/images/banner-light.svg" alt="Bat Talk — Echo to connect, vanish in silence" width="820">
  </picture>
</p>

<p align="center"><b>可以自己架设的端到端加密聊天应用。</b><br>消息、文件、语音和视频通话，私钥只在你自己的设备上。</p>

<p align="center"><a href="https://chat.iamxmm.xyz/"><b>chat.iamxmm.xyz</b></a><br>官网，下载 iPhone、安卓和 Mac 版</p>

<p align="center">作者 iamxmm · <a href="https://x.com/iamxmm20">X @iamxmm20</a></p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-black" alt="许可证：AGPL-3.0"></a>
  <img src="https://img.shields.io/badge/iOS%20%C2%B7%20Android%20%C2%B7%20macOS-black" alt="iOS、安卓、macOS">
  <img src="https://img.shields.io/badge/Flutter-3.41-black?logo=flutter&logoColor=white" alt="Flutter 3.41">
  <img src="https://img.shields.io/badge/Go-1.24-black?logo=go&logoColor=white" alt="Go 1.24">
</p>

<p align="center"><a href="README.md">English</a> · <b>简体中文</b></p>

<p align="center"><img src="docs/images/hero-zh.webp" alt="Mac 和手机上的同一段对话" width="900"></p>
<p align="center"><img src="docs/images/screens-zh.webp" alt="夜间模式、加密通话、安全码和附件" width="900"></p>

## 功能

- **私聊和群聊**：文字、图片、文件、语音消息、表情贴纸、撤回、已读
- **语音和视频通话**：端到端加密，两边屏幕上有六个表情可以核对
- **一个账号多台设备**：新设备必须由已登录的设备扫码授权
- **安全码**：比对 60 位数字或扫码，确认密钥没有被人替换
- **来电响铃**：iPhone 和安卓锁屏时也能接
- **管理后台**：在你自己的服务器上，只允许指定的 IP 访问
- 简体中文、英文、日文，浅色和深色主题

本仓库包含 iOS、安卓、Mac 应用和服务器。

## 加密是怎么做的

| | |
|---|---|
| 私聊 | X25519 密钥协商，HKDF-SHA256，AES-256-GCM |
| 群聊 | 随机的 256 位群密钥，为每个成员单独加密，每个发送者再派生自己的密钥 |
| 附件 | 上传前在设备上加密，真实文件名只放在加密的消息里 |
| 通话 | WebRTC（DTLS-SRTP），信令也加密，双方可以核对短码 |
| 新设备 | 扫码后通过加密通道传送身份密钥，服务器不能自己批准设备 |

**服务器能看到**：手机号、用户名和头像、谁和谁在什么时候联系、群成员、消息类型、IP 地址和推送标识。它看不到消息、文件和通话的内容。

**已知的限制**

- 还没有前向保密：拿到你私钥的人，可以解开他以前截获的消息。
- 有人退群后，群密钥不会更换。
- 所有设备都丢了，旧消息就找不回来。这是有意的设计。
- 没有经过独立的安全审计。

协议和设计规格在 [docs](docs)。发现安全漏洞，请通过 **Security** 页面私下报告，不要直接开 issue。

## 自己运行

需要 Go 1.24 以上、Flutter 3.41、MySQL 8 或 MariaDB、Redis 7 以上。更详细的步骤见[快速启动](QUICKSTART.md)，接口见 [API 文档](API.md)。

**服务器**

```bash
cd backend
mysql -u root -p -e "CREATE DATABASE secure_chat CHARACTER SET utf8mb4"
mysql -u root -p secure_chat < database/schema.sql
cp conf/app.example.conf conf/app.conf   # 填好 MySQL、Redis 和 jwt_secret
go run main.go                           # http://localhost:8080
```

**应用**

在 `frontend/lib/config/app_config.dart` 里把 `currentEnvironment` 改成 `AppEnvironment.development`，就会连本机服务器：

```bash
cd frontend
flutter pub get
flutter run -d macos    # 也可以选 iPhone 或安卓设备
```

**发布自己的版本之前**，把这些占位内容换掉：

- `frontend/lib/config/app_config.dart`：服务器和下载站域名、更新签名公钥、安卓证书指纹
- `frontend/macos/Runner/Info.plist`：更新地址和 Sparkle 公钥
- Xcode 工程：团队号和应用标识
- `frontend/shorebird.yaml`：应用号，只有用 Shorebird 热更新才需要
- `frontend/android/app/google-services.json`：可选，只有用 FCM 推送才需要

不要提交 `conf/app.conf` 和 `google-services.json`。Flutter 3.41.6 配 Xcode 27.2 时，iOS 模拟器版会报 `Flutter does not contain architectures`，真机版正常。

## 目录

```
backend/     Go 服务器（Beego）：接口、WebSocket、推送、管理后台
frontend/    Flutter 应用：iOS、安卓、Mac
docs/        协议和设计规格
```

## 许可证

**[GNU AGPL v3.0（仅此版本）](LICENSE)**，署名和名称的附加条款见 [NOTICE](NOTICE)。简单说：

| 你可以 | 你必须 |
|---|---|
| 使用、研究、修改、分享 | 保留版权声明和署名「Bat Talk by iamxmm」 |
| 商用 | 发布改过的版本，**或者用它给别人提供网络服务**时，以同样的许可证提供完整源码 |
| 架设自己的服务器 | 改过的版本要写明改过，并换成自己的名字、标志和图标 |

这张表只是摘要，以许可证原文为准。

Copyright (C) 2026 [dmmgogogo](https://github.com/dmmgogogo)

表情贴纸来自 [Fluent Emoji](https://github.com/microsoft/fluentui-emoji)（MIT），等宽字体是 [IBM Plex](https://github.com/IBM/plex)（OFL 1.1）。

## 支持开发

Bat Talk 由一个人开发。如果它对你有用，欢迎打赏支持。打赏完全自愿，不是慈善捐款，也不会解锁任何功能。

<table>
  <tr>
    <th>微信支付、银行卡、Apple Pay、PayNow</th>
    <th>EVM</th>
    <th>TRON（波场）</th>
  </tr>
  <tr>
    <td align="center"><a href="https://buy.stripe.com/bJeeVd5rN6kVanI6i5cQU01"><img src="docs/images/pay-stripe.png" width="180" alt="付款页二维码"></a></td>
    <td align="center"><img src="docs/images/pay-evm.png" width="180" alt="EVM 地址二维码"></td>
    <td align="center"><img src="docs/images/pay-tron.png" width="180" alt="TRON 地址二维码"></td>
  </tr>
  <tr>
    <td align="center"><a href="https://buy.stripe.com/bJeeVd5rN6kVanI6i5cQU01">打开付款页</a></td>
    <td align="center">以太坊、BNB Chain、Polygon、<br>Arbitrum、Base</td>
    <td align="center">TRX 和 TRC-20 代币，<br>例如 USDT</td>
  </tr>
</table>

**EVM**

```
0x3e00b9f8583849887f4dfbd688fc27488325dcd3
```

**TRON**

```
TQnjok91eXu3vEw5VoNEdQhFpS91vah4JS
```

转账前请核对网络和完整地址，加密货币转出后无法撤回。

---

<p align="center"><sub>有一只蝙蝠藏在应用里。它不联网，也不记录任何东西。长按试试。</sub></p>
