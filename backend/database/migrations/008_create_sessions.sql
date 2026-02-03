-- Signal Protocol 会话表（Double Ratchet 状态）
CREATE TABLE IF NOT EXISTS sessions (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    device_id VARCHAR(64) NOT NULL,
    contact_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    contact_device_id VARCHAR(64) NOT NULL,
    session_data BYTEA NOT NULL,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT unique_session UNIQUE(user_id, device_id, contact_user_id, contact_device_id)
);

CREATE INDEX idx_sessions_user ON sessions(user_id, device_id);
CREATE INDEX idx_sessions_contact ON sessions(contact_user_id);
CREATE INDEX idx_sessions_active ON sessions(user_id, device_id) WHERE is_active = TRUE;
CREATE INDEX idx_sessions_updated_at ON sessions(updated_at DESC);

COMMENT ON TABLE sessions IS 'Signal Protocol Double Ratchet 会话状态';
COMMENT ON COLUMN sessions.session_data IS '序列化的会话状态（包含 root_key, chain_key 等）';
COMMENT ON COLUMN sessions.is_active IS '会话是否激活';
