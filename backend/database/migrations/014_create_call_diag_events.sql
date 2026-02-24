-- 通话诊断事件（客户端异步上报）
CREATE TABLE IF NOT EXISTS call_diag_events (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL,
    session_id VARCHAR(64) NOT NULL,
    call_id VARCHAR(64) NOT NULL,
    event VARCHAR(64) NOT NULL,
    stage VARCHAR(64) NOT NULL,
    ts_ms BIGINT NOT NULL,
    app_version VARCHAR(32),
    device_id VARCHAR(128),
    device_model VARCHAR(128),
    os VARCHAR(32),
    os_version VARCHAR(128),
    network_type VARCHAR(32),
    public_ip_hint VARCHAR(64),
    client_ip VARCHAR(64),
    payload_json TEXT,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX IF NOT EXISTS idx_call_diag_user_created
    ON call_diag_events(user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_call_diag_call_ts
    ON call_diag_events(call_id, ts_ms);

CREATE INDEX IF NOT EXISTS idx_call_diag_event_stage
    ON call_diag_events(event, stage);

CREATE INDEX IF NOT EXISTS idx_call_diag_network
    ON call_diag_events(network_type);
