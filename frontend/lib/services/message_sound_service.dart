import 'dart:math';
import 'dart:typed_data';
import 'package:just_audio/just_audio.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';

/// 消息音效：发送/接收时的短提示音
class MessageSoundService {
  static final MessageSoundService _instance = MessageSoundService._internal();
  factory MessageSoundService() => _instance;
  MessageSoundService._internal();

  final Logger _logger = createLogger();
  AudioPlayer? _player;

  /// 发送消息成功时播放（双音：880Hz + 1320Hz，类似微信发送音效）
  void playSendSound() {
    _playDualTone(
      freq1: 880,
      freq2: 1320,
      toneDurationSeconds: 0.06,
      gapSeconds: 0.02,
      amplitude: 0.22,
    );
  }

  /// 发送语音消息成功时播放（使用 whoosh 资源音效）
  void playSendVoiceSound() {
    _playAsset('assets/sounds/dragon-studio-clean-whoosh-382726.mp3');
  }

  /// 播放资源文件中的音频
  void _playAsset(String assetPath) {
    try {
      _player?.stop();
      _player?.dispose();
      _player = null;

      final player = AudioPlayer();
      _player = player;

      player.setAudioSource(AudioSource.asset(assetPath)).then((_) async {
        await player.setVolume(0.8);
        await player.play();
      }).catchError((e) {
        _logger.w('消息音效播放失败: $e');
        if (_player == player) _player = null;
      });

      player.playerStateStream.listen((state) {
        if (state.processingState == ProcessingState.completed) {
          player.dispose();
          if (_player == player) _player = null;
        }
      });
    } catch (e) {
      _logger.w('消息音效播放失败: $e');
    }
  }

  /// 收到新消息时播放
  void playReceiveSound() {
    _playTone(
      freq: 660,
      durationSeconds: 0.1,
      amplitude: 0.22,
    );
  }

  void _playDualTone({
    required double freq1,
    required double freq2,
    required double toneDurationSeconds,
    double gapSeconds = 0.02,
    double amplitude = 0.22,
  }) {
    try {
      _player?.stop();
      _player?.dispose();
      _player = null;

      final wavBytes = _generateDualToneWav(
        freq1: freq1,
        freq2: freq2,
        toneDurationSeconds: toneDurationSeconds,
        gapSeconds: gapSeconds,
        amplitude: amplitude,
      );

      final player = AudioPlayer();
      _player = player;

      player.setAudioSource(_WavAudioSource(wavBytes)).then((_) async {
        await player.setVolume(0.8);
        await player.play();
      }).catchError((e) {
        _logger.w('消息音效播放失败: $e');
        if (_player == player) _player = null;
      });

      player.playerStateStream.listen((state) {
        if (state.processingState == ProcessingState.completed) {
          player.dispose();
          if (_player == player) _player = null;
        }
      });
    } catch (e) {
      _logger.w('消息音效播放失败: $e');
    }
  }

  void _playTone({
    required double freq,
    required double durationSeconds,
    double amplitude = 0.25,
  }) {
    try {
      _player?.stop();
      _player?.dispose();
      _player = null;

      final wavBytes = _generateBeepWav(
        freq: freq,
        durationSeconds: durationSeconds,
        amplitude: amplitude,
      );

      final player = AudioPlayer();
      _player = player;

      player.setAudioSource(_WavAudioSource(wavBytes)).then((_) async {
        await player.setVolume(0.8);
        await player.play();
      }).catchError((e) {
        _logger.w('消息音效播放失败: $e');
        if (_player == player) _player = null;
      });

      player.playerStateStream.listen((state) {
        if (state.processingState == ProcessingState.completed) {
          player.dispose();
          if (_player == player) _player = null;
        }
      });
    } catch (e) {
      _logger.w('消息音效播放失败: $e');
    }
  }

