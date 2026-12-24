// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

/// 去掉 JPEG 里的拍摄信息（定位、时间、机型、缩略图、注释等），画面数据原样保留。
///
/// 安卓上 image_picker 缩放时会把原图的 EXIF 连同定位抄过来，画面也没有转正，
/// 所以方向要留下：重新写一个只有方向的 EXIF。不是完整的 JPEG 时抛
/// [FormatException]，不能原样发出去。
Uint8List stripPhotoMetadata(Uint8List source) {
  Never bad() => throw const FormatException('Not a complete JPEG');
  if (source.length < 4 || source[0] != 0xFF || source[1] != 0xD8) bad();
  final body = BytesBuilder(copy: false);
  var orientation = 1;
  var i = 2;
  while (true) {
    if (i + 1 >= source.length || source[i] != 0xFF) bad();
    final marker = source[i + 1];
    if (marker == 0xFF) {
      i++; // 填充字节
      continue;
    }
    if (marker == 0xD9) break; // 结束标记之后可能还附着别的图片，不要
    if (i + 3 >= source.length) bad();
    final length = source[i + 2] << 8 | source[i + 3];
    final end = i + 2 + length;
    if (length < 2 || end > source.length) bad();
    final data = Uint8List.sublistView(source, i + 4, end);
    if (marker == 0xE1) orientation = _orientationOf(data) ?? orientation;
    if (_keeps(marker, data)) {
      body.add(Uint8List.sublistView(source, i, end));
    }
    i = end;
    if (marker != 0xDA) continue;
    // 画面数据：到下一个真正的标记为止（FF00 是转义，FFD0–FFD7 是重启标记）
    final start = i;
    while (true) {
      if (i + 1 >= source.length) bad();
      final next = source[i + 1];
      if (source[i] == 0xFF &&
          next != 0 &&
          next != 0xFF &&
          !(next >= 0xD0 && next <= 0xD7)) {
        break;
      }
      i++;
    }
    body.add(Uint8List.sublistView(source, start, i));
  }
  return (BytesBuilder(copy: false)
        ..add(const [0xFF, 0xD8])
        ..add(orientation == 1 ? const [] : _orientationSegment(orientation))
        ..add(body.takeBytes())
        ..add(const [0xFF, 0xD9]))
      .takeBytes();
}

/// 应用数据段只留影响颜色的：JFIF、ICC 色彩配置、Adobe。注释不留。
bool _keeps(int marker, Uint8List data) => switch (marker) {
      0xE0 => _startsWith(data, 'JFIF'),
      0xE2 => _startsWith(data, 'ICC_PROFILE'),
      0xEE => _startsWith(data, 'Adobe'),
      0xFE => false,
      _ => marker < 0xE0 || marker > 0xEF,
    };

bool _startsWith(Uint8List data, String text) {
  if (data.length < text.length) return false;
  for (var i = 0; i < text.length; i++) {
    if (data[i] != text.codeUnitAt(i)) return false;
  }
  return true;
}

/// JPEG 的 EXIF 段里的方向（1–8），没有或读不懂时为 null。
int? _orientationOf(Uint8List data) => _startsWith(data, 'Exif') &&
        data.length > 6
    ? _tiffOrientation(Uint8List.sublistView(data, 6))
    : null;

int? _tiffOrientation(Uint8List data) {
  if (data.length < 8) return null;
  final tiff = ByteData.sublistView(data);
  final Endian endian;
  switch (tiff.getUint16(0)) {
    case 0x4949:
      endian = Endian.little;
    case 0x4D4D:
      endian = Endian.big;
    default:
      return null;
  }
  final ifd = tiff.getUint32(4, endian);
  if (ifd + 2 > tiff.lengthInBytes) return null;
  final count = tiff.getUint16(ifd, endian);
  for (var n = 0; n < count; n++) {
    final entry = ifd + 2 + n * 12;
    if (entry + 12 > tiff.lengthInBytes) return null;
    if (tiff.getUint16(entry, endian) != 0x0112) continue;
    final value = tiff.getUint16(entry + 8, endian);
    return value >= 1 && value <= 8 ? value : null;
  }
  return null;
}

/// 只有方向一项的 EXIF 正文，26 字节。
List<int> _orientationTiff(int orientation) => [
      0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08, // 大端，IFD0 在 8
      0x00, 0x01, // 一项
      0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01, 0x00, orientation, 0, 0,
      0x00, 0x00, 0x00, 0x00, // 没有下一个 IFD
    ];

