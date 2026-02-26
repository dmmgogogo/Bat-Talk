-- 群组加密密钥分发表
-- 存储每个成员收到的 ECDH 加密后的群组对称密钥
CREATE TABLE IF NOT EXISTS group_encrypted_keys (
    id BIGINT AUTO_INCREMENT PRIMARY KEY,
    group_id BIGINT NOT NULL,
    user_id BIGINT NOT NULL,
    encrypted_key TEXT NOT NULL,
    distributor_user_id BIGINT NOT NULL,
    key_version INT NOT NULL DEFAULT 1,
    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uk_group_user_version (group_id, user_id, key_version),
    INDEX idx_gek_group_id (group_id),
    INDEX idx_gek_user_id (user_id),
    INDEX idx_gek_group_version (group_id, key_version)
);
