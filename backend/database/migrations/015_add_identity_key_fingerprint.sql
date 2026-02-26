-- 1. identity_keys 表新增 key_fingerprint 列
ALTER TABLE identity_keys
    ADD COLUMN IF NOT EXISTS key_fingerprint VARCHAR(16) DEFAULT '';

CREATE INDEX IF NOT EXISTS idx_identity_keys_fingerprint ON identity_keys(user_id, key_fingerprint);

-- 2. 身份密钥历史表（保留旧版本，用于解密历史消息）
CREATE TABLE IF NOT EXISTS identity_key_history (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    device_id VARCHAR(64) NOT NULL,
    identity_key TEXT NOT NULL,
    key_fingerprint VARCHAR(16) NOT NULL,
    created_at TIMESTAMP NOT NULL,
    replaced_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX IF NOT EXISTS idx_ikh_user_fp ON identity_key_history(user_id, key_fingerprint);
CREATE INDEX IF NOT EXISTS idx_ikh_user_device ON identity_key_history(user_id, device_id);
