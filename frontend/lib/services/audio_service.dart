import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:just_audio/just_audio.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'file_crypto_service.dart';

/// 语音录制和播放服务
class AudioService {
  final Logger _logger = createLogger();
  static final AudioService _instance = AudioService._internal();
  factory AudioService() => _instance;
  AudioService._internal();

  // 录音器
  final AudioRecorder _recorder = AudioRecorder();

  // 播放器
  final AudioPlayer _player = AudioPlayer();

  // 录音状态
  bool _isRecording = false;
  Timer? _durationTimer;
  int _recordDuration = 0; // 秒

  // 播放状态
  String? _currentPlayingUrl;

  // 流控制器
  final _recordDurationController = StreamController<int>.broadcast();
  final _playStateController =
      StreamController<AudioPlayState>.broadcast();

  /// 录音时长流（秒）
  Stream<int> get recordDurationStream => _recordDurationController.stream;

  /// 播放状态流
  Stream<AudioPlayState> get playStateStream => _playStateController.stream;

  /// 是否正在录音
  bool get isRecording => _isRecording;

  /// 当前录音时长（秒）
  int get recordDuration => _recordDuration;

  /// 当前播放的 URL
  String? get currentPlayingUrl => _currentPlayingUrl;

  /// 开始录音
  Future<bool> startRecording() async {
    try {
      // 检查权限
      if (!await _recorder.hasPermission()) {
        _logger.w('没有麦克风权限');
        return false;
      }

      // Web 端使用 WAV（所有平台都能播放），移动端使用 AAC/M4A
      // 注意: Web 的 opus/webm 格式在 iOS 上无法播放，所以改用 WAV
      String path;
      RecordConfig config;

      if (kIsWeb) {
        path = 'voice_message.wav';
        config = const RecordConfig(
          encoder: AudioEncoder.wav,
          bitRate: 128000,
          sampleRate: 16000, // 16kHz 足够语音，60秒约 1.9MB
          numChannels: 1,
        );
      } else {
        final dir = await getTemporaryDirectory();
        final timestamp = DateTime.now().millisecondsSinceEpoch;
        path = '${dir.path}/voice_$timestamp.m4a';
        config = const RecordConfig(
          encoder: AudioEncoder.aacLc,
          bitRate: 128000,
          sampleRate: 44100,
          numChannels: 1,
        );
      }

      // 开始录音
      await _recorder.start(config, path: path);

      _isRecording = true;
      _recordDuration = 0;

      // 启动计时器
      _durationTimer?.cancel();
      _durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        _recordDuration++;
        _recordDurationController.add(_recordDuration);
      });

