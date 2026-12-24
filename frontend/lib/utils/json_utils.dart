// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// JSON 安全解析工具类
/// 用于处理后端返回的可能为 null 的数据
class JsonUtils {
  /// 安全获取 int 值
  static int getInt(Map<String, dynamic> json, String key, {int defaultValue = 0}) {
    final value = json[key];
    if (value == null) return defaultValue;
    if (value is int) return value;
    if (value is double) return value.toInt();
    if (value is String) return int.tryParse(value) ?? defaultValue;
    return defaultValue;
  }

  /// 安全获取可 nullable 的 int 值
  static int? getIntOrNull(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value == null) return null;
    if (value is int) return value;
    if (value is double) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }

  /// 秒级时间戳转本地时间。超出范围的截到公元 1 年或 9999 年，不抛异常。
  static DateTime dateFromSeconds(int seconds) =>
      DateTime.fromMillisecondsSinceEpoch(
          seconds.clamp(-62135596800, 253402300799) * 1000);

  /// 安全获取 String 值
  static String getString(Map<String, dynamic> json, String key, {String defaultValue = ''}) {
    final value = json[key];
    if (value == null) return defaultValue;
    if (value is String) {
      // 空字符串返回默认值
      return value.isEmpty ? defaultValue : value;
    }
    return value.toString();
  }

  /// 安全获取可 nullable 的 String 值（空字符串转为 null）
  static String? getStringOrNull(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value == null) return null;
    if (value is String) {
      // 空字符串返回 null
      return value.isEmpty ? null : value;
    }
    return value.toString();
  }

  /// 安全获取 bool 值
  static bool getBool(Map<String, dynamic> json, String key, {bool defaultValue = false}) {
    final value = json[key];
    if (value == null) return defaultValue;
    if (value is bool) return value;
    if (value is int) return value != 0;
    if (value is String) {
      final lower = value.toLowerCase();
      if (lower == 'true' || lower == '1') return true;
      if (lower == 'false' || lower == '0') return false;
    }
    return defaultValue;
  }

  /// 安全获取 double 值
  static double getDouble(Map<String, dynamic> json, String key, {double defaultValue = 0.0}) {
    final value = json[key];
    if (value == null) return defaultValue;
    if (value is double) return value;
    if (value is int) return value.toDouble();
    if (value is String) return double.tryParse(value) ?? defaultValue;
    return defaultValue;
  }

  /// 安全获取 List
  static List<T> getList<T>(
    Map<String, dynamic> json,
    String key,
    T Function(dynamic) converter, {
    List<T>? defaultValue,
  }) {
    final value = json[key];
    if (value == null) return defaultValue ?? [];
    if (value is List) {
      return value.map((e) {
        try {
          return converter(e);
        } catch (e) {
          return null;
        }
      }).whereType<T>().toList();
    }
    return defaultValue ?? [];
  }

  /// 安全获取 Map
  static Map<String, dynamic> getMap(
    Map<String, dynamic> json,
    String key, {
    Map<String, dynamic>? defaultValue,
  }) {
    final value = json[key];
    if (value == null) return defaultValue ?? {};
    if (value is Map) return Map<String, dynamic>.from(value);
    return defaultValue ?? {};
  }

  /// 检查字段是否存在且不为 null
  static bool hasValue(Map<String, dynamic> json, String key) {
    return json.containsKey(key) && json[key] != null;
  }

  /// 检查字段是否为空（null 或空字符串）
  static bool isEmpty(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value == null) return true;
    if (value is String) return value.isEmpty;
    return false;
  }
}