List<int> _orientationSegment(int orientation) => [
      0xFF, 0xE1, 0x00, 0x22, // 段长 34
      0x45, 0x78, 0x69, 0x66, 0x00, 0x00, // Exif
      ..._orientationTiff(orientation),
    ];

/// 去掉图片里的定位、机型、时间等，画面、动画和方向不变。按内容认格式，不看后缀。
/// 不认识的格式返回 null，认识但不完整的抛 [FormatException]：都不能原样发出去。
({Uint8List bytes, String extension})? stripImageMetadata(Uint8List source) {
  if (source.length > 2 && source[0] == 0xFF && source[1] == 0xD8) {
    return (bytes: stripPhotoMetadata(source), extension: '.jpg');
  }
  if (_startsWith(source, '\x89PNG\r\n\x1a\n')) {
    return (bytes: _stripPng(source), extension: '.png');
  }
  if (_startsWith(source, 'GIF87a') || _startsWith(source, 'GIF89a')) {
    return (bytes: _stripGif(source), extension: '.gif');
  }
  if (source.length > 12 &&
      _startsWith(source, 'RIFF') &&
      _startsWith(Uint8List.sublistView(source, 8), 'WEBP')) {
    return (bytes: _stripWebp(source), extension: '.webp');
  }
  return null;
}

/// 只留画面、颜色和动画需要的块；文字、时间、EXIF 和不认识的都不要。
const _pngChunks = {
  'IHDR', 'PLTE', 'IDAT', 'tRNS', 'cHRM', 'gAMA', 'iCCP', 'sBIT', 'sRGB', //
  'cICP', 'bKGD', 'pHYs', 'acTL', 'fcTL', 'fdAT',
};

Uint8List _stripPng(Uint8List source) {
  Never bad() => throw const FormatException('Not a complete PNG');
  final view = ByteData.sublistView(source);
  final out = BytesBuilder(copy: false)..add(Uint8List.sublistView(source, 0, 8));
  final body = BytesBuilder(copy: false);
  int? orientation;
  var i = 8;
  while (true) {
    if (i + 12 > source.length) bad();
    final end = i + 12 + view.getUint32(i);
    if (end > source.length) bad();
    final type = String.fromCharCodes(source, i + 4, i + 8);
    final chunk = Uint8List.sublistView(source, i, end);
    if (type == 'eXIf') {
      orientation =
          _tiffOrientation(Uint8List.sublistView(source, i + 8, end - 4));
    }
    if (type == 'IHDR') {
      out.add(chunk);
    } else if (_pngChunks.contains(type)) {
      body.add(chunk);
    }
    i = end;
    if (type != 'IEND') continue;
    if ((orientation ?? 1) != 1) out.add(_pngExif(orientation!));
    out
      ..add(body.takeBytes())
      ..add(chunk);
    return out.takeBytes();
  }
}

Uint8List _pngExif(int orientation) {
  final typed = [...'eXIf'.codeUnits, ..._orientationTiff(orientation)];
  var crc = 0xFFFFFFFF;
  for (final byte in typed) {
    crc ^= byte;
    for (var k = 0; k < 8; k++) {
      crc = crc.isOdd ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
    }
  }
  final chunk = Uint8List(typed.length + 8)..setAll(4, typed);
  ByteData.sublistView(chunk)
    ..setUint32(0, typed.length - 4)
    ..setUint32(typed.length + 4, crc ^ 0xFFFFFFFF);
  return chunk;
}

/// 注释和应用扩展（XMP 等）不要，只留动画循环次数。
Uint8List _stripGif(Uint8List source) {
  Never bad() => throw const FormatException('Not a complete GIF');
  int tableEnd(int start, int flags) =>
      start + (flags & 0x80 == 0 ? 0 : 3 << ((flags & 7) + 1));
  if (source.length < 13) bad();
  var i = tableEnd(13, source[10]);
  if (i > source.length) bad();
  final out = BytesBuilder(copy: false)..add(Uint8List.sublistView(source, 0, i));
  int skipSubBlocks(int at) {
    while (true) {
      if (at >= source.length) bad();
      final size = source[at];
      at += size + 1;
      if (size == 0) return at;
    }
  }

  while (true) {
    if (i >= source.length) bad();
    final start = i;
    switch (source[i]) {
      case 0x3B:
        return (out..addByte(0x3B)).takeBytes();
      case 0x2C:
        if (i + 10 >= source.length) bad();
        i = skipSubBlocks(tableEnd(i + 10, source[i + 9]) + 1);
      case 0x21:
        if (i + 2 >= source.length) bad();
        i = skipSubBlocks(i + 2);
        final label = source[start + 1];
        final data = Uint8List.sublistView(source, start + 3, i);
        if (label != 0xF9 &&
            !(label == 0xFF &&
                (_startsWith(data, 'NETSCAPE2.0') ||
                    _startsWith(data, 'ANIMEXTS1.0')))) {
          continue;
        }
      default:
        bad();
    }
    out.add(Uint8List.sublistView(source, start, i));
  }
}

