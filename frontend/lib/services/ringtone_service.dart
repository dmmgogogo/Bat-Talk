// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// just_audio 的 StreamAudioSource 自 0.6.6 起一直标 @experimental（0.10.6 仍是），
// 但签名多年未变，内存合成 WAV 正是其官方用例；刻意保留，依赖版本由 pubspec.lock 锁定。
// ignore_for_file: experimental_member_use
import 'dart:async';
import 'dart:math';
import 'dart:typed_data';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:just_audio/just_audio.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import 'audio_service.dart';

/// 铃声服务 - 来电铃声 & 回铃音
///
/// - 来电铃声 (ringtone): 接收方来电时播放，手机上同时循环震动
/// - 回铃音 (ringback): 发起方等待对方接听时播放
class RingtoneService {
  static final RingtoneService _instance = RingtoneService._internal();
  factory RingtoneService() => _instance;
  RingtoneService._internal();

  final Logger _logger = createLogger();

  /// 手机上的震动和铃声模式，由 IncomingCallAlert.kt、AppDelegate.swift 实现。
  static const MethodChannel _channel = MethodChannel('secure_chat/ringtone');

  /// 正在响的这一次来电，停铃后为 null。准备途中停了铃，后面的步骤据此作废。
  Object? _ring;

  /// 来电正在响铃（包括只震动、只弹窗的）。
  bool get isRinging => _ring != null;
  AudioPlayer? _ringtonePlayer;
  AudioPlayer? _ringbackPlayer;

  // ============= 来电铃声（接收方） =============

  static bool get _isIOS =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
  static bool get _isPhone =>
      _isIOS || (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  Future<void> playRingtone() async {
    final ring = _ring = Object();
    try {
      // 在第一个 await 之前发出，之后的停铃才一定排在它后面
      final audible = _startAlert();

      // 先停掉旧的
      final old = _ringtonePlayer;
      _ringtonePlayer = null;
      await _forceStopPlayer(old);
      if (!await audible || _ring != ring) return;

      final player = AudioPlayer(
        // 默认会跟着全局音频会话变回媒体用途
        androidApplyAudioAttributes: false,
        // iOS 上会把会话改成不理会静音开关的类别，响铃时由原生设置
        handleAudioSessionActivation: !_isIOS,
      );
      _ringtonePlayer = player;
      // 走铃声音量。要在加载之前设，其他平台上不起作用
      await player.setAndroidAudioAttributes(const AndroidAudioAttributes(
        contentType: AndroidAudioContentType.sonification,
        usage: AndroidAudioUsage.notificationRingtone,
      ));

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

  /// 可以重复调用。
  Future<void> stopRingtone() async {
    if (_ring == null) return;
    _ring = null;
    final player = _ringtonePlayer;
    _ringtonePlayer = null;
    // 震动不等播放器
    if (_isPhone) unawaited(_invoke('stopAlert'));
    await _forceStopPlayer(player);
    // 等铃声停了再还原，否则静音时会漏出一小段；这期间又来电的话由那次还原
    if (_isIOS && _ring == null) await _invoke('releaseAudio');
  }

  /// 开始震动，返回要不要播放铃声：安卓震动、静音、勿扰时，iOS 正在录语音时不播。
  /// 问不到就播，不能漏掉来电。
  Future<bool> _startAlert() async =>
      !_isPhone ||
      await _invoke('startAlert', AudioService.microphoneInUse) != false;

  Future<Object?> _invoke(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<Object?>(method, arguments);
    } catch (e) {
      _logger.w('来电提醒 $method 失败: $e');
      return null;
    }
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
    await Future.wait([stopRingtone(), stopRingback()]);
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
