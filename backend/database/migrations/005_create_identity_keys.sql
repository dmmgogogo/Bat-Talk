-- 身份密钥表（长期密钥，每个用户一个）
CREATE TABLE IF NOT EXISTS identity_keys (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL UNIQUE REFERENCES users(id) ON DELETE CASCADE,
    device_id VARCHAR(64) NOT NULL,
    registration_id INTEGER NOT NULL,
    identity_key BYTEA NOT NULL,
    identity_key_base64 VARCHAR(256) NOT NULL,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    deleted_at TIMESTAMP
);

CREATE INDEX idx_identity_keys_user ON identity_keys(user_id);
CREATE INDEX idx_identity_keys_device ON identity_keys(device_id);
CREATE INDEX idx_identity_keys_active ON identity_keys(user_id) WHERE is_active = TRUE;

COMMENT ON TABLE identity_keys IS 'Signal Protocol 身份密钥（公钥），长期密钥';
COMMENT ON COLUMN identity_keys.identity_key IS '32字节公钥（BYTEA格式）';
COMMENT ON COLUMN identity_keys.identity_key_base64 IS 'Base64编码的公钥（用于API传输）';
COMMENT ON COLUMN identity_keys.registration_id IS 'Signal Protocol 注册ID';
