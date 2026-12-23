-- ============================================================================
-- 022_0_dedup_group_encrypted_keys.sql  （MySQL / MariaDB 方言）
--
-- 目的：同一个群、同一个成员、同一个版本有多行群密钥包裹时，只留一行，022 的唯一键才建得上。
--       1.9.0 的后端「先查后插」没有加锁，同时分发就会插出多行。
--
-- 现在取的是哪一行：1.9.0 和新版后端取密钥都是
--     WHERE group_id = ? AND user_id = ? ORDER BY key_version DESC LIMIT 1
--   版本相同时返回哪一行，数据库不保证；演练库用两版后端实测，取到的都是 id 最小的，补发时更新的也是它。
--   线上试跑时对每一组用后端的原样查询核对一次（必须查整列，只查 id 时结果可能不同）：
--     SELECT id, group_id, user_id, encrypted_key, distributor_user_id, key_version, created_at
--     FROM group_encrypted_keys WHERE group_id = ? AND user_id = ? ORDER BY key_version DESC LIMIT 1;
--   取到的不是标「保留」的那行、而它的 usable 是 1 时，把它的 id 填进 @keep_ids。
--   客户端新旧版都只拿到这一行：1.9.0 用分发者当前的公钥解，新版用已记录的当前或历史公钥解。
--
-- 留哪一行：包裹由「分发者私钥 + 成员公钥」加密，服务器解不开，只能按时间推断。一行写入之后，
--   分发者和成员都没换过身份公钥，这行就一定还解得开。能确定解得开的里面留 id 最小的：
--   现在取到的、补发时更新的都是它（更新不改 created_at，所以不能看谁的时间新）。
--   一组里没有一行能确定时，整组不动、列在第一个结果里标成「不动，要人选」，由人决定后填 @keep_ids 再执行一遍。
--
-- 影响：已经拿到群密钥的手机存在本机，不受影响；只有重装、换机后要重新领取的才读这张表。
--
-- ⚠️ 执行须知：
--   1. 在 022 之前执行。整份在同一个连接里执行（用到临时表和变量），不要逐句换连接。
--   2. 先备份：被删的行原样存进 group_encrypted_keys_dedup_backup，确认上线稳定后再人工删掉这张表。
--      恢复某一行：先删掉 022 建的唯一键或现在留着的那行，再从备份表插回去。
--   3. 可以重复执行：没有重复就什么都不做，备份不会重复写。
--   4. 先加一句 SET @dry_run = 1; 跑一遍，看第一个结果里每行打算怎么处理；没问题再正式执行。
--      正式执行后第二个结果的 problems 应为 0；不为 0 就是还有「不动，要人选」的组。
--   5. 本脚本仅供人工执行，执行前要得到确认。
-- ============================================================================

-- 人工指定要保留的 id，逗号分隔，没有空格，如 '12,34'。平时留空
SET @keep_ids := COALESCE(@keep_ids, '');
-- 设成 1 只看打算怎么处理，不备份也不删
SET @dry_run := COALESCE(@dry_run, 0);

