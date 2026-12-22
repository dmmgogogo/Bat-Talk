-- ============================================================================
-- 022_create_sync_events.sql  （MySQL / MariaDB 方言）
--
-- 1. 同步事件表：删除、清空、撤回、已读写一条事件，同账号的其他设备按 id 增量拉取。
-- 2. 群密钥包裹补唯一键：同一个群、同一个成员、同一个版本只能有一行。仓库的 010 写了这个键，
--    但有的库没有执行到。
--
-- ⚠️ 执行须知：
--   1. 必须在新二进制之前执行：新二进制的删除、清空、撤回、标记已读都会在同一事务里写 sync_events，
--      没有这张表这些接口会全部失败。旧二进制不读这张表，可以照常运行。
--   2. 执行前先跑下面三条只读自查：
--        SELECT group_id, user_id, key_version, COUNT(*) c FROM group_encrypted_keys
--        GROUP BY group_id, user_id, key_version HAVING c > 1;
--          应无结果。有结果要先处理重复数据，否则 ALTER 会失败。
--        SELECT key_version, COUNT(*) FROM group_encrypted_keys GROUP BY key_version;
--          应只有版本 1。有别的版本要先处理：取密钥时取的是最大版本，会盖过正常的版本 1。
--        SHOW INDEX FROM group_encrypted_keys;
--          已有 (group_id, user_id, key_version) 的唯一键就跳过下面的 ALTER，不论它叫什么名字。
--   3. 建表和占位事件可以重复执行；ALTER 重复执行会报唯一键已存在，不影响数据。
--   4. 占位事件要在新二进制上线前至少 5 秒写入，按本脚本的顺序执行即满足。
--   5. 本脚本仅供人工执行，执行前要得到确认。
-- ============================================================================

CREATE TABLE IF NOT EXISTS sync_events (
    id         BIGINT AUTO_INCREMENT PRIMARY KEY,
    user_id    BIGINT        NOT NULL COMMENT '这条事件给谁',
    type       VARCHAR(32)   NOT NULL,
    payload    VARCHAR(1000) NOT NULL COMMENT 'JSON',
    created_at DATETIME      NOT NULL,
    KEY idx_sync_events_user (user_id, id),
    KEY idx_sync_events_created (created_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- 占位事件：表里没有满 5 秒的行时，初始游标只能取「最小 id 减 1」，会越过还没提交的更小 id。
-- 预置一行就不会出现这种情况。user_id 0 不是任何用户，谁都拉不到它。表里已有行时不再插入，可以重复执行。
INSERT INTO sync_events (user_id, type, payload, created_at)
SELECT 0, 'placeholder', '{}', NOW() FROM DUAL WHERE NOT EXISTS (SELECT 1 FROM sync_events);

ALTER TABLE group_encrypted_keys ADD UNIQUE KEY uk_group_user_version (group_id, user_id, key_version);
