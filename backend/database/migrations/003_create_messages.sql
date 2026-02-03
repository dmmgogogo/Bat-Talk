-- 会话表
CREATE TABLE IF NOT EXISTS conversations (
    id BIGSERIAL PRIMARY KEY,
    user_1_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    user_2_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    last_message_id BIGINT,
    last_message_at TIMESTAMP,
    is_pinned BOOLEAN DEFAULT FALSE,
    is_muted BOOLEAN DEFAULT FALSE,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT unique_conversation UNIQUE(
        LEAST(user_1_id, user_2_id),
        GREATEST(user_1_id, user_2_id)
    )
);

CREATE INDEX idx_conversations_user1 ON conversations(user_1_id);
CREATE INDEX idx_conversations_user2 ON conversations(user_2_id);
CREATE INDEX idx_conversations_last_at ON conversations(last_message_at DESC);

-- 单聊消息表（存储密文）
CREATE TABLE IF NOT EXISTS messages (
    id BIGSERIAL PRIMARY KEY,
    conversation_id BIGINT NOT NULL,
    from_user_id BIGINT NOT NULL REFERENCES users(id),
    to_user_id BIGINT NOT NULL REFERENCES users(id),
    ciphertext BYTEA NOT NULL,
    message_key VARCHAR(64) UNIQUE NOT NULL,
    message_type VARCHAR(20) DEFAULT 'text',
    media_url TEXT,
    media_size BIGINT,
    media_mime_type VARCHAR(100),
    encrypted_metadata BYTEA,
    read_at TIMESTAMP,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    deleted_at TIMESTAMP
);

CREATE INDEX idx_messages_conversation ON messages(conversation_id);
CREATE INDEX idx_messages_from_user ON messages(from_user_id);
CREATE INDEX idx_messages_to_user ON messages(to_user_id);
CREATE INDEX idx_messages_message_key ON messages(message_key);
CREATE INDEX idx_messages_created_at ON messages(created_at DESC);
CREATE INDEX idx_messages_unread ON messages(read_at) WHERE read_at IS NULL;

-- 消息送达状态表
CREATE TABLE IF NOT EXISTS message_delivery_status (
    id BIGSERIAL PRIMARY KEY,
    message_id BIGINT REFERENCES messages(id) ON DELETE CASCADE,
    recipient_user_id BIGINT REFERENCES users(id),
    recipient_device_id VARCHAR(64),
    status VARCHAR(20) DEFAULT 'pending',
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT unique_delivery UNIQUE(message_id, recipient_user_id, recipient_device_id)
);

CREATE INDEX idx_delivery_message ON message_delivery_status(message_id);
CREATE INDEX idx_delivery_recipient ON message_delivery_status(recipient_user_id);
