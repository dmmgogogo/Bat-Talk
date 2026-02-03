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
- 手机号注册/登录
- 短信验证码验证
- JWT Token 认证
- 会话列表展示
- 实时聊天界面
- 消息加密（简化版 Signal Protocol）
- 消息状态（已发送/已送达/已读）
- 下拉刷新
- 分页加载消息
- 本地数据缓存（Hive）
- 状态管理（Riverpod）

🚧 **待实现**:
- 完整 Signal Protocol 实现
- 图片/文件/语音消息
- 群聊功能
- 推送通知
- 消息撤回
- 多设备同步

## 技术栈

- **框架**: Flutter 3.0+
- **语言**: Dart 3.0+
- **状态管理**: Riverpod 2.4+
- **网络**: Dio 5.4+
- **本地存储**: Hive 2.2+
- **加密**: Signal Protocol (简化版，可升级)
- **UI**: Material 3

> **说明**: 为了快速开发和学习，当前使用简化版 Signal Protocol。如需完整实现，可在 `pubspec.yaml` 中取消注释 `libsignal_protocol_dart: ^0.7.1` 并重构 `SignalProtocolService`。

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

### 4. SignalProtocolService - 加密服务
- 密钥初始化
- 消息加密
- 消息解密
- X3DH 密钥协商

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
A: 检查 Signal Protocol 密钥是否正确初始化。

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
