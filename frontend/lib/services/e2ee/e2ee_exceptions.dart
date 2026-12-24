// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 端到端加密纯函数模块的异常。
///
/// 异常信息只写字段名和原因，不带密钥、明文、密文，也不拼接底层异常
/// （`jsonDecode` 的 FormatException 会带原文片段）。
library;

/// 本模块所有异常的基类。
sealed class E2eeException implements Exception {
  final String message;
  const E2eeException(this.message);

  @override
  String toString() => '$runtimeType: $message';
}

/// 调用方传入的参数不合法（密钥长度不对、整数为负或越界等）。属于本机代码的错误。
class E2eeInvalidInputException extends E2eeException {
  const E2eeInvalidInputException(super.message);
}

/// 收到或读到的数据结构不对：Base64、JSON、字段缺失、类型或长度不符。
class E2eeMalformedException extends E2eeException {
  const E2eeMalformedException(super.message);
}

/// 版本号不是本格式的版本。[version] 为 null 表示没有 `v` 字段（旧格式）。
/// 调用方可以据此转到旧格式的解密。
class E2eeUnsupportedVersionException extends E2eeException {
  final int? version;
  const E2eeUnsupportedVersionException(this.version) : super('不支持的格式版本');
}

/// 数据自称的内容与调用方期望的不符。[field] 是不符的字段名。
class E2eeContextMismatchException extends E2eeException {
  final String field;
  const E2eeContextMismatchException(this.field) : super('$field 与期望不符');
}

/// AES-GCM 认证失败：密钥不对，或密文、附加认证数据被改动。无法区分。
class E2eeAuthenticationException extends E2eeException {
  const E2eeAuthenticationException() : super('认证失败');
}

/// offer 的时间比本机晚太多。回 `call_reject`，原因 `clock_skew`，双方提示检查系统时间。
class E2eeOfferFromFutureException extends E2eeException {
  const E2eeOfferFromFutureException() : super('来电时间晚于本机');
}

/// offer 的时间比本机早太多，可能是重放的旧来电。只丢弃并记日志，不回应也不提示用户。
class E2eeOfferExpiredException extends E2eeException {
  const E2eeOfferExpiredException() : super('来电已过期');
}

/// 通话状态对象的调用顺序不对：重复接受 answer 或 call_sas、还没接受就取揭示或
/// emoji、重复生成 offer 或 answer。收到重复信令时忽略即可，不必挂断。
class E2eeCallStateException extends E2eeException {
  const E2eeCallStateException(super.message);
}

/// SDP 里的 DTLS 指纹不可用：去重后不是恰好一条、写法不对，或含 sha-256 以外的算法。
class E2eeDtlsFingerprintException extends E2eeException {
  const E2eeDtlsFingerprintException(super.message);
}

/// 联系人公钥有未确认的变更，不能加密或分发。
class IdentityKeyChangedException extends E2eeException {
  const IdentityKeyChangedException() : super('联系人公钥已变更，等待用户确认');
}

/// 用户在界面上看到的公钥，和记录里要确认或要标记已验证的那把不是同一把。
/// 多半是显示期间公钥又变了，需要刷新界面重新核对。
class IdentityKeyMismatchException extends E2eeException {
  const IdentityKeyMismatchException(super.message);
}
