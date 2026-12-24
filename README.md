<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/banner-dark.svg">
    <img src="docs/images/banner-light.svg" alt="Bat Talk — Echo to connect, vanish in silence" width="820">
  </picture>
</p>

<p align="center"><b>An end-to-end encrypted messenger you can host yourself.</b><br>Messages, files, voice and video calls. Private keys stay on your own devices.</p>

<p align="center"><a href="https://chat.iamxmm.xyz/"><b>chat.iamxmm.xyz</b></a><br>Website and downloads for iPhone, Android and Mac</p>

<p align="center">Made by iamxmm · <a href="https://x.com/iamxmm20">X @iamxmm20</a></p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-black" alt="License: AGPL-3.0"></a>
  <img src="https://img.shields.io/badge/iOS%20%C2%B7%20Android%20%C2%B7%20macOS-black" alt="iOS, Android, macOS">
  <img src="https://img.shields.io/badge/Flutter-3.41-black?logo=flutter&logoColor=white" alt="Flutter 3.41">
  <img src="https://img.shields.io/badge/Go-1.24-black?logo=go&logoColor=white" alt="Go 1.24">
</p>

<p align="center"><b>English</b> · <a href="README.zh-CN.md">简体中文</a></p>

<p align="center"><img src="docs/images/hero-en.webp" alt="The same conversation in Bat Talk on a Mac and a phone" width="900"></p>
<p align="center"><img src="docs/images/screens-en.webp" alt="Night mode, an encrypted call, a safety number and attachments" width="900"></p>

## Features

- **Private and group chats**: text, photos, files, voice messages, stickers, recall and read receipts
- **Voice and video calls**, end-to-end encrypted, with six emoji to compare on both screens
- **Several devices per account**: a new device has to be approved by scanning a code with one you already use
- **Safety numbers**: compare 60 digits or scan a code to check that nobody swapped a key
- **Incoming calls ring** on the lock screen on iPhone and Android
- **Admin console** on your own server, limited to the IP addresses you allow
- English, Simplified Chinese and Japanese, with light and dark themes

This repository holds the iOS, Android and macOS apps and the server.

## How the encryption works

| | |
|---|---|
| Private chats | X25519 key agreement, HKDF-SHA256, AES-256-GCM |
| Groups | A random 256-bit group key, wrapped separately for each member, with a derived key per sender |
| Attachments | Encrypted on the device before upload. The real file name travels inside the encrypted message |
| Calls | WebRTC (DTLS-SRTP), with encrypted signalling and a short code both sides can compare |
| New devices | The identity key moves over an encrypted channel after you scan a code. The server cannot approve a device by itself |

**What the server can see**: phone numbers, usernames and avatars, who talks to whom and when, group membership, message types, IP addresses and push tokens. It cannot read messages, files or calls.

**Known limits**

- No forward secrecy yet. Someone who gets your private key can read earlier messages they have captured.
- Group keys are not rotated when a member leaves.
- If you lose every device, old messages cannot be recovered. This is by design.
- There has been no independent security audit.

Specifications are in [docs](docs) (in Chinese). Found a vulnerability? Please report it privately through the **Security** tab instead of opening an issue.

## Run it yourself

You need Go 1.24+, Flutter 3.41, MySQL 8 or MariaDB, and Redis 7+.

**Server**

```bash
cd backend
mysql -u root -p -e "CREATE DATABASE secure_chat CHARACTER SET utf8mb4"
mysql -u root -p secure_chat < database/schema.sql
cp conf/app.example.conf conf/app.conf   # fill in MySQL, Redis and jwt_secret
go run main.go                           # http://localhost:8080
```

**App**

In `frontend/lib/config/app_config.dart`, set `currentEnvironment` to `AppEnvironment.development` to use the local server, then:

```bash
cd frontend
flutter pub get
flutter run -d macos    # or an iPhone or Android device
```

**Before you ship your own build**, replace the placeholders:

- `frontend/lib/config/app_config.dart`: server and download domains, update signing key, Android certificate fingerprint
- `frontend/macos/Runner/Info.plist`: update feed address and Sparkle public key
- The Xcode projects: team ID and bundle ID
- `frontend/shorebird.yaml`: app ID, only if you use Shorebird patches
- `frontend/android/app/google-services.json`: optional, only for FCM push

Never commit `conf/app.conf` or `google-services.json`. With Flutter 3.41.6 and Xcode 27.2, iOS simulator builds fail with `Flutter does not contain architectures`. Device builds work.

## Project layout

```
backend/     Go server (Beego): REST API, WebSocket, push, admin console
frontend/    Flutter app for iOS, Android and macOS
docs/        Protocol and design specifications
```

## License

**[GNU AGPL v3.0 only](LICENSE)**, with attribution and naming terms in [NOTICE](NOTICE). In short:

| You can | You must |
|---|---|
| Use, study, change and share it | Keep the copyright notices and the credit “Bat Talk by iamxmm” |
| Use it commercially | Offer your full source code under the same license when you distribute a changed version **or let people use it over a network** |
| Run your own server | Mark changed versions as changed, and give them your own name, logo and icon |

This table is only a summary. The license text is what counts.

Copyright (C) 2026 [dmmgogogo](https://github.com/dmmgogogo)

Emoji stickers come from [Fluent Emoji](https://github.com/microsoft/fluentui-emoji) (MIT) and the monospace font is [IBM Plex](https://github.com/IBM/plex) (OFL 1.1).

## Support the project

Bat Talk is built by one person. If it is useful to you, a tip helps keep it going. Tips are voluntary, are not charitable donations and do not unlock anything.

<table>
  <tr>
    <th>Card, Apple Pay, WeChat Pay, PayNow</th>
    <th>EVM</th>
    <th>TRON</th>
  </tr>
  <tr>
    <td align="center"><a href="https://buy.stripe.com/bJeeVd5rN6kVanI6i5cQU01"><img src="docs/images/pay-stripe.png" width="180" alt="QR code for the payment page"></a></td>
    <td align="center"><img src="docs/images/pay-evm.png" width="180" alt="QR code for the EVM address"></td>
    <td align="center"><img src="docs/images/pay-tron.png" width="180" alt="QR code for the TRON address"></td>
  </tr>
  <tr>
    <td align="center"><a href="https://buy.stripe.com/bJeeVd5rN6kVanI6i5cQU01">Open the payment page</a></td>
    <td align="center">Ethereum, BNB Chain, Polygon,<br>Arbitrum, Base</td>
    <td align="center">TRX and TRC-20 tokens<br>such as USDT</td>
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

Check the network and the whole address before you send. Crypto transfers cannot be undone.

---

<p align="center"><sub>There is a bat hidden in the app. It never goes online and records nothing. Try a long press.</sub></p>
