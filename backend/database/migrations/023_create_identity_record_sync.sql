-- ============================================================================
-- 023_create_identity_record_sync.sql  （MySQL / MariaDB 方言）
--
-- 目的：联系人公钥记录和验证状态在同一账号的多台设备间同步。每个账号一行，内容由客户端加密，
--       服务端只存密文和版本号。规格见 docs/multi-device-implementation.md 5.1。
--
-- ⚠️ 执行须知（重要）：
--   1. 本项目 SyncDB=false，ORM 不会自动建表，必须在生产手动执行本脚本。
--   2. **必须先执行本脚本，再部署带 /keys/record-sync 的新二进制**：
--      重置身份的事务也会删这张表的行，表不存在会让重置身份失败。
--   3. blob 是保留字，建表和查询都要加反引号。
--   4. CREATE TABLE IF NOT EXISTS 可重复执行。仅供人工执行，禁止连生产自动跑 DDL。
-- ============================================================================

CREATE TABLE IF NOT EXISTS identity_record_sync (
    user_id     BIGINT      NOT NULL PRIMARY KEY,
    version     BIGINT      NOT NULL COMMENT '客户端给的版本号，只升不降',
    identity_fp VARCHAR(16) NOT NULL COMMENT '这份数据属于哪一把身份钥',
    `blob`      MEDIUMTEXT  NOT NULL COMMENT '客户端加密后的 Base64，服务端不解',
    updated_at  DATETIME    NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
