-- 群组 Sender Key 表（群聊加密）
CREATE TABLE IF NOT EXISTS group_sender_keys (
    id BIGSERIAL PRIMARY KEY,
    group_id BIGINT NOT NULL REFERENCES groups(id) ON DELETE CASCADE,
    sender_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    sender_device_id VARCHAR(64) NOT NULL,
    sender_key_id SMALLINT NOT NULL,
    sender_key_data BYTEA NOT NULL,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT unique_sender_key UNIQUE(group_id, sender_user_id, sender_device_id)
);

CREATE INDEX idx_group_sender_keys_group ON group_sender_keys(group_id);
CREATE INDEX idx_group_sender_keys_sender ON group_sender_keys(sender_user_id, sender_device_id);
CREATE INDEX idx_group_sender_keys_active ON group_sender_keys(group_id) WHERE is_active = TRUE;

-- 群成员持有的 Sender Key 表（用于解密）
CREATE TABLE IF NOT EXISTS group_member_sender_keys (
    id BIGSERIAL PRIMARY KEY,
    group_id BIGINT NOT NULL REFERENCES groups(id) ON DELETE CASCADE,
    user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    device_id VARCHAR(64) NOT NULL,
    sender_user_id BIGINT NOT NULL REFERENCES users(id),
    sender_key_data BYTEA NOT NULL,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT unique_member_sender_key UNIQUE(group_id, user_id, device_id, sender_user_id)
);

CREATE INDEX idx_group_member_sender_keys_group ON group_member_sender_keys(group_id);
CREATE INDEX idx_group_member_sender_keys_user ON group_member_sender_keys(user_id, device_id);

COMMENT ON TABLE group_sender_keys IS 'Signal Protocol Sender Key（群消息发送者密钥）';
COMMENT ON TABLE group_member_sender_keys IS '群成员持有的 Sender Key（用于解密群消息）';
COMMENT ON COLUMN group_sender_keys.sender_key_data IS '序列化的 Sender Key 状态';
COMMENT ON COLUMN group_sender_keys.sender_key_id IS 'Sender Key ID（每发送一条消息递增）';
