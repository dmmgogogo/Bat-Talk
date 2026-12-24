// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import '../services/contact_key_service.dart';
import '../services/e2ee/e2ee_exceptions.dart';
import '../services/signal_protocol_service.dart';
import '../utils/exceptions.dart';
import 'i18n/app_text.dart';

/// 发送、分发失败提示里的原因。公钥相关的给出能看懂的说明，其他用错误本身的说明。
String sendErrorText(Object error, AppText text) => switch (error) {
      IdentityKeyChangedException() => text.t('contact_key_changed_error'),
      ContactKeyUnavailableException() => text.t('contact_key_unavailable'),
      E2eeException() => text.t('contact_key_unreadable_error'),
      ContactNotVerifiedException() => text.t('contact_unverified'),
      _ => errorText(error),
    };

/// 联系人公钥状态的短标签。
String contactKeyStatusText(ContactKeyStatus status, AppText text) =>
    text.t(switch (status) {
      ContactKeyStatus.verified => 'contact_verified',
      ContactKeyStatus.changed => 'contact_key_changed_chip',
      ContactKeyStatus.unreadable => 'contact_key_unreadable_chip',
      ContactKeyStatus.unknown ||
      ContactKeyStatus.unverified =>
        'contact_unverified',
    });