CREATE TABLE IF NOT EXISTS group_encrypted_keys_dedup_backup (
    id                  BIGINT      NOT NULL PRIMARY KEY COMMENT '原来的 id',
    group_id            BIGINT      NOT NULL,
    user_id             BIGINT      NOT NULL,
    encrypted_key       LONGTEXT    NOT NULL,
    distributor_user_id BIGINT      NOT NULL,
    key_version         INT         NOT NULL,
    created_at          DATETIME    NULL,
    kept_id             BIGINT      NOT NULL COMMENT '这一组留下的是哪一行',
    removed_at          DATETIME    NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- 每个用户最近一次换身份公钥（或首次登记）的时间；现在没有公钥的不在里面
DROP TEMPORARY TABLE IF EXISTS tmp_gek_key_changed;
CREATE TEMPORARY TABLE tmp_gek_key_changed AS
SELECT k.user_id, GREATEST(MAX(k.created_at), COALESCE((SELECT MAX(h.replaced_at) FROM identity_key_history h WHERE h.user_id = k.user_id), '1970-01-02')) AS changed_at
FROM identity_keys k
WHERE k.is_active = 1
GROUP BY k.user_id;

-- 一条语句里不能两次用同一张临时表，另存一份给分发者
DROP TEMPORARY TABLE IF EXISTS tmp_gek_key_changed_2;
CREATE TEMPORARY TABLE tmp_gek_key_changed_2 AS SELECT * FROM tmp_gek_key_changed;

-- 重复的每一行，usable=1 表示能确定还解得开
DROP TEMPORARY TABLE IF EXISTS tmp_gek_dup;
CREATE TEMPORARY TABLE tmp_gek_dup AS
SELECT g.id, g.group_id, g.user_id, g.key_version, g.distributor_user_id, g.created_at,
       COALESCE(g.created_at > me.changed_at AND g.created_at > d.changed_at, 0) AS usable,
       FIND_IN_SET(g.id, @keep_ids) > 0 AS chosen
FROM group_encrypted_keys g
JOIN (
    SELECT group_id, user_id, key_version FROM group_encrypted_keys
    GROUP BY group_id, user_id, key_version HAVING COUNT(*) > 1
) dup ON dup.group_id = g.group_id AND dup.user_id = g.user_id AND dup.key_version = g.key_version
LEFT JOIN tmp_gek_key_changed me ON me.user_id = g.user_id
LEFT JOIN tmp_gek_key_changed_2 d ON d.user_id = g.distributor_user_id;

DROP TEMPORARY TABLE IF EXISTS tmp_gek_keep;
CREATE TEMPORARY TABLE tmp_gek_keep AS
SELECT group_id, user_id, key_version,
       COALESCE(MIN(IF(chosen, id, NULL)), MIN(IF(usable, id, NULL))) AS keep_id
FROM tmp_gek_dup
GROUP BY group_id, user_id, key_version
HAVING keep_id IS NOT NULL;

-- 打算怎么处理。公钥记录的更新时间晚于包裹时要多看一眼：015 之前换过的公钥没有历史记录，上面推断不出来
SELECT d.group_id, d.user_id, d.key_version, d.id, d.distributor_user_id, d.created_at, d.usable,
       CASE WHEN k.keep_id IS NULL THEN '不动，要人选' WHEN k.keep_id = d.id THEN '保留' ELSE '备份后删除' END AS action,
       (SELECT MAX(updated_at) FROM identity_keys WHERE user_id = d.user_id AND is_active = 1) AS member_key_updated,
       (SELECT MAX(updated_at) FROM identity_keys WHERE user_id = d.distributor_user_id AND is_active = 1) AS distributor_key_updated
FROM tmp_gek_dup d
LEFT JOIN tmp_gek_keep k ON k.group_id = d.group_id AND k.user_id = d.user_id AND k.key_version = d.key_version
ORDER BY d.group_id, d.user_id, d.id;

START TRANSACTION;

INSERT IGNORE INTO group_encrypted_keys_dedup_backup
    (id, group_id, user_id, encrypted_key, distributor_user_id, key_version, created_at, kept_id, removed_at)
SELECT g.id, g.group_id, g.user_id, g.encrypted_key, g.distributor_user_id, g.key_version, g.created_at, k.keep_id, NOW()
FROM group_encrypted_keys g
JOIN tmp_gek_keep k ON k.group_id = g.group_id AND k.user_id = g.user_id AND k.key_version = g.key_version
WHERE g.id <> k.keep_id AND @dry_run = 0;

-- 只删备份里有、而且内容一样的
DELETE g FROM group_encrypted_keys g
JOIN tmp_gek_keep k ON k.group_id = g.group_id AND k.user_id = g.user_id AND k.key_version = g.key_version
JOIN group_encrypted_keys_dedup_backup b ON b.id = g.id AND b.encrypted_key = g.encrypted_key
WHERE g.id <> k.keep_id AND @dry_run = 0;

COMMIT;

-- 核对：还有重复的组数 + 备份过却一行不剩的组数
SELECT
    (SELECT COUNT(*) FROM (SELECT 1 FROM group_encrypted_keys GROUP BY group_id, user_id, key_version HAVING COUNT(*) > 1) x)
  + (SELECT COUNT(*) FROM group_encrypted_keys_dedup_backup b WHERE b.kept_id NOT IN (SELECT id FROM group_encrypted_keys)) AS problems,
    (SELECT COUNT(*) FROM group_encrypted_keys_dedup_backup) AS backed_up,
    (SELECT COUNT(*) FROM group_encrypted_keys) AS remaining;
