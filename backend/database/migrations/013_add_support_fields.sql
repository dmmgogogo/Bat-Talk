-- 为用户增加赞助字段
ALTER TABLE users
    ADD COLUMN IF NOT EXISTS vip INTEGER DEFAULT 0,
    ADD COLUMN IF NOT EXISTS support_total_amount NUMERIC(12,2) DEFAULT 0,
    ADD COLUMN IF NOT EXISTS support_level INTEGER DEFAULT 0;

-- iOS 内购订单流水（幂等去重）
CREATE TABLE IF NOT EXISTS support_orders (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    platform VARCHAR(20) NOT NULL DEFAULT 'ios',
    product_id VARCHAR(128) NOT NULL,
    transaction_id VARCHAR(128) NOT NULL,
    amount NUMERIC(12,2) NOT NULL DEFAULT 0,
    receipt_data TEXT,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE UNIQUE INDEX IF NOT EXISTS uk_support_orders_tx ON support_orders(transaction_id);
CREATE INDEX IF NOT EXISTS idx_support_orders_user ON support_orders(user_id, created_at DESC);
