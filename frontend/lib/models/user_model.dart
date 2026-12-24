// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:hive/hive.dart';

part 'user_model.g.dart';

@HiveType(typeId: 0)
class User {
  @HiveField(0)
  final int id;

  @HiveField(1)
  final String phoneNumber;

  @HiveField(2)
  final String username;

  @HiveField(3)
  final String? avatarUrl;

  @HiveField(4)
  final String? status;

  @HiveField(5)
  final String? signature;

  User({
    required this.id,
    required this.phoneNumber,
    required this.username,
    this.avatarUrl,
    this.status,
    this.signature,
  });

  factory User.fromJson(Map<String, dynamic> json) {
    return User(
      id: json['id'] ?? json['user_id'],
      phoneNumber: json['phone_number'] ?? '',
      username: json['username'] ?? '',
      avatarUrl: json['avatar_url'],
      status: json['status'],
      signature: json['signature'],
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'phone_number': phoneNumber,
      'username': username,
      'avatar_url': avatarUrl,
      'status': status,
      'signature': signature,
    };
  }

  User copyWith({
    int? id,
    String? phoneNumber,
    String? username,
    String? avatarUrl,
    String? status,
    String? signature,
  }) {
    return User(
      id: id ?? this.id,
      phoneNumber: phoneNumber ?? this.phoneNumber,
      username: username ?? this.username,
      avatarUrl: avatarUrl ?? this.avatarUrl,
      status: status ?? this.status,
      signature: signature ?? this.signature,
    );
  }
}
