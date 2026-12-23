# Backend Tests

> 这些脚本按旧版客户端的方式登录、注册（不传 `device_id`）。运行前要在测试后端的 `app.conf` 默认段显式写 `require_device_id = false`，否则会收到 `2305`。

此目录包含所有后端 API 测试脚本。

## 测试文件

### API 测试

- `test_api.sh` - 基础 API 测试脚本
- `test_api_complete.py` - 完整 API 测试（Python）
- `test_keys.sh` - 密钥管理 API 测试
- `test_messages.sh` - 消息相关 API 测试

## 使用方法

### Shell 脚本测试

```bash
cd backend/tests
chmod +x test_api.sh
./test_api.sh
```

### Python 测试

```bash
cd backend/tests
python3 test_api_complete.py
```

## 测试说明

### 开发环境验证码

当前开发环境下，所有短信验证码**固定为 `111111`**，无需真实发送短信。

```bash
# 发送验证码
curl -X POST http://localhost:8080/api/v1/auth/send-sms \
  -H "Content-Type: application/json" \
  -d '{"phone_number": "13800138000"}'

# 使用固定验证码 111111 进行验证
curl -X POST http://localhost:8080/api/v1/auth/verify-sms \
  -H "Content-Type: application/json" \
  -d '{"phone_number": "13800138000", "code": "111111", "username": "testuser"}'
```

- [ ] 添加单元测试
- [ ] 添加集成测试
- [ ] 添加性能测试
