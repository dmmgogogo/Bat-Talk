// just_audio 的 StreamAudioSource 自 0.6.6 起一直标 @experimental（0.10.6 仍是），
// 但签名多年未变，内存合成 WAV 正是其官方用例；刻意保留，依赖版本由 pubspec.lock 锁定。
// ignore_for_file: experimental_member_use
import 'dart:math';
import 'dart:typed_data';
import 'package:just_audio/just_audio.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';

/// 铃声服务 - 来电铃声 & 回铃音
///
/// - 来电铃声 (ringtone): 接收方来电时播放
/// - 回铃音 (ringback): 发起方等待对方接听时播放
class RingtoneService {
  static final RingtoneService _instance = RingtoneService._internal();
  factory RingtoneService() => _instance;
  RingtoneService._internal();

  final Logger _logger = createLogger();

  AudioPlayer? _ringtonePlayer;
  AudioPlayer? _ringbackPlayer;

  // ============= 来电铃声（接收方） =============

  Future<void> playRingtone() async {
    try {
      // 先停掉旧的
      await _forceStopPlayer(_ringtonePlayer);

      final player = AudioPlayer();
      _ringtonePlayer = player;

      final wavBytes = _generateToneWav(
        freq1: 440.0,
        freq2: 480.0,
        amplitude: 0.4,
        ringDuration: 0.8,
        silenceDuration: 0.4,
        cycles: 2,
      );

      await player.setAudioSource(WavAudioSource(wavBytes));
      await player.setLoopMode(LoopMode.one);
      await player.setVolume(0.85);
      await player.play();

      _logger.i('来电铃声开始播放');
    } catch (e) {
      _logger.e('播放来电铃声失败', error: e);
    }
  }

  Future<void> stopRingtone() async {
    final player = _ringtonePlayer;
    _ringtonePlayer = null;
    await _forceStopPlayer(player);
  }

  // ============= 回铃音（发起方） =============

  Future<void> playRingback() async {
    try {
      await _forceStopPlayer(_ringbackPlayer);

      final player = AudioPlayer();
      _ringbackPlayer = player;

      final wavBytes = _generateToneWav(
        freq1: 440.0,
        freq2: 0,
        amplitude: 0.25,
        ringDuration: 1.0,
        silenceDuration: 2.0,
        cycles: 2,
      );

      await player.setAudioSource(WavAudioSource(wavBytes));
      await player.setLoopMode(LoopMode.one);
      await player.setVolume(0.6);
      await player.play();

      _logger.i('回铃音开始播放');
    } catch (e) {
      _logger.e('播放回铃音失败', error: e);
    }
  }

  Future<void> stopRingback() async {
    final player = _ringbackPlayer;
    _ringbackPlayer = null;
    await _forceStopPlayer(player);
  }

  // ============= 全部停止 =============

  Future<void> stopAll() async {
    // 取引用后立即置空，避免竞态
    final rp = _ringtonePlayer;
    final bp = _ringbackPlayer;
    _ringtonePlayer = null;
    _ringbackPlayer = null;
    await _forceStopPlayer(rp);
    await _forceStopPlayer(bp);
  }

  /// 强制停止并释放一个播放器（不依赖任何标志位）
  Future<void> _forceStopPlayer(AudioPlayer? player) async {
    if (player == null) return;
    try {
      await player.stop();
      await player.dispose();
    } catch (_) {
      // 忽略 dispose 错误
    }
  }

  void dispose() {
    stopAll();
  }

  // ============= WAV 生成 =============

  static Uint8List _generateToneWav({
    required double freq1,
    double freq2 = 0,
    double amplitude = 0.35,
    double ringDuration = 0.8,
    double silenceDuration = 0.4,
    int cycles = 2,
  }) {
    const sampleRate = 22050;
    const bitsPerSample = 16;
    const numChannels = 1;

    final cycleDuration = ringDuration + silenceDuration;
    final totalDuration = cycleDuration * cycles;
    final totalSamples = (sampleRate * totalDuration).toInt();
    final ringSamples = (sampleRate * ringDuration).toInt();
    final silenceSamples = (sampleRate * silenceDuration).toInt();
    final cycleSamples = ringSamples + silenceSamples;

    final pcmData = Int16List(totalSamples);

    for (int i = 0; i < totalSamples; i++) {
      final posInCycle = i % cycleSamples;
      if (posInCycle < ringSamples) {
        final t = i / sampleRate;
        double sample = sin(2 * pi * freq1 * t);
        if (freq2 > 0) {
          sample = (sample + sin(2 * pi * freq2 * t)) * 0.5;
        }
        sample *= amplitude;

        double envelope = 1.0;
        const fadeSamples = 300;
        if (posInCycle < fadeSamples) {
          envelope = posInCycle / fadeSamples;
        } else if (posInCycle > ringSamples - fadeSamples) {
          envelope = (ringSamples - posInCycle) / fadeSamples;
        }

        pcmData[i] = (sample * envelope * 32767).toInt().clamp(-32768, 32767);
      } else {
        pcmData[i] = 0;
      }
    }

    return _buildWav(pcmData, sampleRate, numChannels, bitsPerSample);
  }

  static Uint8List _buildWav(
    Int16List pcmData,
    int sampleRate,
    int numChannels,
    int bitsPerSample,
  ) {
    final dataSize = pcmData.length * numChannels * (bitsPerSample ~/ 8);
    final fileSize = 44 + dataSize;
    final wav = ByteData(fileSize);

    // RIFF header
    wav.setUint8(0, 0x52); wav.setUint8(1, 0x49);
    wav.setUint8(2, 0x46); wav.setUint8(3, 0x46);
    wav.setUint32(4, fileSize - 8, Endian.little);
    wav.setUint8(8, 0x57); wav.setUint8(9, 0x41);
    wav.setUint8(10, 0x56); wav.setUint8(11, 0x45);

    // fmt chunk
    wav.setUint8(12, 0x66); wav.setUint8(13, 0x6D);
    wav.setUint8(14, 0x74); wav.setUint8(15, 0x20);
    wav.setUint32(16, 16, Endian.little);
    wav.setUint16(20, 1, Endian.little);
    wav.setUint16(22, numChannels, Endian.little);
    wav.setUint32(24, sampleRate, Endian.little);
    wav.setUint32(28, sampleRate * numChannels * (bitsPerSample ~/ 8), Endian.little);
    wav.setUint16(32, numChannels * (bitsPerSample ~/ 8), Endian.little);
    wav.setUint16(34, bitsPerSample, Endian.little);

    // data chunk
    wav.setUint8(36, 0x64); wav.setUint8(37, 0x61);
    wav.setUint8(38, 0x74); wav.setUint8(39, 0x61);
    wav.setUint32(40, dataSize, Endian.little);

    for (int i = 0; i < pcmData.length; i++) {
      wav.setInt16(44 + i * 2, pcmData[i], Endian.little);
    }

    return wav.buffer.asUint8List();
  }
}

/// 自定义 AudioSource：从内存 WAV bytes 播放
class WavAudioSource extends StreamAudioSource {
  final Uint8List _wavBytes;

  WavAudioSource(this._wavBytes);

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    start ??= 0;
    end ??= _wavBytes.length;

    return StreamAudioResponse(
      sourceLength: _wavBytes.length,
      contentLength: end - start,
      offset: start,
      stream: Stream.value(_wavBytes.sublist(start, end)),
      contentType: 'audio/wav',
    );
  }
}
