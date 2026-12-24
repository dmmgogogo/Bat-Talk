// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 通用响应
class ApiResponse<T> {
  final int code;
  final String msg;
  final T? data;

  ApiResponse({
    required this.code,
    required this.msg,
    this.data,
  });

  factory ApiResponse.fromJson(
      Map<String, dynamic> json, T Function(dynamic)? dataParser) {
    return ApiResponse(
      code: json['code'],
      msg: json['msg'],
      data: json['data'] != null && dataParser != null
          ? dataParser(json['data'])
          : null,
    );
  }

  bool get isSuccess => code == 200;
}

/// 分页查询参数
class PageQuery {
  final int page;
  final int pageSize;

  PageQuery({
    this.page = 1,
    this.pageSize = 20,
  });

  Map<String, dynamic> toJson() {
    return {
      'page': page,
      'page_size': pageSize,
    };
  }
}

/// 分页响应
class PageResponse<T> {
  final List<T> items;
  final int total;
  final int page;
  final int pageSize;

  PageResponse({
    required this.items,
    required this.total,
    required this.page,
    required this.pageSize,
  });

  int get totalPages => (total / pageSize).ceil();
  bool get hasMore => page < totalPages;
}
