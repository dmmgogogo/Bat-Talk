// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 版本清单的签名工具，与客户端用同一段验签代码。
// 在 frontend/ 下运行：
//
//   dart run tool/release_sign.dart keygen <种子文件>            生成密钥，只打印公钥
//   dart run tool/release_sign.dart sign <种子文件> <清单文件>    生成 <清单文件>.sig
//   dart run tool/release_sign.dart verify <清单文件> [公钥]      按客户端的规则校验每个平台
//   dart run tool/release_sign.dart check-key <种子文件>         种子与 AppConfig 里的公钥是否配对
//
// 公钥不填时用 AppConfig.releaseManifestPublicKeys，任一把通过即可。任何情况下都不打印种子。
//
// 清单每个平台可以带可选字段 min_build（正整数）：本机构建号小于它的客户端必须升级，
// 弹窗关不掉。它不能大于同一平台 version 的构建号；任何一个平台写错，整份清单作废，
// sign 会拒绝并删掉签名。不强制时不要写这个字段（写 null 也算错）。
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/update/release_manifest.dart';
import 'package:cryptography/cryptography.dart';

const _usage = '用法: dart run tool/release_sign.dart '
    'keygen <种子文件> | sign <种子文件> <清单文件> | '
    'verify <清单文件> [公钥] | check-key <种子文件>';

Future<void> main(List<String> args) async {
  try {
    exitCode = await switch (args) {
      ['keygen', final seed] => _keygen(File(seed)),
      ['sign', final seed, final manifest] => _sign(File(seed), File(manifest)),
      ['verify', final manifest] =>
        _verify(File(manifest), AppConfig.releaseManifestPublicKeys),
      ['verify', final manifest, final key] => _verify(File(manifest), [key]),
      ['check-key', final seed] => _checkKey(File(seed)),
      _ => _fail(_usage, 64),
    };
  } on FileSystemException catch (e) {
    exitCode = await _fail('${e.message}: ${e.path}', 1);
  }
}

Future<int> _fail(String message, int code) async {
  stderr.writeln(message);
  return code;
}

Future<int> _keygen(File seedFile) async {
  final pair = await Ed25519().newKeyPair();
  await seedFile.create(exclusive: true); // 已存在就失败，绝不覆盖旧钥
  final chmod = await Process.run('chmod', ['600', seedFile.path]);
  if (chmod.exitCode != 0) {
    await seedFile.delete();
    return _fail('不能把种子文件设为仅本人可读', 1);
  }
  await seedFile
      .writeAsString('${base64Encode(await pair.extractPrivateKeyBytes())}\n');
  stdout.writeln(base64Encode((await pair.extractPublicKey()).bytes));
  return 0;
}

Future<int> _sign(File seedFile, File manifest) async {
  final pair = await _readKey(seedFile);
  if (pair == null) return _fail('种子文件不是 32 字节的 Base64', 1);
  final signature =
      await Ed25519().sign(await manifest.readAsBytes(), keyPair: pair);
  final signatureFile = File('${manifest.path}.sig');
  await signatureFile.writeAsString('${base64Encode(signature.bytes)}\n');
  // 用刚算出的公钥校验一遍，客户端不接受的清单不能发出去
  final code = await _verify(
      manifest, [base64Encode((await pair.extractPublicKey()).bytes)]);
  if (code != 0) await signatureFile.delete();
  return code;
}

/// 清单里有哪些平台就校验哪些，至少要有一个。
Future<int> _verify(File manifest, List<String> publicKeys) async {
  final bytes = await manifest.readAsBytes();
  final signature = await File('${manifest.path}.sig').readAsBytes();
  Object? platforms;
  try {
    final root = jsonDecode(utf8.decode(bytes));
    if (root is Map) platforms = root['platforms'];
  } on FormatException {
    return _fail('清单不是 UTF-8 的 JSON', 1);
  }
  if (platforms is! Map || platforms.isEmpty) {
    return _fail('清单里没有任何平台', 1);
  }
  for (final name in platforms.keys) {
    final platform = ReleasePlatform.values.asNameMap()[name];
    if (platform == null) return _fail('不认识的平台: $name', 1);
    try {
      final release = await verifyReleaseManifest(
        manifestBytes: bytes,
        signatureBytes: signature,
        platform: platform,
        publicKeys: publicKeys,
      );
      final minBuild = release.minBuild;
      stdout.writeln('$name ${release.version} 通过'
          '${minBuild == null ? '' : '，低于构建号 $minBuild 的强制升级'}');
    } on ReleaseManifestException catch (e) {
      return _fail('$name 不通过: ${e.reason}', 1);
    }
  }
  return 0;
}

Future<int> _checkKey(File seedFile) async {
  final pair = await _readKey(seedFile);
  final matches = pair != null &&
      AppConfig.releaseManifestPublicKeys
          .contains(base64Encode((await pair.extractPublicKey()).bytes));
  stdout.writeln(matches ? '一致' : '不一致');
  return matches ? 0 : 1;
}

Future<SimpleKeyPair?> _readKey(File seedFile) async {
  try {
    final seed = base64Decode((await seedFile.readAsString()).trim());
    return seed.length == 32 ? await Ed25519().newKeyPairFromSeed(seed) : null;
  } on FormatException {
    return null; // 异常信息里带有文件内容，不能打印
  }
}
