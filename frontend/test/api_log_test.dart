// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:bat_talk/services/api_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('扫码授权的会话号不进日志，其他地址照常', () {
    final id = 'ab' * 16;
    final paths = ['/pairing/sessions/$id', '/pairing/sessions/$id/payload'];
    for (final path in paths) {
      final text = ApiService.loggableUri(Uri.parse('https://x/api/v1$path'));
      expect(text, isNot(contains(id)));
      expect(text, contains('/pairing/'));
    }
    const other = 'https://x/api/v1/keys/status?a=1';
    expect(ApiService.loggableUri(Uri.parse(other)), other);
  });
}
