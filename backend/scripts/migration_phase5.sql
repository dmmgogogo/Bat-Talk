-- ==========================================
-- Phase 5: 好友关系和群组功能
-- ==========================================

-- 好友关系表
CREATE TABLE IF NOT EXISTS friendships (
    id BIGSERIAL PRIMARY KEY,
    user_id BIGINT NOT NULL,                    -- 用户 ID
    friend_id BIGINT NOT NULL,                  -- 好友 ID
    status VARCHAR(20) NOT NULL DEFAULT 'pending',  -- 状态: pending, accepted, blocked, deleted
    initiator_id BIGINT NOT NULL,               -- 发起方 ID
    message TEXT,                                -- 好友请求消息
    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    
    CONSTRAINT fk_friendships_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    CONSTRAINT fk_friendships_friend FOREIGN KEY (friend_id) REFERENCES users(id) ON DELETE CASCADE,
    CONSTRAINT unique_friendship UNIQUE(user_id, friend_id)
);

-- 索引
CREATE INDEX IF NOT EXISTS idx_friendships_user_id ON friendships(user_id);
CREATE INDEX IF NOT EXISTS idx_friendships_friend_id ON friendships(friend_id);
CREATE INDEX IF NOT EXISTS idx_friendships_status ON friendships(status);
CREATE INDEX IF NOT EXISTS idx_friendships_user_status ON friendships(user_id, status);

-- 群组表
CREATE TABLE IF NOT EXISTS groups (
    id BIGSERIAL PRIMARY KEY,
    group_name VARCHAR(100) NOT NULL,           -- 群组名称
    description TEXT,                            -- 群组描述
    avatar VARCHAR(500),                         -- 群组头像 URL
    owner_id BIGINT NOT NULL,                    -- 群主 ID
    max_members INT NOT NULL DEFAULT 500,        -- 最大成员数
    is_private BOOLEAN NOT NULL DEFAULT false,   -- 是否私密群组
    invite_code VARCHAR(50),                     -- 邀请码（私密群组使用）
    settings JSONB,                              -- 群组设置（JSON）
    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    
    CONSTRAINT fk_groups_owner FOREIGN KEY (owner_id) REFERENCES users(id) ON DELETE CASCADE
);

-- 索引
CREATE INDEX IF NOT EXISTS idx_groups_owner_id ON groups(owner_id);
CREATE INDEX IF NOT EXISTS idx_groups_invite_code ON groups(invite_code);
CREATE INDEX IF NOT EXISTS idx_groups_created_at ON groups(created_at DESC);

-- 群组成员表
CREATE TABLE IF NOT EXISTS group_members (
    id BIGSERIAL PRIMARY KEY,
    group_id BIGINT NOT NULL,                    -- 群组 ID
    user_id BIGINT NOT NULL,                     -- 用户 ID
    role VARCHAR(20) NOT NULL DEFAULT 'member',  -- 角色: owner, admin, member
    nickname VARCHAR(100),                       -- 群昵称
    joined_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    muted_until TIMESTAMP,                       -- 禁言至
    is_banned BOOLEAN NOT NULL DEFAULT false,    -- 是否被踢出
    
    CONSTRAINT fk_group_members_group FOREIGN KEY (group_id) REFERENCES groups(id) ON DELETE CASCADE,
    CONSTRAINT fk_group_members_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    CONSTRAINT unique_group_member UNIQUE(group_id, user_id)
);

-- 索引
CREATE INDEX IF NOT EXISTS idx_group_members_group_id ON group_members(group_id);
CREATE INDEX IF NOT EXISTS idx_group_members_user_id ON group_members(user_id);
CREATE INDEX IF NOT EXISTS idx_group_members_role ON group_members(role);