      _logger.i('开始录音: $path');
      return true;
    } catch (e) {
      _logger.e('开始录音失败', error: e);
      return false;
    }
  }

  /// 停止录音并返回文件路径和时长
  Future<VoiceRecordResult?> stopRecording() async {
    if (!_isRecording) return null;

    try {
      _durationTimer?.cancel();
      _isRecording = false;

      final path = await _recorder.stop();
      if (path == null) return null;

      final duration = _recordDuration;

      // 至少 1 秒才算有效
      if (duration < 1) {
        _logger.w('录音时间太短，已忽略');
        // 删除文件
        if (!kIsWeb) {
          try {
            await File(path).delete();
          } catch (_) {}
        }
        return null;
      }

      _logger.i('录音完成: $path, 时长: ${duration}s');
      return VoiceRecordResult(path: path, duration: duration);
    } catch (e) {
      _logger.e('停止录音失败', error: e);
      _isRecording = false;
      return null;
    }
  }

  /// 取消录音
  Future<void> cancelRecording() async {
    if (!_isRecording) return;

    try {
      _durationTimer?.cancel();
      _isRecording = false;
      _recordDuration = 0;

      final path = await _recorder.stop();

      // 删除录音文件
      if (path != null && !kIsWeb) {
        try {
          await File(path).delete();
        } catch (_) {}
      }

      _logger.i('录音已取消');
    } catch (e) {
      _logger.e('取消录音失败', error: e);
      _isRecording = false;
    }
  }

  /// 播放语音消息
  Future<void> playVoice(String url) async {
    try {
      // 如果正在播放同一个，则暂停
      if (_currentPlayingUrl == url && _player.playing) {
        await _player.pause();
        _playStateController.add(AudioPlayState(url: url, isPlaying: false));
        return;
      }

      // 如果正在播放其他的，先停止
      if (_player.playing) {
        await _player.stop();
        if (_currentPlayingUrl != null) {
          _playStateController.add(
            AudioPlayState(url: _currentPlayingUrl!, isPlaying: false),
          );
        }
      }

      _currentPlayingUrl = url;
      _playStateController.add(AudioPlayState(url: url, isPlaying: true));

      await _player.setUrl(url);
      _player.play();

      // 监听播放完成
      _player.playerStateStream.listen((state) {
        if (state.processingState == ProcessingState.completed) {
          _currentPlayingUrl = null;
          _playStateController.add(
            AudioPlayState(url: url, isPlaying: false),
          );
        }
      });
    } catch (e) {
      _logger.e('播放语音失败', error: e);
      _currentPlayingUrl = null;
      _playStateController.add(AudioPlayState(url: url, isPlaying: false));
    }
  }

  /// 播放加密语音消息（下载 → 解密 → 播放）
  ///
  /// [url] 加密文件的完整 URL
  /// [fileKey] AES 密钥 (base64)
  /// [fileIv] AES IV (base64)
  /// [originalUrl] 用于识别播放状态的原始 URL key
  Future<void> playEncryptedVoice(String url, String fileKey, String fileIv, String originalUrl) async {
    try {
      // 如果正在播放同一个，则暂停
      if (_currentPlayingUrl == originalUrl && _player.playing) {
        await _player.pause();
        _playStateController.add(AudioPlayState(url: originalUrl, isPlaying: false));
        return;
      }

      // 如果正在播放其他的，先停止
      if (_player.playing) {
        await _player.stop();
        if (_currentPlayingUrl != null) {
          _playStateController.add(
            AudioPlayState(url: _currentPlayingUrl!, isPlaying: false),
          );
        }
      }

      _currentPlayingUrl = originalUrl;
      _playStateController.add(AudioPlayState(url: originalUrl, isPlaying: true));

      // 检查是否已有解密的缓存文件
      String playPath;
      if (!kIsWeb) {
        final dir = await getTemporaryDirectory();
        final cacheKey = originalUrl.hashCode.toRadixString(16);
        // 从 URL 提取扩展名（iOS AVPlayer 需要正确扩展名才能识别格式）
        final urlPath = Uri.tryParse(url)?.path ?? url;
        final ext = urlPath.contains('.') ? urlPath.substring(urlPath.lastIndexOf('.')) : '.m4a';
        final cacheFile = File('${dir.path}/dec_voice_$cacheKey$ext');
        if (await cacheFile.exists()) {
          playPath = cacheFile.path;
        } else {
          // 下载加密文件
          _logger.i('下载加密语音: $url');
          final response = await Dio().get<List<int>>(
            url,
            options: Options(responseType: ResponseType.bytes),
          );
          // 解密
          final crypto = FileCryptoService();
          final decrypted = crypto.decryptBytes(
            Uint8List.fromList(response.data!),
            fileKey,
            fileIv,
          );
          // 缓存到临时文件
          await cacheFile.writeAsBytes(decrypted);
          playPath = cacheFile.path;
        }
        await _player.setFilePath(playPath);
      } else {
        // Web 端：下载 → 解密 → 用 data URI 播放
        _logger.i('Web 下载加密语音: $url');
        final response = await Dio().get<List<int>>(
          url,
          options: Options(responseType: ResponseType.bytes),
        );
        final crypto = FileCryptoService();
        final decrypted = crypto.decryptBytes(
          Uint8List.fromList(response.data!),
          fileKey,
          fileIv,
        );
        // 使用 StreamAudioSource
        await _player.setAudioSource(_BytesAudioSource(decrypted));
      }

      _player.play();

      // 监听播放完成
      _player.playerStateStream.listen((state) {
        if (state.processingState == ProcessingState.completed) {
          _currentPlayingUrl = null;
          _playStateController.add(
            AudioPlayState(url: originalUrl, isPlaying: false),
          );
        }
      });
    } catch (e) {
      _logger.e('播放加密语音失败', error: e);
      _currentPlayingUrl = null;
      _playStateController.add(AudioPlayState(url: originalUrl, isPlaying: false));
    }
  }

  /// 停止播放
  Future<void> stopPlaying() async {
    if (_player.playing) {
      await _player.stop();
      if (_currentPlayingUrl != null) {
        _playStateController.add(
          AudioPlayState(url: _currentPlayingUrl!, isPlaying: false),
        );
        _currentPlayingUrl = null;
      }
    }
  }

  /// 释放资源
  void dispose() {
    _durationTimer?.cancel();
    _recorder.dispose();
    _player.dispose();
    _recordDurationController.close();
    _playStateController.close();
  }
}

/// 录音结果
class VoiceRecordResult {
  final String path;
  final int duration; // 秒

  VoiceRecordResult({required this.path, required this.duration});
}

/// 播放状态
class AudioPlayState {
  final String url;
  final bool isPlaying;

  AudioPlayState({required this.url, required this.isPlaying});
}

/// 从内存字节播放的 AudioSource（Web 端用）
class _BytesAudioSource extends StreamAudioSource {
  final Uint8List _bytes;

  _BytesAudioSource(this._bytes);

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    start ??= 0;
    end ??= _bytes.length;
    return StreamAudioResponse(
      sourceLength: _bytes.length,
      contentLength: end - start,
      offset: start,
      stream: Stream.value(_bytes.sublist(start, end)),
      contentType: 'audio/wav',
    );
  }
}