  /// 双音 WAV：先 freq1 一声，短暂间隔，再 freq2 一声（类似微信发送音效）
  static Uint8List _generateDualToneWav({
    required double freq1,
    required double freq2,
    required double toneDurationSeconds,
    double gapSeconds = 0.02,
    double amplitude = 0.22,
  }) {
    const sampleRate = 22050;
    const bitsPerSample = 16;
    const numChannels = 1;

    final toneSamples = (sampleRate * toneDurationSeconds).toInt();
    final gapSamples = (sampleRate * gapSeconds).toInt();
    final totalSamples = toneSamples * 2 + gapSamples;
    final pcmData = Int16List(totalSamples);

    const fadeSamples = 80;

    for (int i = 0; i < totalSamples; i++) {
      double sample = 0;
      if (i < toneSamples) {
        final t = i / sampleRate;
        sample = sin(2 * pi * freq1 * t) * amplitude;
        double envelope = 1.0;
        if (i < fadeSamples) envelope = i / fadeSamples;
        else if (i > toneSamples - fadeSamples) envelope = (toneSamples - i) / fadeSamples;
        sample *= envelope;
      } else if (i < toneSamples + gapSamples) {
        sample = 0;
      } else {
        final j = i - toneSamples - gapSamples;
        final t = j / sampleRate;
        sample = sin(2 * pi * freq2 * t) * amplitude;
        double envelope = 1.0;
        if (j < fadeSamples) envelope = j / fadeSamples;
        else if (j > toneSamples - fadeSamples) envelope = (toneSamples - j) / fadeSamples;
        sample *= envelope;
      }
      pcmData[i] = (sample * 32767).toInt().clamp(-32768, 32767);
    }

    return _buildWav(pcmData, sampleRate, numChannels, bitsPerSample);
  }

  static Uint8List _generateBeepWav({
    required double freq,
    required double durationSeconds,
    double amplitude = 0.25,
  }) {
    const sampleRate = 22050;
    const bitsPerSample = 16;
    const numChannels = 1;

    final totalSamples = (sampleRate * durationSeconds).toInt();
    final pcmData = Int16List(totalSamples);

    for (int i = 0; i < totalSamples; i++) {
      final t = i / sampleRate;
      double sample = sin(2 * pi * freq * t) * amplitude;
      const fadeSamples = 200;
      double envelope = 1.0;
      if (i < fadeSamples) {
        envelope = i / fadeSamples;
      } else if (i > totalSamples - fadeSamples) {
        envelope = (totalSamples - i) / fadeSamples;
      }
      pcmData[i] = (sample * envelope * 32767).toInt().clamp(-32768, 32767);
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

    wav.setUint8(0, 0x52);
    wav.setUint8(1, 0x49);
    wav.setUint8(2, 0x46);
    wav.setUint8(3, 0x46);
    wav.setUint32(4, fileSize - 8, Endian.little);
    wav.setUint8(8, 0x57);
    wav.setUint8(9, 0x41);
    wav.setUint8(10, 0x56);
    wav.setUint8(11, 0x45);

    wav.setUint8(12, 0x66);
    wav.setUint8(13, 0x6D);
    wav.setUint8(14, 0x74);
    wav.setUint8(15, 0x20);
    wav.setUint32(16, 16, Endian.little);
    wav.setUint16(20, 1, Endian.little);
    wav.setUint16(22, numChannels, Endian.little);
    wav.setUint32(24, sampleRate, Endian.little);
    wav.setUint32(
        28, sampleRate * numChannels * (bitsPerSample ~/ 8), Endian.little);
    wav.setUint16(32, numChannels * (bitsPerSample ~/ 8), Endian.little);
    wav.setUint16(34, bitsPerSample, Endian.little);

    wav.setUint8(36, 0x64);
    wav.setUint8(37, 0x61);
    wav.setUint8(38, 0x74);
    wav.setUint8(39, 0x61);
    wav.setUint32(40, dataSize, Endian.little);

    for (int i = 0; i < pcmData.length; i++) {
      wav.setInt16(44 + i * 2, pcmData[i], Endian.little);
    }

    return wav.buffer.asUint8List();
  }
}

class _WavAudioSource extends StreamAudioSource {
  final Uint8List _wavBytes;

  _WavAudioSource(this._wavBytes);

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
