# Flutter 前端使用指南

## 项目概述

这是一个基于 Flutter 开发的端到端加密聊天应用前端，使用 Signal Protocol 实现消息加密。

## 技术栈

- **框架**: Flutter 3.0+
- **状态管理**: Riverpod 2.4+
- **网络请求**: Dio 5.4+
- **本地存储**: Hive 2.2+
- **加密**: Signal Protocol (简化版，可升级为完整版)
- **UI 库**: Material 3

> **注意**: 当前使用的是简化版 Signal Protocol 实现，适合学习和原型开发。生产环境建议使用完整的 `libsignal_protocol_dart` 库。

## 项目结构

```
lib/
├── config/              # 配置文件
│   └── app_config.dart  # 应用配置
├── dto/                 # 数据传输对象
│   └── common.dart      # 通用 DTO
├── models/              # 数据模型
│   ├── user_model.dart
│   ├── conversation_model.dart
│   └── message_model.dart
├── providers/           # 状态管理
│   ├── auth_provider.dart
│   └── message_provider.dart
├── services/            # 服务层
│   ├── api_service.dart
│   ├── auth_service.dart
│   ├── key_service.dart
│   ├── message_service.dart
│   ├── session_service.dart
│   ├── device_service.dart
│   └── signal_protocol_service.dart
├── ui/                  # UI 界面
│   └── screens/
│       ├── auth/        # 认证相关页面
│       │   └── login_screen.dart
│       ├── home/        # 主页
│       │   └── home_screen.dart
│       └── chat/        # 聊天页面
│           └── chat_screen.dart
├── utils/               # 工具类
│   ├── exceptions.dart
│   └── dialogs.dart
└── main.dart           # 应用入口
```

## 功能模块

### 1. 认证模块 (auth_service.dart)

**功能**:
- 发送短信验证码
- 用户注册
- 用户登录
- 登出

**使用示例**:
```dart
final authService = AuthService();

// 发送验证码
await authService.sendSMS('13800138000', codeType: 'register');

// 注册
await authService.verifySMS('13800138000', '111111', 'username');

// 登录
await authService.login('13800138000', '111111');

// 登出
await authService.logout();
```

### 2. 密钥管理模块 (key_service.dart)

**功能**:
- 上传身份密钥
- 批量上传 PreKeys
- 上传签名 PreKey
- 获取 PreKey Bundle
- 查询密钥状态

**使用示例**:
```dart
final keyService = KeyService();

// 上传身份密钥
await keyService.uploadIdentityKey(
  deviceId: 'device-001',
  registrationId: 12345,
  identityKey: 'base64_encoded_key',
);

// 获取密钥状态
final status = await keyService.getKeyStatus();
```

### 3. 消息模块 (message_service.dart)

**功能**:
- 发送消息
- 获取会话列表
- 获取消息历史
- 更新消息状态
- 拉取新消息

**使用示例**:
```dart
final messageService = MessageService();

// 发送消息
await messageService.sendMessage(
  recipientUserId: 2,
  encryptedContent: 'encrypted_content',
  messageType: 1,
);

// 获取会话列表
final conversations = await messageService.getConversations();

// 获取消息历史
final messages = await messageService.getMessages(conversationId: 1);
```

### 4. Signal Protocol 加密模块

**功能**:
- 初始化密钥
- 加密消息
- 解密消息
- X3DH 密钥协商

**使用示例**:
```dart
final signalService = SignalProtocolService();

// 初始化密钥（首次使用）
await signalService.initializeKeys(deviceId: 'device-001');

// 加密消息
final encrypted = await signalService.encryptMessage(
  plaintext: 'Hello',
  recipientUserId: 2,
);

// 解密消息
final decrypted = await signalService.decryptMessage(
  encryptedContent: encrypted,
  senderUserId: 1,
);
```

## 运行步骤

### 1. 安装依赖

```bash
cd frontend
flutter pub get
```

### 2. 生成代码（Hive 模型）

```bash
flutter pub run build_runner build --delete-conflicting-outputs
```

### 3. 配置后端地址

编辑 `lib/config/app_config.dart`，修改 API 地址：

```dart
static const String apiUrl = 'http://localhost:8080/api/v1';
```

### 4. 运行应用

```bash
# iOS 模拟器
flutter run -d ios

# Android 模拟器
flutter run -d android

# Chrome（调试）
flutter run -d chrome
```

## 界面说明

### 1. 登录界面 (LoginScreen)

**路径**: `/login`

**功能**:
- 手机号登录/注册
- 短信验证码验证
- 倒计时重发
- 自动切换注册/登录模式

