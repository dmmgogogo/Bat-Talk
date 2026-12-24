-- 全新安装用的完整表结构（MySQL 8 / MariaDB 10.6 以上），已包含 migrations/ 里到 025 为止的全部改动。
-- 新库只执行这一个文件，不要再跑 migrations/；那些是给已有的库逐步升级用的。
--
--   mysql -u root -p -e "CREATE DATABASE secure_chat CHARACTER SET utf8mb4"
--   mysql -u root -p secure_chat < database/schema.sql

SET FOREIGN_KEY_CHECKS = 0;

CREATE TABLE `admin_audit_logs` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `action` varchar(32) NOT NULL COMMENT 'login_success, login_failed, logout, logout_all, ban_user, unban_user, reset_password, confirm_failed, update_upgrade',
  `ip` varchar(45) NOT NULL,
  `target` varchar(100) NOT NULL DEFAULT '' COMMENT '操作对象，如 user:12 用户名',
  `before_value` text NOT NULL COMMENT '改动前，JSON；没有为空串',
  `after_value` text NOT NULL COMMENT '改动后，JSON；没有为空串',
  `created_at` datetime NOT NULL,
  PRIMARY KEY (`id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `admin_upgrade_settings` (
  `id` int(11) NOT NULL COMMENT '恒为 1',
  `force_upgrade` tinyint(1) NOT NULL DEFAULT 0,
  `min_ios_version` varchar(32) NOT NULL DEFAULT '',
  `min_android_version` varchar(32) NOT NULL DEFAULT '',
  `min_macos_version` varchar(32) NOT NULL DEFAULT '',
  `app_store_url` varchar(500) NOT NULL DEFAULT '',
  `play_store_url` varchar(500) NOT NULL DEFAULT '',
  `message` varchar(500) NOT NULL DEFAULT '',
  `released_ios_version` varchar(32) NOT NULL DEFAULT '' COMMENT '管理员填的已发布版本，只用来核对最低版本，不下发',
  `released_android_version` varchar(32) NOT NULL DEFAULT '',
  `released_macos_version` varchar(32) NOT NULL DEFAULT '',
  `updated_at` datetime NOT NULL,
  PRIMARY KEY (`id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `call_diag_events` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `user_id` bigint(20) NOT NULL DEFAULT 0,
  `session_id` varchar(64) NOT NULL DEFAULT '',
  `call_id` varchar(64) NOT NULL DEFAULT '',
  `event` varchar(64) NOT NULL DEFAULT '',
  `stage` varchar(64) NOT NULL DEFAULT '',
  `ts_ms` bigint(20) NOT NULL DEFAULT 0,
  `app_version` varchar(32) NOT NULL DEFAULT '',
  `device_id` varchar(128) NOT NULL DEFAULT '',
  `device_model` varchar(128) NOT NULL DEFAULT '',
  `os` varchar(32) NOT NULL DEFAULT '',
  `os_version` varchar(128) NOT NULL DEFAULT '',
  `network_type` varchar(32) NOT NULL DEFAULT '',
  `public_ip_hint` varchar(64) NOT NULL DEFAULT '',
  `client_ip` varchar(64) NOT NULL DEFAULT '',
  `payload_json` longtext NOT NULL,
  `created_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  KEY `call_diag_events_user_id` (`user_id`),
  KEY `call_diag_events_session_id` (`session_id`),
  KEY `call_diag_events_call_id` (`call_id`),
  KEY `call_diag_events_event` (`event`),
  KEY `call_diag_events_stage` (`stage`),
  KEY `call_diag_events_ts_ms` (`ts_ms`),
  KEY `call_diag_events_network_type` (`network_type`),
  KEY `call_diag_events_created_at` (`created_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `conversation_user_clears` (
  `conversation_id` bigint(20) NOT NULL COMMENT '私聊会话 ID',
  `user_id` bigint(20) NOT NULL COMMENT '执行「只为我删除」的用户',
  `cleared_up_to_message_id` bigint(20) NOT NULL DEFAULT 0 COMMENT 'id 不大于它的消息对该用户不可见；只升不降',
  `created_at` datetime NOT NULL,
  `updated_at` datetime NOT NULL,
  PRIMARY KEY (`conversation_id`,`user_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `conversations` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `user_1_id` bigint(20) NOT NULL DEFAULT 0,
  `user_2_id` bigint(20) NOT NULL DEFAULT 0,
  `last_message_id` bigint(20) DEFAULT NULL,
  `last_message_at` datetime DEFAULT NULL,
  `is_pinned` tinyint(1) NOT NULL DEFAULT 0,
  `is_muted` tinyint(1) NOT NULL DEFAULT 0,
  `created_at` datetime NOT NULL,
  `updated_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_conversations_pair` (`user_1_id`,`user_2_id`),
  KEY `conversations_user_1_id` (`user_1_id`),
  KEY `conversations_user_2_id` (`user_2_id`),
  KEY `idx_conversations_last_at` (`last_message_at` DESC)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `devices` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `user_id` bigint(20) NOT NULL DEFAULT 0,
  `device_id` varchar(100) NOT NULL DEFAULT '',
  `device_name` varchar(100) DEFAULT NULL,
  `device_type` varchar(50) DEFAULT NULL,
  `push_provider` varchar(20) NOT NULL DEFAULT 'auto',
  `push_token` varchar(500) DEFAULT NULL,
  `is_active` tinyint(1) NOT NULL DEFAULT 1,
  `created_at` datetime NOT NULL,
  `updated_at` datetime NOT NULL,
  `last_seen_at` datetime DEFAULT NULL,
  `install_id` char(32) DEFAULT NULL COMMENT '客户端生成的设备号；NULL=旧版客户端的行',
  `session_version` int(11) NOT NULL DEFAULT 0 COMMENT '移除设备时自增，作废它的 token',
  `identity_fp` varchar(16) NOT NULL DEFAULT '' COMMENT '这台设备最近一次证明持有的身份公钥指纹',
  `voip_token` varchar(200) NOT NULL DEFAULT '' COMMENT 'iOS 的 PushKit token；非空=用 VoIP 推送接来电',
  `call_push` tinyint(4) NOT NULL DEFAULT 0 COMMENT '来电推送协议版本；0=没有上报',
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_devices_user_install` (`user_id`,`install_id`),
  KEY `devices_user_id` (`user_id`),
  KEY `idx_device_id` (`device_id`),
  KEY `idx_devices_voip_token` (`voip_token`),
  KEY `idx_devices_push_token` (`push_token`),
  KEY `idx_devices_push_provider` (`push_provider`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `friendships` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `user_id` bigint(20) NOT NULL DEFAULT 0,
  `friend_id` bigint(20) NOT NULL DEFAULT 0,
  `status` varchar(20) NOT NULL DEFAULT '',
  `initiator_id` bigint(20) NOT NULL DEFAULT 0,
  `message` longtext DEFAULT NULL,
  `created_at` datetime NOT NULL,
  `updated_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  KEY `friendships_user_id` (`user_id`),
  KEY `friendships_friend_id` (`friend_id`),
  KEY `friendships_status` (`status`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `group_encrypted_keys` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `group_id` bigint(20) NOT NULL DEFAULT 0,
  `user_id` bigint(20) NOT NULL DEFAULT 0,
  `encrypted_key` longtext NOT NULL,
  `distributor_user_id` bigint(20) NOT NULL DEFAULT 0,
  `key_version` int(11) NOT NULL DEFAULT 1,
  `created_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_group_user_version` (`group_id`,`user_id`,`key_version`),
  KEY `group_encrypted_keys_group_id` (`group_id`),
  KEY `group_encrypted_keys_user_id` (`user_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `group_members` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `group_id` bigint(20) NOT NULL DEFAULT 0,
  `user_id` bigint(20) NOT NULL DEFAULT 0,
  `role` varchar(20) NOT NULL DEFAULT '',
  `nickname` varchar(100) DEFAULT NULL,
  `joined_at` datetime NOT NULL,
  `muted_until` datetime DEFAULT NULL,
  `is_banned` tinyint(1) NOT NULL DEFAULT 0,
  PRIMARY KEY (`id`),
  KEY `group_members_group_id` (`group_id`),
  KEY `group_members_user_id` (`user_id`),
  KEY `idx_group_members_group_user` (`group_id`,`user_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `group_message_read_status` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `group_id` bigint(20) NOT NULL DEFAULT 0,
  `message_id` bigint(20) NOT NULL DEFAULT 0,
  `user_id` bigint(20) NOT NULL DEFAULT 0,
  `read_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  KEY `group_message_read_status_group_id` (`group_id`),
  KEY `group_message_read_status_message_id` (`message_id`),
  KEY `group_message_read_status_user_id` (`user_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `group_messages` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `group_id` bigint(20) NOT NULL DEFAULT 0,
  `from_user_id` bigint(20) NOT NULL DEFAULT 0,
  `message_type` int(11) NOT NULL DEFAULT 1,
  `ciphertext` longtext NOT NULL,
  `message_key` varchar(100) NOT NULL DEFAULT '',
  `encrypted_metadata` longtext DEFAULT NULL,
  `is_recalled` tinyint(1) NOT NULL DEFAULT 0,
  `sent_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  UNIQUE KEY `message_key` (`message_key`),
  KEY `group_messages_group_id` (`group_id`),
  KEY `group_messages_from_user_id` (`from_user_id`),
  KEY `idx_gmsg_group_sentat` (`group_id`,`sent_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `groups` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `group_name` varchar(100) NOT NULL DEFAULT '',
  `description` longtext DEFAULT NULL,
  `avatar` varchar(500) DEFAULT NULL,
  `owner_id` bigint(20) NOT NULL DEFAULT 0,
  `max_members` int(11) NOT NULL DEFAULT 500,
  `is_private` tinyint(1) NOT NULL DEFAULT 0,
  `invite_code` varchar(50) DEFAULT NULL,
  `settings` varchar(255) DEFAULT NULL,
  `created_at` datetime NOT NULL,
  `updated_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  UNIQUE KEY `invite_code` (`invite_code`),
  KEY `groups_owner_id` (`owner_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `identity_key_history` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `user_id` bigint(20) NOT NULL DEFAULT 0,
  `device_id` varchar(64) NOT NULL DEFAULT '',
  `identity_key` longtext NOT NULL,
  `key_fingerprint` varchar(16) NOT NULL DEFAULT '',
  `created_at` datetime NOT NULL,
  `replaced_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  KEY `identity_key_history_user_id` (`user_id`),
  KEY `identity_key_history_key_fingerprint` (`key_fingerprint`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `identity_keys` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `user_id` bigint(20) NOT NULL DEFAULT 0,
  `device_id` varchar(100) NOT NULL DEFAULT '',
  `registration_id` int(11) NOT NULL DEFAULT 0,
  `identity_key` longtext NOT NULL,
  `is_active` tinyint(1) NOT NULL DEFAULT 1,
  `created_at` datetime NOT NULL,
  `updated_at` datetime NOT NULL,
  `deleted_at` datetime DEFAULT NULL,
  `key_fingerprint` varchar(16) NOT NULL DEFAULT '',
  PRIMARY KEY (`id`),
  KEY `identity_keys_user_id` (`user_id`),
  KEY `identity_keys_device_id` (`device_id`),
  KEY `idx_identity_keys_key_fingerprint` (`key_fingerprint`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `identity_record_sync` (
  `user_id` bigint(20) NOT NULL,
  `version` bigint(20) NOT NULL COMMENT '客户端给的版本号，只升不降',
  `identity_fp` varchar(16) NOT NULL COMMENT '这份数据属于哪一把身份钥',
  `blob` mediumtext NOT NULL COMMENT '客户端加密后的 Base64，服务端不解',
  `updated_at` datetime NOT NULL,
  PRIMARY KEY (`user_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `message_delivery_status` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `message_id` bigint(20) NOT NULL DEFAULT 0,
  `recipient_user_id` bigint(20) NOT NULL DEFAULT 0,
  `recipient_device_id` varchar(100) NOT NULL DEFAULT '',
  `status` varchar(20) NOT NULL DEFAULT 'pending',
  `updated_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  KEY `message_delivery_status_message_id` (`message_id`),
  KEY `message_delivery_status_recipient_user_id` (`recipient_user_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `messages` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `conversation_id` bigint(20) NOT NULL DEFAULT 0,
  `from_user_id` bigint(20) NOT NULL DEFAULT 0,
  `to_user_id` bigint(20) NOT NULL DEFAULT 0,
  `ciphertext` longtext NOT NULL,
  `message_key` varchar(100) NOT NULL DEFAULT '',
  `message_type` varchar(20) NOT NULL DEFAULT 'text',
  `media_url` varchar(500) DEFAULT NULL,
  `media_size` bigint(20) DEFAULT NULL,
  `media_mime_type` varchar(100) DEFAULT NULL,
  `encrypted_metadata` longtext DEFAULT NULL,
  `read_at` datetime DEFAULT NULL,
  `created_at` datetime NOT NULL,
  `updated_at` datetime NOT NULL,
  `deleted_at` datetime DEFAULT NULL,
  PRIMARY KEY (`id`),
  UNIQUE KEY `message_key` (`message_key`),
  KEY `messages_conversation_id` (`conversation_id`),
  KEY `messages_from_user_id` (`from_user_id`),
  KEY `messages_to_user_id` (`to_user_id`),
  KEY `messages_created_at` (`created_at`),
  KEY `idx_messages_conv_id` (`conversation_id`,`id`),
  KEY `idx_messages_conv_createdat` (`conversation_id`,`created_at`),
  KEY `idx_messages_touser_id` (`to_user_id`,`id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `prekeys` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `user_id` bigint(20) NOT NULL DEFAULT 0,
  `device_id` varchar(100) NOT NULL DEFAULT '',
  `prekey_id` int(11) NOT NULL DEFAULT 0,
  `prekey_data` longtext NOT NULL,
  `is_used` tinyint(1) NOT NULL DEFAULT 0,
  `used_at` datetime DEFAULT NULL,
  `used_for_conversation_with` bigint(20) DEFAULT NULL,
  `created_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  KEY `prekeys_user_id` (`user_id`),
  KEY `prekeys_device_id` (`device_id`),
  KEY `prekeys_is_used` (`is_used`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `reports` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `reporter_id` bigint(20) NOT NULL DEFAULT 0,
  `reported_user_id` bigint(20) NOT NULL DEFAULT 0,
  `message_id` bigint(20) DEFAULT NULL,
  `reason` varchar(50) NOT NULL DEFAULT '',
  `description` longtext DEFAULT NULL,
  `status` varchar(20) NOT NULL DEFAULT 'pending',
  `created_at` datetime NOT NULL,
  `updated_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  KEY `reports_reporter_id` (`reporter_id`),
  KEY `reports_reported_user_id` (`reported_user_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `sessions` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `user_id` bigint(20) NOT NULL DEFAULT 0,
  `device_id` varchar(100) NOT NULL DEFAULT '',
  `contact_user_id` bigint(20) NOT NULL DEFAULT 0,
  `contact_device_id` varchar(100) NOT NULL DEFAULT '',
  `session_data` longtext NOT NULL,
  `is_active` tinyint(1) NOT NULL DEFAULT 1,
  `created_at` datetime NOT NULL,
  `updated_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  KEY `sessions_user_id` (`user_id`),
  KEY `sessions_contact_user_id` (`contact_user_id`),
  KEY `sessions_is_active` (`is_active`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `signed_prekeys` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `user_id` bigint(20) NOT NULL DEFAULT 0,
  `device_id` varchar(100) NOT NULL DEFAULT '',
  `signed_prekey_id` int(11) NOT NULL DEFAULT 0,
  `signed_prekey_data` longtext NOT NULL,
  `signature` longtext NOT NULL,
  `is_active` tinyint(1) NOT NULL DEFAULT 1,
  `created_at` datetime NOT NULL,
  `rotated_at` datetime DEFAULT NULL,
  PRIMARY KEY (`id`),
  KEY `signed_prekeys_user_id` (`user_id`),
  KEY `signed_prekeys_device_id` (`device_id`),
  KEY `signed_prekeys_is_active` (`is_active`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `sms_codes` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `phone_number` varchar(20) NOT NULL DEFAULT '',
  `code` varchar(10) NOT NULL DEFAULT '',
  `code_type` varchar(20) NOT NULL DEFAULT '',
  `is_used` tinyint(1) NOT NULL DEFAULT 0,
  `used_at` datetime DEFAULT NULL,
  `created_at` datetime NOT NULL,
  `expires_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  KEY `sms_codes_phone_number` (`phone_number`),
  KEY `sms_codes_code_type` (`code_type`),
  KEY `sms_codes_expires_at` (`expires_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `support_orders` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `user_id` bigint(20) NOT NULL DEFAULT 0,
  `platform` varchar(20) NOT NULL DEFAULT 'ios',
  `product_id` varchar(128) NOT NULL DEFAULT '',
  `transaction_id` varchar(128) NOT NULL DEFAULT '',
  `amount` decimal(12,2) NOT NULL DEFAULT 0.00,
  `receipt_data` longtext DEFAULT NULL,
  `created_at` datetime NOT NULL,
  PRIMARY KEY (`id`),
  UNIQUE KEY `transaction_id` (`transaction_id`),
  KEY `support_orders_user_id` (`user_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `sync_events` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `user_id` bigint(20) NOT NULL COMMENT '这条事件给谁',
  `type` varchar(32) NOT NULL,
  `payload` varchar(1000) NOT NULL COMMENT 'JSON',
  `created_at` datetime(3) NOT NULL COMMENT '要精确到毫秒，增量游标的 5 秒水位靠它',
  PRIMARY KEY (`id`),
  KEY `idx_sync_events_user` (`user_id`,`id`),
  KEY `idx_sync_events_created` (`created_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE `users` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `phone_number` varchar(20) NOT NULL DEFAULT '',
  `username` varchar(50) NOT NULL DEFAULT '',
  `nickname` varchar(100) DEFAULT NULL,
  `avatar_url` varchar(500) DEFAULT NULL,
  `public_key` longtext DEFAULT NULL,
  `created_at` datetime NOT NULL,
  `updated_at` datetime NOT NULL,
  `last_login_at` datetime DEFAULT NULL,
  `is_active` tinyint(1) NOT NULL DEFAULT 1,
  `deleted_at` datetime DEFAULT NULL,
  `vip` int(11) NOT NULL DEFAULT 0,
  `support_total_amount` decimal(12,2) NOT NULL DEFAULT 0.00,
  `support_level` int(11) NOT NULL DEFAULT 0,
  `emoji_status` varchar(32) DEFAULT NULL,
  `notification_preview` tinyint(1) NOT NULL DEFAULT 1,
  `password_hash` varchar(255) DEFAULT NULL COMMENT 'bcrypt hash；NULL/空=未设置密码（老用户）',
  `password_set_at` datetime DEFAULT NULL COMMENT '密码最后设置时间',
  `token_version` int(11) NOT NULL DEFAULT 0 COMMENT '改密码后自增，用于作废旧 token',
  `banned_at` datetime DEFAULT NULL COMMENT '封禁时间；NULL=未封禁',
  `must_change_password` tinyint(1) NOT NULL DEFAULT 0 COMMENT '1=当前是后台生成的一次性密码，必须先修改',
  `temp_password_expires_at` datetime DEFAULT NULL COMMENT '一次性密码的过期时间',
  `ban_base_tv` int(11) DEFAULT NULL COMMENT '封禁前的 token_version；NULL=最近的自增不只是封禁',
  PRIMARY KEY (`id`),
  UNIQUE KEY `phone_number` (`phone_number`),
  UNIQUE KEY `username` (`username`),
  KEY `idx_users_created_at` (`created_at` DESC)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

SET FOREIGN_KEY_CHECKS = 1;
