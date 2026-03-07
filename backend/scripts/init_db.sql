-- ==========================================
-- 数据库初始化脚本
-- ==========================================

-- 创建数据库（如果不存在）
SELECT 'CREATE DATABASE secure_chat'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'secure_chat')\gexec

-- 连接到数据库
\c secure_chat

-- 创建用户表
CREATE TABLE IF NOT EXISTS users (
    id BIGSERIAL PRIMARY KEY,
    phone_number VARCHAR(20) UNIQUE NOT NULL,
    username VARCHAR(50) UNIQUE NOT NULL,
    nickname VARCHAR(100),
    avatar_url VARCHAR(500),
    public_key TEXT,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    last_login_at TIMESTAMP,
    is_active BOOLEAN DEFAULT TRUE,
    notification_preview BOOLEAN DEFAULT TRUE,
    deleted_at TIMESTAMP
);

-- 创建设备表（同一用户同一平台只保留一条记录）
CREATE TABLE IF NOT EXISTS devices (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL REFERENCES users(id),
    device_id VARCHAR(100) NOT NULL,
    device_name VARCHAR(100),
    device_type VARCHAR(50) NOT NULL,
    push_provider VARCHAR(20) DEFAULT 'auto',
    push_token VARCHAR(500),
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    last_seen_at TIMESTAMP,
    UNIQUE(user_id, device_type)
);

