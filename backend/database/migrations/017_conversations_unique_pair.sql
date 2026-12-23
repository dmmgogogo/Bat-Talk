-- ============================================================================
-- 017_conversations_unique_pair.sql  （MySQL / MariaDB 方言）
--
-- 目的：给 1v1 会话加「用户对」唯一约束，配合 models/message 的 GetOrCreateConversation
--       （规范化 user_1_id<user_2_id + INSERT ... ON DUPLICATE KEY），杜绝并发首条消息
--       建出两条指向同一对用户的会话、把聊天历史拆成两半。纯并发正确性修复，不改数据语义。
--
-- ⚠️ 执行须知（重要）：
--   1. 本项目 SyncDB=false，ORM 不会自动建此索引，必须在生产手动执行本脚本。
--   2. 生产库为 MariaDB 11.4，本脚本语法 MySQL / MariaDB 两边兼容（未用 MySQL 8 函数索引）。
--   3. 执行前确认「规范化后无重复用户对」，否则第 2 步加唯一索引会因 Duplicate entry 失败：
--        SELECT LEAST(user_1_id,user_2_id) a, GREATEST(user_1_id,user_2_id) b, COUNT(*) c
--        FROM conversations GROUP BY a,b HAVING c > 1;
--      有结果需先人工合并这些会话再执行本脚本。
--   4. 大表加索引会加写锁，请低峰执行；本脚本仅供人工执行，禁止连生产自动跑 DDL。
-- ============================================================================

-- 1) 规范化存量：把 user_1_id > user_2_id 的行改成 user_1_id < user_2_id。
--    ⚠️ 不能写 `SET user_1_id=user_2_id, user_2_id=user_1_id`——MySQL/MariaDB 的 SET 从左到右
--    求值，第二个赋值会看到已被更新的 user_1_id，导致两列都变成较小值、抹掉较大 user id、毁数据，
--    且随后加唯一索引会因塌缩出的重复报 Duplicate entry。必须用派生表基于「原始值」计算后回写：
UPDATE conversations c
JOIN (
    SELECT id, LEAST(user_1_id, user_2_id) AS lo, GREATEST(user_1_id, user_2_id) AS hi
    FROM conversations
) x ON x.id = c.id
SET c.user_1_id = x.lo, c.user_2_id = x.hi
WHERE c.user_1_id > c.user_2_id;

-- 2) 加「用户对」唯一索引。此后并发插入同一对用户会撞唯一键，被 ON DUPLICATE KEY 复用为同一条。
-- 已有以这些列开头的索引就跳过，不论叫什么名字
SET @sql_conv_pair := IF(
  (SELECT COUNT(1) FROM (
    SELECT GROUP_CONCAT(column_name ORDER BY seq_in_index) AS cols FROM information_schema.statistics
    WHERE table_schema = DATABASE() AND table_name = 'conversations' AND non_unique = 0 GROUP BY index_name
  ) AS k WHERE cols = 'user_1_id,user_2_id') = 0,
  'ALTER TABLE conversations ADD UNIQUE KEY uk_conversations_pair (user_1_id, user_2_id)',
  'SELECT 1'
);
PREPARE stmt FROM @sql_conv_pair;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;
