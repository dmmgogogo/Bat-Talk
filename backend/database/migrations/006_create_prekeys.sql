-- 预共享密钥表（一次性使用）
CREATE TABLE IF NOT EXISTS prekeys (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    device_id VARCHAR(64) NOT NULL,
    prekey_id SMALLINT NOT NULL,
    prekey_data BYTEA NOT NULL,
    prekey_data_base64 VARCHAR(256) NOT NULL,
    is_used BOOLEAN DEFAULT FALSE,
    used_at TIMESTAMP,
    used_for_conversation_with BIGINT,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT unique_prekey UNIQUE(user_id, device_id, prekey_id)
);

CREATE INDEX idx_prekeys_user ON prekeys(user_id, device_id);
CREATE INDEX idx_prekeys_unused ON prekeys(user_id, device_id) WHERE is_used = FALSE;
CREATE INDEX idx_prekeys_created_at ON prekeys(created_at DESC);

COMMENT ON TABLE prekeys IS 'Signal Protocol 预共享密钥（一次性使用）';
COMMENT ON COLUMN prekeys.prekey_id IS 'PreKey ID（0-16383）';
COMMENT ON COLUMN prekeys.prekey_data IS '32字节公钥';
COMMENT ON COLUMN prekeys.is_used IS '是否已被使用（用过的不能再用）';
COMMENT ON COLUMN prekeys.used_for_conversation_with IS '用于与哪个用户建立会话';