-- 群组消息表
CREATE TABLE IF NOT EXISTS group_messages (
    id BIGSERIAL PRIMARY KEY,
    group_id BIGINT NOT NULL,                    -- 群组 ID
    from_user_id BIGINT NOT NULL,                -- 发送方用户 ID
    message_type INT NOT NULL DEFAULT 1,         -- 消息类型: 1=文本, 2=图片, 3=文件, 4=语音, 5=视频, 6=系统消息
    ciphertext TEXT NOT NULL,                    -- 加密后的消息密文（Base64）
    message_key VARCHAR(100) NOT NULL UNIQUE,    -- 消息唯一标识
    encrypted_metadata TEXT,                     -- 加密的元数据（如文件名、大小等）
    is_recalled BOOLEAN NOT NULL DEFAULT false,  -- 是否已撤回
    sent_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    
    CONSTRAINT fk_group_messages_group FOREIGN KEY (group_id) REFERENCES groups(id) ON DELETE CASCADE,
    CONSTRAINT fk_group_messages_user FOREIGN KEY (from_user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- 索引
CREATE INDEX IF NOT EXISTS idx_group_messages_group_id ON group_messages(group_id);
CREATE INDEX IF NOT EXISTS idx_group_messages_from_user ON group_messages(from_user_id);
CREATE INDEX IF NOT EXISTS idx_group_messages_sent_at ON group_messages(sent_at DESC);
CREATE INDEX IF NOT EXISTS idx_group_messages_message_key ON group_messages(message_key);

-- 群组消息已读状态表
CREATE TABLE IF NOT EXISTS group_message_read_status (
    id BIGSERIAL PRIMARY KEY,
    group_id BIGINT NOT NULL,                    -- 群组 ID
    message_id BIGINT NOT NULL,                  -- 消息 ID
    user_id BIGINT NOT NULL,                     -- 用户 ID
    read_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    
    CONSTRAINT fk_group_read_status_group FOREIGN KEY (group_id) REFERENCES groups(id) ON DELETE CASCADE,
    CONSTRAINT fk_group_read_status_message FOREIGN KEY (message_id) REFERENCES group_messages(id) ON DELETE CASCADE,
    CONSTRAINT fk_group_read_status_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    CONSTRAINT unique_group_message_read UNIQUE(message_id, user_id)
);

-- 索引
CREATE INDEX IF NOT EXISTS idx_group_read_status_message ON group_message_read_status(message_id);
CREATE INDEX IF NOT EXISTS idx_group_read_status_user ON group_message_read_status(user_id);
CREATE INDEX IF NOT EXISTS idx_group_read_group_user ON group_message_read_status(group_id, user_id);

-- ==========================================
-- 触发器：自动更新 updated_at
-- ==========================================

-- friendships 表触发器
CREATE OR REPLACE FUNCTION update_friendships_updated_at()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = CURRENT_TIMESTAMP;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trigger_update_friendships_updated_at
    BEFORE UPDATE ON friendships
    FOR EACH ROW
    EXECUTE FUNCTION update_friendships_updated_at();

-- groups 表触发器
CREATE OR REPLACE FUNCTION update_groups_updated_at()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = CURRENT_TIMESTAMP;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trigger_update_groups_updated_at
    BEFORE UPDATE ON groups
    FOR EACH ROW
    EXECUTE FUNCTION update_groups_updated_at();

-- ==========================================
-- 注释
-- ==========================================

COMMENT ON TABLE friendships IS '好友关系表';
COMMENT ON COLUMN friendships.status IS '好友状态: pending=待确认, accepted=已接受, blocked=已屏蔽, deleted=已删除';
COMMENT ON COLUMN friendships.initiator_id IS '发起好友请求的用户 ID';

COMMENT ON TABLE groups IS '群组表';
COMMENT ON COLUMN groups.is_private IS '私密群组需要邀请码才能加入';
COMMENT ON COLUMN groups.settings IS 'JSON 格式的群组设置，如: {"allow_member_invite": true, "mute_all": false}';

COMMENT ON TABLE group_members IS '群组成员表';
COMMENT ON COLUMN group_members.role IS '成员角色: owner=群主, admin=管理员, member=普通成员';
COMMENT ON COLUMN group_members.muted_until IS '禁言截止时间，NULL 表示未禁言';

COMMENT ON TABLE group_messages IS '群组消息表';
COMMENT ON COLUMN group_messages.ciphertext IS '使用群组密钥加密的消息内容（Base64）';
COMMENT ON COLUMN group_messages.is_recalled IS '消息是否已被发送方撤回';

COMMENT ON TABLE group_message_read_status IS '群组消息已读状态表';