**截图说明**:
- 输入手机号
- 点击"获取验证码"
- 输入验证码
- 如果是注册，需要输入用户名
- 点击"登录"或"注册"

### 2. 主页 (HomeScreen)

**路径**: `/home`

**功能**:
- 显示会话列表
- 显示未读消息数
- 下拉刷新
- 搜索会话
- 退出登录

**界面元素**:
- AppBar: 标题、搜索、菜单
- 会话列表: 头像、用户名、最后一条消息、时间、未读数
- FloatingActionButton: 新建会话

### 3. 聊天界面 (ChatScreen)

**路径**: `/chat`

**功能**:
- 显示消息历史
- 发送文本消息
- 消息状态（已发送/已送达/已读）
- 自动滚动到底部
- 上拉加载更多

**界面元素**:
- AppBar: 联系人信息
- 消息列表: 气泡样式、时间、状态
- 输入框: 文本输入、发送按钮、附件按钮

## 状态管理

使用 Riverpod 进行状态管理，主要 Provider：

```dart
// 认证
authServiceProvider        // AuthService 实例
currentUserProvider        // 当前用户
isLoggedInProvider         // 登录状态
userIdProvider             // 用户 ID

// 消息
messageServiceProvider     // MessageService 实例
conversationsProvider      // 会话列表
messagesProvider(id)       // 消息列表（按会话 ID）
```

## 数据持久化

使用 Hive 进行本地数据存储：

```dart
AppConfig.userBox          // 用户信息、token
AppConfig.settingsBox      // 应用设置
AppConfig.messagesBox      // 消息缓存
AppConfig.conversationsBox // 会话缓存
AppConfig.keysBox          // 密钥存储
AppConfig.sessionsBox      // Session 存储
```

## API 调用流程

1. **认证流程**:
   ```
   发送验证码 -> 验证验证码 -> 获取 token -> 保存 token
   ```

2. **首次使用流程**:
   ```
   登录成功 -> 初始化密钥 -> 上传身份密钥 -> 上传 PreKeys -> 上传签名 PreKey
   ```

3. **发送消息流程**:
   ```
   输入消息 -> 加密消息 -> 发送到服务器 -> 更新本地消息列表
   ```

4. **接收消息流程**:
   ```
   拉取新消息 -> 解密消息 -> 更新本地消息列表 -> 标记已读
   ```

## 错误处理

所有 API 调用都包含错误处理：

```dart
try {
  final result = await messageService.sendMessage(...);
  // 处理成功
} catch (e) {
  // 显示错误提示
  showSnackBar(context, e.toString(), isError: true);
}
```

## 安全说明

1. **密钥存储**: 使用 Hive 加密存储敏感密钥
2. **消息加密**: 使用 Signal Protocol 端到端加密
3. **Token 管理**: 自动添加 Authorization 请求头
4. **会话管理**: 本地缓存 Session 状态

## 待实现功能

- [ ] 完整的 Signal Protocol 实现（使用 libsignal_protocol_dart）
- [ ] 图片/文件/语音消息
- [ ] 群聊功能
- [ ] 推送通知
- [ ] 消息撤回
- [ ] 消息转发
- [ ] 用户资料页面
- [ ] 设置页面
- [ ] 搜索功能
- [ ] 多设备同步

## 调试技巧

1. **查看日志**:
   ```bash
   flutter logs
   ```

2. **清除数据**:
   ```dart
   await Hive.deleteFromDisk();
   ```

3. **网络调试**:
   - 使用 Charles/Fiddler 抓包
   - 在 Dio 拦截器中添加日志

4. **热重载**:
   ```bash
   r  # 热重载
   R  # 热重启
   ```

## 常见问题

### Q1: 登录后无法发送消息？
A: 检查密钥是否初始化成功，查看日志中是否有密钥上传错误。

### Q2: 消息显示为 [加密消息]？
A: 检查解密流程，确认 Session 是否正确建立。

### Q3: 会话列表为空？
A: 确认后端服务是否正常运行，检查 API 地址配置是否正确。

### Q4: 验证码一直是 111111？
A: 这是开发环境的固定验证码，生产环境需要接入短信服务商。

## 性能优化

1. **消息分页**: 使用 `beforeMessageId` 实现消息分页加载
2. **图片缓存**: 使用 `cached_network_image` 缓存头像和图片
3. **列表优化**: 使用 `ListView.builder` 实现懒加载
4. **状态管理**: 使用 Riverpod 避免不必要的重建

## 贡献指南

1. Fork 项目
2. 创建功能分支
3. 提交代码
4. 发起 Pull Request

## 联系方式

如有问题，请提交 Issue 或联系开发团队。
