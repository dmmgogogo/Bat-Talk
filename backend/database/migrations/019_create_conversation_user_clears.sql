-- ============================================================================
-- 019_create_conversation_user_clears.sql  （MySQL / MariaDB 方言）
--
-- 目的：私聊「删除对话」不勾选「为我和对方删除」时，参照 Telegram 只对自己删除。
--       服务端按用户记一条删除水位：id 不大于 cleared_up_to_message_id 的消息对该用户不再可见
--       （消息列表、增量同步、会话列表的最后一条消息和未读数都按它过滤），对方不受影响；
--       对方之后再发消息，id 比水位大，只有新消息回到这个用户的列表里。
--       没有记录的用户看到全部消息，旧客户端行为不变。
--
-- ⚠️ 执行须知（重要）：
--   1. 本项目 SyncDB=false，ORM 不会自动建表，必须在生产手动执行本脚本。
--   2. **必须先执行本脚本，再部署带 clear-conversation-for-me 的新二进制**：
--      新版的会话列表、消息列表、增量拉取都 LEFT JOIN 这张表，表不存在会让这三个接口全部报错。
--   3. 生产库为 MariaDB 11.4，CREATE TABLE IF NOT EXISTS 可重复执行。
--   4. 本脚本仅供人工执行，禁止连生产自动跑 DDL。
-- ============================================================================

CREATE TABLE IF NOT EXISTS conversation_user_clears (
    conversation_id          BIGINT   NOT NULL COMMENT '私聊会话 ID',
    user_id                  BIGINT   NOT NULL COMMENT '执行「只为我删除」的用户',
    cleared_up_to_message_id BIGINT   NOT NULL DEFAULT 0 COMMENT 'id 不大于它的消息对该用户不可见；只升不降',
    created_at               DATETIME NOT NULL,
    updated_at               DATETIME NOT NULL,
    -- 查询都按 (会话, 当前用户) 等值命中，主键即可覆盖，不需要额外索引
    PRIMARY KEY (conversation_id, user_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