-- 创建短信验证码表
CREATE TABLE IF NOT EXISTS sms_codes (
    id BIGSERIAL PRIMARY KEY,
    phone_number VARCHAR(20) NOT NULL,
    code VARCHAR(6) NOT NULL,
    code_type VARCHAR(20) NOT NULL,
    expires_at TIMESTAMP NOT NULL,
    is_used BOOLEAN DEFAULT FALSE,
    used_at TIMESTAMP,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- 创建身份密钥表
CREATE TABLE IF NOT EXISTS identity_keys (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL,
    device_id VARCHAR(100) NOT NULL,
    registration_id INTEGER NOT NULL,
    identity_key TEXT NOT NULL,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    deleted_at TIMESTAMP,
    UNIQUE(user_id, device_id)
);

-- 创建预共享密钥表
CREATE TABLE IF NOT EXISTS prekeys (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL,
    device_id VARCHAR(100) NOT NULL,
    prekey_id INTEGER NOT NULL,
    prekey_data TEXT NOT NULL,
    is_used BOOLEAN DEFAULT FALSE,
    used_at TIMESTAMP,
    used_for_conversation_with BIGINT,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    UNIQUE(user_id, device_id, prekey_id)
);

-- 创建签名预共享密钥表
CREATE TABLE IF NOT EXISTS signed_prekeys (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL,
    device_id VARCHAR(100) NOT NULL,
    signed_prekey_id INTEGER NOT NULL,
    signed_prekey_data TEXT NOT NULL,
    signature TEXT NOT NULL,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    rotated_at TIMESTAMP,
    UNIQUE(user_id, device_id, signed_prekey_id)
);

-- 创建会话表（Double Ratchet）
CREATE TABLE IF NOT EXISTS sessions (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL,
    device_id VARCHAR(100) NOT NULL,
    contact_user_id BIGINT NOT NULL,
    contact_device_id VARCHAR(100) NOT NULL,
    session_data TEXT NOT NULL,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    UNIQUE(user_id, device_id, contact_user_id, contact_device_id)
);

-- 创建会话表
CREATE TABLE IF NOT EXISTS conversations (
    id BIGSERIAL PRIMARY KEY,
    user_1_id BIGINT NOT NULL,
    user_2_id BIGINT NOT NULL,
    last_message_id BIGINT,
    last_message_at TIMESTAMP,
    is_pinned BOOLEAN DEFAULT FALSE,
    is_muted BOOLEAN DEFAULT FALSE,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    UNIQUE(user_1_id, user_2_id)
);

-- 创建消息表
CREATE TABLE IF NOT EXISTS messages (
    id BIGSERIAL PRIMARY KEY,
    conversation_id BIGINT NOT NULL REFERENCES conversations(id),
    from_user_id BIGINT NOT NULL,
    to_user_id BIGINT NOT NULL,
    ciphertext TEXT NOT NULL,
    message_key VARCHAR(100) UNIQUE NOT NULL,
    message_type VARCHAR(20) DEFAULT 'text',
    media_url VARCHAR(500),
    media_size BIGINT,
    media_mime_type VARCHAR(100),
    encrypted_metadata TEXT,
    read_at TIMESTAMP,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    deleted_at TIMESTAMP
);

-- 创建消息送达状态表
CREATE TABLE IF NOT EXISTS message_delivery_status (
    id BIGSERIAL PRIMARY KEY,
    message_id BIGINT NOT NULL REFERENCES messages(id),
    user_id BIGINT NOT NULL,
    device_id VARCHAR(100) NOT NULL,
    status VARCHAR(20) DEFAULT 'pending',
    delivered_at TIMESTAMP,
    read_at TIMESTAMP,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    UNIQUE(message_id, user_id, device_id)
);

-- 创建通话诊断事件表
CREATE TABLE IF NOT EXISTS call_diag_events (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL,
    session_id VARCHAR(64) NOT NULL,
    call_id VARCHAR(64) NOT NULL,
    event VARCHAR(64) NOT NULL,
    stage VARCHAR(64) NOT NULL,
    ts_ms BIGINT NOT NULL,
    app_version VARCHAR(32),
    device_id VARCHAR(128),
    device_model VARCHAR(128),
    os VARCHAR(32),
    os_version VARCHAR(128),
    network_type VARCHAR(32),
    public_ip_hint VARCHAR(64),
    client_ip VARCHAR(64),
    payload_json TEXT,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- 创建索引
CREATE INDEX IF NOT EXISTS idx_users_phone ON users(phone_number);
CREATE INDEX IF NOT EXISTS idx_users_username ON users(username);
CREATE INDEX IF NOT EXISTS idx_devices_user_id ON devices(user_id);
CREATE INDEX IF NOT EXISTS idx_devices_device_id ON devices(device_id);
CREATE INDEX IF NOT EXISTS idx_sms_codes_phone ON sms_codes(phone_number, code_type);
CREATE INDEX IF NOT EXISTS idx_identity_keys_user_device ON identity_keys(user_id, device_id);
CREATE INDEX IF NOT EXISTS idx_prekeys_user_device ON prekeys(user_id, device_id);
CREATE INDEX IF NOT EXISTS idx_prekeys_is_used ON prekeys(is_used);
CREATE INDEX IF NOT EXISTS idx_signed_prekeys_user_device ON signed_prekeys(user_id, device_id);
CREATE INDEX IF NOT EXISTS idx_signed_prekeys_is_active ON signed_prekeys(is_active);
CREATE INDEX IF NOT EXISTS idx_sessions_user_contact ON sessions(user_id, contact_user_id);
CREATE INDEX IF NOT EXISTS idx_sessions_is_active ON sessions(is_active);
CREATE INDEX IF NOT EXISTS idx_conversations_users ON conversations(user_1_id, user_2_id);
CREATE INDEX IF NOT EXISTS idx_messages_conversation ON messages(conversation_id);
CREATE INDEX IF NOT EXISTS idx_messages_from_user ON messages(from_user_id);
CREATE INDEX IF NOT EXISTS idx_messages_to_user ON messages(to_user_id);
CREATE INDEX IF NOT EXISTS idx_messages_created_at ON messages(created_at);
CREATE INDEX IF NOT EXISTS idx_message_delivery_message ON message_delivery_status(message_id);
CREATE INDEX IF NOT EXISTS idx_message_delivery_user ON message_delivery_status(user_id);
CREATE INDEX IF NOT EXISTS idx_call_diag_user_created ON call_diag_events(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_call_diag_call_ts ON call_diag_events(call_id, ts_ms);
CREATE INDEX IF NOT EXISTS idx_call_diag_event_stage ON call_diag_events(event, stage);
CREATE INDEX IF NOT EXISTS idx_call_diag_network ON call_diag_events(network_type);

-- 创建触发器函数（自动更新 updated_at）
CREATE OR REPLACE FUNCTION update_updated_at_column()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = CURRENT_TIMESTAMP;
    RETURN NEW;
END;
$$ language 'plpgsql';

-- 为需要的表创建触发器
DROP TRIGGER IF EXISTS update_users_updated_at ON users;
CREATE TRIGGER update_users_updated_at BEFORE UPDATE ON users
    FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

DROP TRIGGER IF EXISTS update_devices_updated_at ON devices;
CREATE TRIGGER update_devices_updated_at BEFORE UPDATE ON devices
    FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

DROP TRIGGER IF EXISTS update_identity_keys_updated_at ON identity_keys;
CREATE TRIGGER update_identity_keys_updated_at BEFORE UPDATE ON identity_keys
    FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

DROP TRIGGER IF EXISTS update_sessions_updated_at ON sessions;
CREATE TRIGGER update_sessions_updated_at BEFORE UPDATE ON sessions
    FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

DROP TRIGGER IF EXISTS update_conversations_updated_at ON conversations;
CREATE TRIGGER update_conversations_updated_at BEFORE UPDATE ON conversations
    FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

DROP TRIGGER IF EXISTS update_messages_updated_at ON messages;
CREATE TRIGGER update_messages_updated_at BEFORE UPDATE ON messages
    FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

DROP TRIGGER IF EXISTS update_message_delivery_updated_at ON message_delivery_status;
CREATE TRIGGER update_message_delivery_updated_at BEFORE UPDATE ON message_delivery_status
    FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

-- 完成
\echo '✅ 数据库初始化完成！'
