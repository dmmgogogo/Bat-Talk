// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:just_audio/just_audio.dart';
import 'package:logger/logger.dart';
import '../utils/attachment_name.dart';
import '../utils/attachment_payload.dart';
import '../utils/debug_log_buffer.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'attachment_service.dart';
import 'local_content_cleaner.dart';

/// 语音录制和播放服务
class AudioService {
  final Logger _logger = createLogger();
  static final AudioService _instance = AudioService._internal();
  factory AudioService() => _instance;
  AudioService._internal() {
    // 单例持久监听播放完成事件（仅订阅一次，避免每次播放都新增 listener 导致泄漏）
    _playerStateSub = _player.playerStateStream.listen((state) {
      if (state.processingState == ProcessingState.completed) {
        final finished = _currentPlayingUrl;
        _currentPlayingUrl = null;
        if (finished != null) {
          _playStateController.add(AudioPlayState(url: finished, isPlaying: false));
        }
      }
    });
  }

  // 录音器
  final AudioRecorder _recorder = AudioRecorder();

  // 播放器
  final AudioPlayer _player = AudioPlayer();

  // 录音状态
  bool _isRecording = false;

  /// 录音器从启动到停下的整个过程。不创建 [AudioService] 也能看。
  static bool get microphoneInUse => _microphoneInUse;
  static bool _microphoneInUse = false;

  /// 录音器启动途中被 [interruptRecording] 打断。
  bool _startInterrupted = false;
  Timer? _durationTimer;
  int _recordDuration = 0; // 秒

  // 播放状态
  String? _currentPlayingUrl;
  StreamSubscription<PlayerState>? _playerStateSub;

  // 流控制器
  final _recordDurationController = StreamController<int>.broadcast();
  final _playStateController =
      StreamController<AudioPlayState>.broadcast();

  final _interruptedController = StreamController<void>.broadcast();

  /// 录音被通话打断，已经丢弃。
  Stream<void> get interruptedStream => _interruptedController.stream;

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
      _microphoneInUse = true;
      _startInterrupted = false;
      await _recorder.start(config, path: path);

      _isRecording = true;
      if (_startInterrupted) {
        await cancelRecording();
        return false;
      }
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
      _microphoneInUse = false;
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
      _microphoneInUse = false;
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
      _microphoneInUse = false;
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
      _microphoneInUse = false;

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
      _microphoneInUse = false;
    }
  }

  /// 通话要用麦克风了：丢弃正在录的语音，否则后半段是静音，还会一直录下去。
  /// 只响铃不调用，拒接后可以接着录。
  static Future<void> interruptRecording() async {
    if (!_microphoneInUse) return;
    final service = _instance;
    if (service._isRecording) {
      service._interruptedController.add(null);
      // 录音器卡住时不能拖住通话
      await service
          .cancelRecording()
          .timeout(const Duration(seconds: 2), onTimeout: () {});
    } else {
      service._startInterrupted = true;
    }
  }

  /// 解密后的语音在临时目录里的文件名。[url] 是完整地址。
  /// iOS AVPlayer 需要正确扩展名才能识别格式。
  @visibleForTesting
  static String voiceCacheFileName(String url,
          {String? fileKey, String? fileIv, String? name}) =>
      'dec_voice_${attachmentCacheKey(url, fileKey, fileIv)}'
      '${voiceFileExtension(name: name, url: url)}';

  /// 播放语音消息（下载 → 解密 → 播放），没有密钥时不解密
  ///
  /// [url] payload 里的地址，不可信时不下载
  /// [playKey] 用于识别播放状态
  /// [fileKey] AES 密钥 (base64)
  /// [fileIv] AES IV (base64)
  /// [name] payload 里的原文件名，用来判断音频格式
  Future<void> playVoice(String url,
      {required String playKey,
      String? fileKey,
      String? fileIv,
      String? name}) async {
    try {
      // 如果正在播放同一个，则暂停
      if (_currentPlayingUrl == playKey && _player.playing) {
        await _player.pause();
        _playStateController.add(AudioPlayState(url: playKey, isPlaying: false));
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

      _currentPlayingUrl = playKey;
      _playStateController.add(AudioPlayState(url: playKey, isPlaying: true));

      // 检查是否已有解密的缓存文件
      String playPath;
      if (!kIsWeb) {
        final dir = await getTemporaryDirectory();
        final cacheFile = File('${dir.path}/${voiceCacheFileName(
          playKey,
          fileKey: fileKey,
          fileIv: fileIv,
          name: name,
        )}');
        if (await cacheFile.exists()) {
          playPath = cacheFile.path;
        } else {
          // 下载加密文件
          _logger.i('下载加密语音: $url');
          final epoch = LocalContentCleaner.epoch;
          final decrypted = await const AttachmentService()
              .download(url, fileKey: fileKey, fileIv: fileIv);
          if (epoch != LocalContentCleaner.epoch) {
            throw StateError('下载途中已退出登录');
          }
          // 缓存到临时文件
          await cacheFile.writeAsBytes(decrypted);
          playPath = cacheFile.path;
        }
        await _player.setFilePath(playPath);
      } else {
        // Web 端：下载 → 解密 → 用 data URI 播放
        _logger.i('Web 下载加密语音: $url');
        final decrypted = await const AttachmentService()
            .download(url, fileKey: fileKey, fileIv: fileIv);
        // Web 没有文件系统：解密字节直接以 data URI 交给 <audio>（与 just_audio 对 StreamAudioSource 的 Web 实现等价）
        await _player.setAudioSource(
          AudioSource.uri(Uri.dataFromBytes(decrypted, mimeType: 'audio/wav')),
        );
      }

      _player.play();
      // 播放完成由单例持久监听器处理（见 _internal 构造函数）
    } catch (e) {
      _logger.e('播放加密语音失败', error: e);
      _currentPlayingUrl = null;
      _playStateController.add(AudioPlayState(url: playKey, isPlaying: false));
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
    _playerStateSub?.cancel();
    _recorder.dispose();
    _player.dispose();
    _recordDurationController.close();
    _interruptedController.close();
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
