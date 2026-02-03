-- 签名预共享密钥表（中期密钥，定期轮换）
CREATE TABLE IF NOT EXISTS signed_prekeys (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    device_id VARCHAR(64) NOT NULL,
    signed_prekey_id SMALLINT NOT NULL,
    signed_prekey_data BYTEA NOT NULL,
    signature BYTEA NOT NULL,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    rotated_at TIMESTAMP,
    CONSTRAINT unique_signed_prekey UNIQUE(user_id, device_id, signed_prekey_id)
);

CREATE INDEX idx_signed_prekeys_user ON signed_prekeys(user_id, device_id);
CREATE INDEX idx_signed_prekeys_active ON signed_prekeys(user_id, device_id) WHERE is_active = TRUE;
CREATE INDEX idx_signed_prekeys_created_at ON signed_prekeys(created_at DESC);

COMMENT ON TABLE signed_prekeys IS 'Signal Protocol 签名预共享密钥（中期，月度轮换）';
COMMENT ON COLUMN signed_prekeys.signed_prekey_data IS '32字节公钥';
COMMENT ON COLUMN signed_prekeys.signature IS '用身份密钥签名的签名数据';
COMMENT ON COLUMN signed_prekeys.is_active IS '是否当前激活（轮换时旧的变为非激活）';
COMMENT ON COLUMN signed_prekeys.rotated_at IS '轮换时间';
