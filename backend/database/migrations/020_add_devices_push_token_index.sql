-- ============================================================================
-- 020_add_devices_push_token_index.sql  （MySQL / MariaDB 方言）
--
-- 目的：为 devices.push_token 补一个普通索引。纯性能变更，不改数据、不改结构语义。
--
-- 为什么需要：「登出不下线设备」的修复在每个推送 token 入库前，都要先把同一个 token
--       从别的账号名下摘掉（models/auth/user.go 的 releasePushTokenFromOtherUsers），
--       查询形如 WHERE push_token = ? AND NOT user_id = ?。这条路径跑在
--       POST /devices/register 和 PUT /devices/push-token 上，也就是每次登录、
--       每次 iOS 冷启动补传 token 都会走一次，而且是 SELECT + UPDATE 各一次。
--       push_token 上原本没有任何索引（devices 现有索引只覆盖 user_id、device_id、
--       push_provider），所以这两条语句都是全表扫描；无索引的 UPDATE 在 InnoDB
--       默认隔离级别下还会对扫过的每一行加 next-key lock，与每次 WebSocket 连接时
--       刷新 last_seen_at 的 UPDATE 争用同一张表。devices 行数随注册用户线性增长。
--
-- ⚠️ 执行须知（重要）：
--   1. Device 模型的 push_token 字段没有 index/unique 的 orm tag，ORM 不会自动建这个索引，
--      必须在生产手动执行本脚本。
--   2. 可以重复执行：已有以 push_token 开头的索引就跳过，不论叫什么名字。自查：
--
--        SELECT INDEX_NAME, GROUP_CONCAT(COLUMN_NAME ORDER BY SEQ_IN_INDEX) AS cols
--        FROM information_schema.STATISTICS
--        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'devices'
--        GROUP BY INDEX_NAME;
--
--   3. 这是普通索引，不是 UNIQUE。不能建成 UNIQUE：库里"无 token"同时存在 NULL
--      （012 加列时的历史行）和空串（本次改动写入的值）两种表示，空串会互相冲突。
--   4. 本脚本可以在新二进制之前或之后执行，不存在顺序依赖（缺索引只影响性能，不影响正确性）。
--   5. 大表上加索引会耗时并加写锁，请在低峰期执行。
--   6. 本脚本仅供人工在生产库执行，禁止连接生产库自动跑 DDL。
-- ============================================================================

-- 已有以这些列开头的索引就跳过，不论叫什么名字
SET @sql_push_token := IF(
  (SELECT COUNT(1) FROM (
    SELECT GROUP_CONCAT(column_name ORDER BY seq_in_index) AS cols FROM information_schema.statistics
    WHERE table_schema = DATABASE() AND table_name = 'devices' GROUP BY index_name
  ) AS k WHERE CONCAT(cols, ',') LIKE 'push\_token,%') = 0,
  'CREATE INDEX idx_devices_push_token ON devices (push_token)',
  'SELECT 1'
);
PREPARE stmt FROM @sql_push_token;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;
