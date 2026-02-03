-- 修复 messages 表结构，使其与代码匹配
-- 警告：此迁移会删除现有 messages 表数据

BEGIN;

-- 1. 删除旧的 messages 表（保留备份）
ALTER TABLE IF EXISTS messages RENAME TO messages_backup;

-- 2. 创建新的 messages 表（与代码匹配）
CREATE TABLE messages (
    id BIGSERIAL PRIMARY KEY,
    conversation_id BIGINT NOT NULL REFERENCES conversations(id),
    sender_user_id BIGINT NOT NULL REFERENCES users(id),
    sender_device_id VARCHAR(64) NOT NULL DEFAULT 'default-device',
    recipient_user_id BIGINT NOT NULL REFERENCES users(id),
    recipient_device_id VARCHAR(64) NOT NULL DEFAULT 'default-device',
    encrypted_content BYTEA NOT NULL,
    message_type INT NOT NULL DEFAULT 1,
    message_key VARCHAR(100) UNIQUE NOT NULL,
    is_prekey_message BOOLEAN DEFAULT FALSE,
    sent_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    delivered_at TIMESTAMP,
    read_at TIMESTAMP,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- 3. 创建索引
CREATE INDEX idx_messages_conversation ON messages(conversation_id);
CREATE INDEX idx_messages_sender ON messages(sender_user_id);
CREATE INDEX idx_messages_recipient ON messages(recipient_user_id);
CREATE INDEX idx_messages_sent_at ON messages(sent_at DESC);
CREATE INDEX idx_messages_message_key ON messages(message_key);

-- 4. 触发器
CREATE OR REPLACE FUNCTION update_updated_at_column()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = CURRENT_TIMESTAMP;
    RETURN NEW;
END;
$$ language 'plpgsql';

COMMIT;