const _webpChunks = {'VP8X', 'VP8 ', 'VP8L', 'ALPH', 'ANIM', 'ANMF', 'ICCP'};

Uint8List _stripWebp(Uint8List source) {
  Never bad() => throw const FormatException('Not a complete WebP');
  final riffEnd = 8 + ByteData.sublistView(source).getUint32(4, Endian.little);
  if (riffEnd > source.length) bad();
  int? orientation;
  final body = BytesBuilder(copy: false);

  void add(String type, List<int> data) {
    body
      ..add(type.codeUnits)
      ..add((ByteData(4)..setUint32(0, data.length, Endian.little))
          .buffer
          .asUint8List())
      ..add(data);
    if (data.length.isOdd) body.addByte(0);
  }

  /// 依次交出 [from] 到 [end] 之间的块。
  void walk(int from, int end, void Function(String, Uint8List) visit) {
    var i = from;
    while (i < end) {
      if (i + 8 > end) bad();
      final size = ByteData.sublistView(source).getUint32(i + 4, Endian.little);
      if (i + 8 + size > end) bad();
      visit(String.fromCharCodes(source, i, i + 4),
          Uint8List.sublistView(source, i + 8, i + 8 + size));
      i += 8 + size + (size & 1);
    }
  }

  walk(12, riffEnd, (type, data) {
    if (type != 'EXIF') return;
    orientation = _orientationOf(data) ?? _tiffOrientation(data);
  });
  final rotated = (orientation ?? 1) != 1;
  var frames = 0;
  walk(12, riffEnd, (type, data) {
    if (!_webpChunks.contains(type)) return;
    if (type == 'VP8X') {
      if (data.length < 10) bad();
      // 标志位：0x08 有 EXIF，0x04 有 XMP
      data = Uint8List.fromList(data);
      data[0] = data[0] & ~0x0C | (rotated ? 0x08 : 0);
    }
    if (type == 'ANMF') {
      // 每一帧里也可以夹带别的块
      if (data.length < 16) bad();
      final offset = data.offsetInBytes - source.offsetInBytes;
      final frame = BytesBuilder()..add(Uint8List.sublistView(data, 0, 16));
      walk(offset + 16, offset + data.length, (inner, payload) {
        if (!_webpChunks.contains(inner)) return;
        frame
          ..add(inner.codeUnits)
          ..add((ByteData(4)..setUint32(0, payload.length, Endian.little))
              .buffer
              .asUint8List())
          ..add(payload);
        if (payload.length.isOdd) frame.addByte(0);
      });
      data = frame.takeBytes();
    }
    if (type != 'ICCP' && type != 'VP8X') frames++;
    add(type, data);
  });
  if (frames == 0) bad();
  if (rotated) add('EXIF', _orientationTiff(orientation!));
  final chunks = body.takeBytes();
  return (BytesBuilder(copy: false)
        ..add('RIFF'.codeUnits)
        ..add((ByteData(4)..setUint32(0, chunks.length + 4, Endian.little))
            .buffer
            .asUint8List())
        ..add('WEBP'.codeUnits)
        ..add(chunks))
      .takeBytes();
}

/// 是不是两帧以上的 GIF 或动图 WebP。
bool isAnimatedImage(Uint8List source) {
  if (_startsWith(source, 'RIFF')) {
    return source.length > 20 &&
        _startsWith(Uint8List.sublistView(source, 12), 'VP8X') &&
        source[20] & 0x02 != 0;
  }
  if (!_startsWith(source, 'GIF')) return false;
  // 每一帧前面都有图形控制扩展：21 F9 04 …… 00
  var frames = 0;
  for (var i = 13; i + 7 < source.length; i++) {
    if (source[i] == 0x21 &&
        source[i + 1] == 0xF9 &&
        source[i + 2] == 4 &&
        source[i + 7] == 0 &&
        ++frames > 1) {
      return true;
    }
  }
  return false;
}
