-- ============================================================================
-- 016_add_composite_indexes.sql  （MySQL 方言）
--
-- 目的：为高频查询补充复合索引，配合 N+1 优化降低扫描量。纯性能变更，不改数据。
--
-- ⚠️ 执行须知（重要）：
--   1. 本项目 dbase 初始化 SyncDB=false（见 std-library-slim/dbase：仅当 opt.SyncDB 为真
--      才 RunSyncdb），ORM 不会自动建这些索引，必须在生产 MySQL 手动执行本脚本。
--   2. 可以重复执行：已有等效索引（按列判断，不看名字）就跳过。自查：
--
--        SELECT INDEX_NAME, GROUP_CONCAT(COLUMN_NAME ORDER BY SEQ_IN_INDEX) AS cols
--        FROM information_schema.STATISTICS
--        WHERE TABLE_SCHEMA = DATABASE()
--          AND TABLE_NAME IN ('messages','group_messages')
--        GROUP BY INDEX_NAME;
--
--   3. 大表上加索引会加写锁/耗时，请在低峰期执行，必要时用 pt-online-schema-change 等在线工具。
--   4. 本脚本仅供人工在生产库执行，禁止连接生产库自动跑 DDL。
-- ============================================================================

-- messages(conversation_id, id)
-- 覆盖会话内按消息 id 分页：GetMessages 的
--   WHERE conversation_id = ? [AND id < ? | AND id > ?]
-- 以及 GetConversations 定位会话最后一条消息的子查询
-- 覆盖 GetMessages 会话内按 id 分页（WHERE conversation_id=? AND id </> ?）
-- 和 DeleteMyMessagesInConversation 的 WHERE conversation_id = ? 前缀。
-- 已有以这些列开头的索引就跳过，不论叫什么名字
SET @sql_conv_id := IF(
  (SELECT COUNT(1) FROM (
    SELECT GROUP_CONCAT(column_name ORDER BY seq_in_index) AS cols FROM information_schema.statistics
    WHERE table_schema = DATABASE() AND table_name = 'messages' GROUP BY index_name
  ) AS k WHERE CONCAT(cols, ',') LIKE 'conversation\_id,id,%') = 0,
  'CREATE INDEX idx_messages_conv_id ON messages (conversation_id, id)',
  'SELECT 1'
);
PREPARE stmt FROM @sql_conv_id;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

-- messages(conversation_id, created_at)
-- 覆盖 GetConversations 定位会话最后一条消息的相关子查询：
--   SELECT m2.id FROM messages m2 WHERE m2.conversation_id = c.id ORDER BY m2.created_at DESC LIMIT 1
-- 该子查询排序键是 created_at（非 id），上面的 (conversation_id, id) 不能避免 filesort，故单列此索引。
-- 已有以这些列开头的索引就跳过，不论叫什么名字
SET @sql_conv_createdat := IF(
  (SELECT COUNT(1) FROM (
    SELECT GROUP_CONCAT(column_name ORDER BY seq_in_index) AS cols FROM information_schema.statistics
    WHERE table_schema = DATABASE() AND table_name = 'messages' GROUP BY index_name
  ) AS k WHERE CONCAT(cols, ',') LIKE 'conversation\_id,created\_at,%') = 0,
  'CREATE INDEX idx_messages_conv_createdat ON messages (conversation_id, created_at)',
  'SELECT 1'
);
PREPARE stmt FROM @sql_conv_createdat;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

-- messages(to_user_id, id)
-- 覆盖按接收者增量拉取：PullNewMessages 的
--   WHERE to_user_id = ? AND id > ? ORDER BY ... LIMIT ?
-- 以及 UpdateMessageStatus / MarkConversationRead 中 to_user_id = ? 的过滤。
-- 已有以这些列开头的索引就跳过，不论叫什么名字
SET @sql_touser_id := IF(
  (SELECT COUNT(1) FROM (
    SELECT GROUP_CONCAT(column_name ORDER BY seq_in_index) AS cols FROM information_schema.statistics
    WHERE table_schema = DATABASE() AND table_name = 'messages' GROUP BY index_name
  ) AS k WHERE CONCAT(cols, ',') LIKE 'to\_user\_id,id,%') = 0,
  'CREATE INDEX idx_messages_touser_id ON messages (to_user_id, id)',
  'SELECT 1'
);
PREPARE stmt FROM @sql_touser_id;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

-- group_messages(group_id, sent_at)
-- 覆盖群消息正常分页：GetGroupMessages 的
--   WHERE gm.group_id = ? AND gm.is_recalled = false ORDER BY gm.sent_at DESC, gm.id DESC LIMIT ? OFFSET ?
-- 按 group_id 收敛后用 sent_at 有序读取，减少 filesort。
-- 已有以这些列开头的索引就跳过，不论叫什么名字
SET @sql_group_sentat := IF(
  (SELECT COUNT(1) FROM (
    SELECT GROUP_CONCAT(column_name ORDER BY seq_in_index) AS cols FROM information_schema.statistics
    WHERE table_schema = DATABASE() AND table_name = 'group_messages' GROUP BY index_name
  ) AS k WHERE CONCAT(cols, ',') LIKE 'group\_id,sent\_at,%') = 0,
  'CREATE INDEX idx_gmsg_group_sentat ON group_messages (group_id, sent_at)',
  'SELECT 1'
);
PREPARE stmt FROM @sql_group_sentat;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;
