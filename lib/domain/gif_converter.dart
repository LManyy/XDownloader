import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_session.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';

import '../core/logger/app_logger.dart';

/// 媒体转换、封装或取消后产生的转换异常。
class MediaConversionException implements Exception {
  const MediaConversionException(this.message);

  final String message;

  @override
  String toString() => 'MediaConversionException: $message';
}

/// 媒体转换接口，可在单元测试中替换为模拟实现。
abstract class MediaTranscoder {
  Future<void> convertMp4ToGif({
    required String inputMp4Path,
    required String outputGifPath,
    int maxFps = 15,
    int maxWidth = 640,
    void Function(int sessionId)? onSessionStarted,
  });

  Future<void> downloadHlsToMp4({
    required String hlsUrl,
    required String outputMp4Path,
    void Function(int sessionId)? onSessionStarted,
  });

  Future<void> cancelSession(int sessionId);
}

/// 使用 FFmpeg 生成 GIF 或将 HLS 无损封装为 MP4。
class GifConverter implements MediaTranscoder {
  static const String _tag = 'GifConverter';

  @override
  Future<void> convertMp4ToGif({
    required String inputMp4Path,
    required String outputGifPath,
    int maxFps = 15,
    int maxWidth = 640,
    void Function(int sessionId)? onSessionStarted,
  }) async {
    if (maxWidth <= 0) {
      throw const MediaConversionException('GIF 最大宽度必须大于 0。');
    }
    if (inputMp4Path == outputGifPath) {
      throw const MediaConversionException('输入与输出路径不能相同。');
    }
    // 非正帧率回退到默认值，避免生成无效滤镜参数。
    final safeFps = maxFps > 0 ? maxFps : 15;
    await _execute(
      operation: 'MP4 转 GIF',
      arguments: <String>[
        '-y',
        '-i',
        inputMp4Path,
        '-vf',
        "fps=$safeFps,scale='min($maxWidth,iw)':-1:flags=lanczos,"
            'split[s0][s1];[s0]palettegen=stats_mode=diff[p];'
            '[s1][p]paletteuse=dither=bayer:bayer_scale=3',
        '-loop',
        '0',
        outputGifPath,
      ],
      outputPath: outputGifPath,
      onSessionStarted: onSessionStarted,
    );
  }

  @override
  Future<void> downloadHlsToMp4({
    required String hlsUrl,
    required String outputMp4Path,
    void Function(int sessionId)? onSessionStarted,
  }) => _execute(
    operation: 'HLS 封装 MP4',
    arguments: <String>[
      '-y',
      '-rw_timeout',
      '30000000',
      '-i',
      hlsUrl,
      '-c',
      'copy',
      '-bsf:a',
      'aac_adtstoasc',
      outputMp4Path,
    ],
    outputPath: outputMp4Path,
    onSessionStarted: onSessionStarted,
  );

  @override
  Future<void> cancelSession(int sessionId) => FFmpegKit.cancel(sessionId);

  Future<void> _execute({
    required String operation,
    required List<String> arguments,
    required String outputPath,
    void Function(int sessionId)? onSessionStarted,
  }) async {
    final stopwatch = Stopwatch()..start();
    final completed = Completer<FFmpegSession>();
    int? sessionId;
    ReturnCode? returnCode;
    var succeeded = false;
    AppLogger.instance.info(_tag, '$operation 开始，参数：${jsonEncode(arguments)}');

    try {
      final session = await FFmpegKit.executeWithArgumentsAsync(arguments, (
        FFmpegSession finishedSession,
      ) {
        // 回调只交付会话，异步查询错误由下方统一捕获。
        if (!completed.isCompleted) completed.complete(finishedSession);
      });
      sessionId = session.getSessionId();
      if (sessionId != null && onSessionStarted != null) {
        try {
          onSessionStarted(sessionId);
        } catch (error, stackTrace) {
          // 通知失败不打断等待，防止原生会话仍写入时清理输出。
          AppLogger.instance.warn(
            _tag,
            '$operation 启动通知失败，会话：$sessionId',
            error: error,
            stackTrace: stackTrace,
          );
        }
      } else if (sessionId == null) {
        AppLogger.instance.warn(_tag, '$operation 未取得会话编号，无法定向取消。');
      }

      // 即使取消，也必须等原生执行结束后再检查返回码和清理文件。
      final finishedSession = await completed.future;
      returnCode = await finishedSession.getReturnCode();
      if (!ReturnCode.isSuccess(returnCode)) {
        final reason = ReturnCode.isCancel(returnCode) ? '已取消' : '失败';
        throw MediaConversionException(
          '$operation$reason（返回码：${returnCode?.getValue() ?? '未知'}）。',
        );
      }
      succeeded = true;
    } catch (error, stackTrace) {
      await _cleanupOutput(outputPath);
      AppLogger.instance.error(
        _tag,
        '$operation 失败，会话：$sessionId',
        error: error,
        stackTrace: stackTrace,
      );
      if (error is MediaConversionException) rethrow;
      throw MediaConversionException('$operation 失败：$error');
    } finally {
      stopwatch.stop();
      AppLogger.instance.info(
        _tag,
        '$operation 结束，参数：${jsonEncode(arguments)}，会话：$sessionId，'
        '耗时：${stopwatch.elapsedMilliseconds} 毫秒，'
        '返回码：${returnCode?.getValue() ?? '未知'}，成功：$succeeded',
      );
    }
  }

  Future<void> _cleanupOutput(String outputPath) async {
    try {
      final output = File(outputPath);
      if (await output.exists()) await output.delete();
    } catch (error, stackTrace) {
      // 清理尽力而为，保留原始转换异常。
      AppLogger.instance.warn(
        _tag,
        '清理半成品失败：$outputPath',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}
