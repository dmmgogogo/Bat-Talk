# Secure Chat - Flutter 前端

端到端加密聊天应用的 Flutter 前端实现。

## 快速开始

### 方式 1: 使用启动脚本（推荐）

```bash
cd frontend
chmod +x run.sh
./run.sh
```

### 方式 2: 手动运行

```bash
# 1. 安装依赖
cd frontend
flutter pub get

# 2. 生成代码
flutter pub run build_runner build --delete-conflicting-outputs

# 3. 运行应用
flutter run -d chrome  # Web
flutter run -d ios     # iOS
flutter run -d android # Android
```

## 功能特性

✅ **已实现**:
- 手机号注册/登录、短信 + 口算题验证、JWT Token 认证
- 会话列表、实时聊天（WebSocket，含断线重连补拉）
- 端到端加密（**静态 X25519 ECDH + HKDF + AES-256-GCM**）
- 图片/文件/语音消息、消息撤回
- 消息状态（已发送/已送达/已读）
- 群聊（建群/加群/群管理/群消息；群密钥 = AES-256，经 ECDH 为各成员逐一包裹分发）
- 推送通知（APNs / 极光）、WebRTC 语音通话
- 下拉刷新、分页加载、本地缓存（Hive）、状态管理（Riverpod）

🚧 **待实现 / 已知限制**:
- 多设备同步（当前协议为单设备：`deviceId` 固定，换机后群历史无法解密）
- 群密钥换机/重装后的恢复

## 技术栈

- **框架**: Flutter 3.0+
- **语言**: Dart 3.0+
- **状态管理**: Riverpod 2.4+
- **网络**: Dio 5.4+
- **本地存储**: Hive 2.2+
- **加密**: 静态 X25519 ECDH + HKDF + AES-256-GCM（**非** Signal Protocol，无 X3DH / Double Ratchet）
- **UI**: Material 3

> **加密说明**: 1v1 用双方身份密钥做 X25519 ECDH 得会话密钥，经 HKDF 派生后 AES-256-GCM 加解密；群聊用一把随机 AES-256 群密钥直接加解密，群密钥再经 ECDH 为每个成员单独包裹后分发。**不是 Signal 协议**（无 X3DH 密钥协商、无 Double Ratchet、群聊无 Sender Key）。服务类名 `SignalProtocolService` 为历史遗留，与实际实现无关。

## 项目结构

```
lib/
├── config/           # 配置
├── dto/             # 数据传输对象
├── models/          # 数据模型
├── providers/       # 状态管理
├── services/        # 服务层
├── ui/              # UI 界面
│   └── screens/
│       ├── auth/    # 登录注册
│       ├── home/    # 主页
│       └── chat/    # 聊天
├── utils/           # 工具类
└── main.dart       # 入口
```

## 核心服务

### 1. AuthService - 认证服务
- 发送验证码
- 用户注册
- 用户登录
- Token 管理

### 2. MessageService - 消息服务
- 发送消息
- 获取会话列表
- 获取消息历史
- 更新消息状态

### 3. KeyService - 密钥服务
- 上传身份密钥
- 上传 PreKeys
- 获取 PreKey Bundle
- 密钥状态查询

### 4. SignalProtocolService - 加密服务（类名为历史遗留，实际非 Signal）
- 身份密钥对（X25519）初始化与管理
- 1v1 消息：`ECDH(我方私钥, 对方公钥)` → HKDF → AES-256-GCM 加解密
- 群消息：AES-256 群密钥直接加解密；群密钥经 ECDH 为各成员包裹/解包

## 配置说明

### 修改后端地址

编辑 `lib/config/app_config.dart`:

```dart
static const String apiUrl = kDebugMode
    ? 'http://localhost:8080/api/v1'  // 开发环境
    : 'https://api.yourapp.com/api/v1'; // 生产环境
```

### 开发环境配置

开发环境验证码固定为: `111111`

## 使用流程

### 1. 注册/登录
1. 输入手机号
2. 点击"获取验证码"
3. 输入验证码 `111111`
4. 如果是注册，输入用户名
5. 点击"注册"或"登录"

### 2. 查看会话
- 主页显示所有会话
- 显示最后一条消息和未读数
- 下拉刷新会话列表

### 3. 发送消息
1. 点击会话进入聊天界面
2. 输入消息内容
3. 点击发送按钮
4. 消息自动加密并发送

## 调试

### 查看日志
```bash
flutter logs
```

### 清除本地数据
```dart
await Hive.deleteFromDisk();
```

### 热重载
- `r` - 热重载
- `R` - 热重启

## 常见问题

### Q: 无法连接后端？
A: 确保后端服务正在运行，检查 `app_config.dart` 中的 API 地址。

### Q: 验证码是多少？
A: 开发环境固定验证码: `111111`

### Q: 如何查看网络请求？
A: 在 `api_service.dart` 的拦截器中添加日志输出。

### Q: 消息无法解密？
A: 检查 ECDH 身份密钥/群密钥是否正确初始化；换机或重装后身份密钥变更，历史群消息可能因群密钥无法恢复而解不开。

## 性能优化建议

1. **图片优化**: 使用 `cached_network_image` 缓存
2. **列表优化**: 使用 `ListView.builder` 懒加载
3. **状态管理**: 合理使用 Riverpod Provider
4. **代码分割**: 使用 lazy loading

## 更多文档

详细使用指南请参考: [FRONTEND_GUIDE.md](./FRONTEND_GUIDE.md)

## 依赖更新

```bash
flutter pub upgrade
```

## 构建发布版本

### Android
```bash
flutter build apk --release
```

### iOS
```bash
flutter build ios --release
```

### Web
```bash
flutter build web --release
```

## 贡献

欢迎提交 Issue 和 Pull Request！

## 许可证

MIT License
