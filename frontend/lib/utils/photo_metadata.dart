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

/// EXIF 里的方向（1–8），没有或读不懂时为 null。
int? _orientationOf(Uint8List data) {
  if (!_startsWith(data, 'Exif') || data.length < 14) return null;
  final tiff = ByteData.sublistView(data, 6);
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

List<int> _orientationSegment(int orientation) => [
      0xFF, 0xE1, 0x00, 0x22, // 段长 34
      0x45, 0x78, 0x69, 0x66, 0x00, 0x00, // Exif
      0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08, // 大端，IFD0 在 8
      0x00, 0x01, // 一项
      0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01, 0x00, orientation, 0, 0,
      0x00, 0x00, 0x00, 0x00, // 没有下一个 IFD
    ];
