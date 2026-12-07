import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

import '../core/logger/app_logger.dart';
import '../core/network/http_client.dart';
import '../data/models/download_task.dart';
import '../data/models/tweet_models.dart';
import '../data/platform/android_platform_channels.dart';
import 'gif_converter.dart';

/// 当前任务的取消入口；每次执行应使用独立的句柄。
class TaskExecutionHandle {
  CancelToken? cancelToken;
  int? activeFfmpegSessionId;
  bool isCancelled = false;

  final Completer<void> _cancelled = Completer<void>();

  Future<void> cancel(MediaTranscoder transcoder) async {
    isCancelled = true;
    if (!_cancelled.isCompleted) _cancelled.complete();
    cancelToken?.cancel('任务已取消');
    final sessionId = activeFfmpegSessionId;
    if (sessionId != null) await transcoder.cancelSession(sessionId);
  }
}

/// 单个下载任务的流式传输、媒体处理与存储执行器。
class DownloadWorker {
  DownloadWorker({
    required this.httpClient,
    required this.transcoder,
    required this.storageBridge,
    required this.logger,
    required this.tempDirProvider,
    this.refreshTask,
    List<Duration> retryBackoffDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
    ],
  }) : retryBackoffDelays = List<Duration>.unmodifiable(retryBackoffDelays);

  final Future<DownloadTask> Function(DownloadTask, CancelToken)? refreshTask;
  final AppHttpClient httpClient;
  final MediaTranscoder transcoder;
  final StorageBridge storageBridge;
  final AppLogger logger;
  final Future<Directory> Function() tempDirProvider;
  final List<Duration> retryBackoffDelays;

  static const _tag = 'DownloadWorker';

  Future<String> execute({
    required DownloadTask task,
    required TaskExecutionHandle handle,
    required int gifMaxFps,
    required String? customTreeUri,
    required void Function(
      DownloadTaskStatus status,
      double progress,
      int receivedBytes,
      int? totalBytes,
      int retryCount,
    )
    onProgress,
    void Function(DownloadTask refreshedTask)? onTaskRefreshed,
  }) async {
    _checkCancelled(handle);
    if (task.maxRetries <= 0) {
      throw ArgumentError.value(task.maxRetries, 'maxRetries', '最大尝试次数必须大于 0。');
    }
    var currentTask = task;
    var refreshed = false;
    final directories = <Directory>[];
    try {
      final temp = await tempDirProvider();
      final root = await Directory(
        '${temp.path}${Platform.pathSeparator}xdownloader_work',
      ).create(recursive: true);
      for (var attempt = 0; attempt < task.maxRetries; attempt++) {
        _checkCancelled(handle);
        final token = CancelToken();
        handle.cancelToken = token;
        Directory? directory;
        Object? failure;
        StackTrace? failureStack;
        var received = 0;
        var phase = '传输';
        int? total;
        final isHls = currentTask.selectedVariant?.isHls == true;
        try {
          directory = await root.createTemp('attempt_');
          directories.add(directory);
          final prefix = '${directory.path}${Platform.pathSeparator}media';
          final part = File('$prefix.part');
          final mp4 = File('$prefix.mp4');
          final gif = File('$prefix.gif');
          final url =
              currentTask.selectedVariant?.url ??
              currentTask.mediaItem.originalUrl;
          _checkCancelled(handle);
          onProgress(DownloadTaskStatus.downloading, 0, 0, null, attempt);
          _checkCancelled(handle);
          if (isHls) {
            try {
              await transcoder.downloadHlsToMp4(
                hlsUrl: url,
                outputMp4Path: mp4.path,
                onSessionStarted: (id) => _sessionStarted(handle, id),
              );
            } finally {
              handle.activeFfmpegSessionId = null;
            }
            _checkCancelled(handle);
            received = await mp4.length();
            total = received;
          } else {
            await _download(
              url: url,
              part: part,
              token: token,
              handle: handle,
              report: (bytes, length) {
                received = bytes;
                total = length;
                onProgress(
                  DownloadTaskStatus.downloading,
                  length == null ? 0 : (bytes / length).clamp(0.0, 1.0),
                  bytes,
                  length,
                  attempt,
                );
              },
            );
            _checkCancelled(handle);
            await part.rename(mp4.path);
          }
          if (received == 0) throw const FileSystemException('下载内容为空。');
          await _validateMedia(mp4, task.mediaItem.type == MediaType.image);
          phase = '转换';
          onProgress(
            DownloadTaskStatus.downloading,
            1,
            received,
            total,
            attempt,
          );
          var output = mp4;
          if (task.mediaItem.type == MediaType.gif) {
            _checkCancelled(handle);
            onProgress(
              DownloadTaskStatus.converting,
              0,
              received,
              total,
              attempt,
            );
            _checkCancelled(handle);
            try {
              await transcoder.convertMp4ToGif(
                inputMp4Path: mp4.path,
                outputGifPath: gif.path,
                maxFps: gifMaxFps,
                onSessionStarted: (id) => _sessionStarted(handle, id),
              );
            } finally {
              handle.activeFfmpegSessionId = null;
            }
            _checkCancelled(handle);
            await mp4.delete();
            output = gif;
          }
          _checkCancelled(handle);
          onProgress(DownloadTaskStatus.saving, 0, received, total, attempt);
          _checkCancelled(handle);
          phase = '保存';
          final savedPath = await storageBridge.saveFile(
            sourcePath: output.path,
            fileName: task.fileName,
            mimeType: _mimeType(task),
            customTreeUri: customTreeUri,
          );
          // 存储成功即完成，避免取消竞态或通知异常导致重复落盘。
          logger.info(_tag, '下载任务已保存，任务：${task.taskId}，路径：$savedPath。');
          return savedPath;
        } catch (error, stackTrace) {
          failure = error;
          failureStack = stackTrace;
          if (handle.isCancelled ||
              (error is DioException &&
                  error.type == DioExceptionType.cancel)) {
            throw _cancelException();
          }
          if (phase != '传输' || error is FileSystemException) {
            throw Exception('$phase 失败：$error');
          }
          if (!refreshed &&
              refreshTask != null &&
              error is DioException &&
              [403, 404, 410].contains(error.response?.statusCode)) {
            refreshed = true;
            // 传输请求已在 _download 的 finally 关闭，刷新使用独立令牌。
            final refreshToken = CancelToken();
            handle.cancelToken = refreshToken;
            try {
              currentTask = await refreshTask!(currentTask, refreshToken);
              onTaskRefreshed?.call(currentTask);
            } finally {
              refreshToken.cancel('refresh_cleanup');
              handle.cancelToken = null;
            }
          }
        } finally {
          token.cancel('attempt_cleanup');
          if (identical(handle.cancelToken, token)) handle.cancelToken = null;
          if (isHls) logger.info(_tag, '旧下载通道已关闭');
          if (directory != null) await _deleteDirectory(directory);
        }
        _checkCancelled(handle);
        if (attempt + 1 == task.maxRetries) {
          logger.error(
            _tag,
            '下载任务失败，已尝试 ${task.maxRetries} 次，任务：${task.taskId}。',
            error: failure,
            stackTrace: failureStack,
          );
          throw Exception('下载失败，已尝试 ${task.maxRetries} 次，请检查网络或存储空间后重试。');
        }
        final delay = retryBackoffDelays.isEmpty
            ? Duration.zero
            : retryBackoffDelays[attempt < retryBackoffDelays.length
                  ? attempt
                  : retryBackoffDelays.length - 1];
        logger.warn(
          _tag,
          '本次下载失败，将在 ${delay.inMilliseconds} 毫秒后进行第 ${attempt + 2} 次尝试，'
          '任务：${task.taskId}。',
          error: failure,
          stackTrace: failureStack,
        );
        await _waitBackoff(delay, handle);
      }
      throw StateError('下载任务未能完成。');
    } finally {
      for (final directory in directories) {
        await _deleteDirectory(directory);
      }
    }
  }

  /// 仅在冷启动、接收任务之前调用，避免删除在途任务。
  Future<void> recoverTemporaryFiles() async {
    final temp = await tempDirProvider();
    final root = Directory('${temp.path}/xdownloader_work');
    if (!await root.exists()) return;
    await for (final entry in root.list(followLinks: false)) {
      if (entry is Directory &&
          entry.path
              .split(Platform.pathSeparator)
              .last
              .startsWith('attempt_')) {
        await _deleteDirectory(entry);
      }
    }
  }

  Future<void> _validateMedia(File file, bool image) async {
    final input = await file.open();
    late List<int> bytes;
    try {
      bytes = await input.read(32);
    } finally {
      await input.close();
    }
    String tag(int start, int end) => bytes.length >= end
        ? String.fromCharCodes(bytes.sublist(start, end))
        : '';
    final mp4 = tag(4, 8) == 'ftyp';
    final jpeg =
        bytes.length >= 3 &&
        bytes[0] == 255 &&
        bytes[1] == 216 &&
        bytes[2] == 255;
    final png = bytes.length >= 8 && tag(1, 4) == 'PNG' && bytes[0] == 137;
    final webp = tag(0, 4) == 'RIFF' && tag(8, 12) == 'WEBP';
    final gif = tag(0, 6) == 'GIF89a' || tag(0, 6) == 'GIF87a';
    final avif = mp4 && (tag(8, 12) == 'avif' || tag(8, 12) == 'avis');
    if (image ? !(jpeg || png || webp || gif || avif) : !mp4) {
      throw const HttpException('下载内容与媒体格式不符。');
    }
  }

  Future<void> _download({
    required String url,
    required File part,
    required CancelToken token,
    required TaskExecutionHandle handle,
    required void Function(int received, int? total) report,
  }) async {
    StreamSubscription<List<int>>? subscription;
    IOSink? sink;
    Future<void>? pendingWrite;
    var succeeded = false;
    final completed = Completer<void>();
    void fail(Object error, StackTrace stackTrace) {
      if (!completed.isCompleted) completed.completeError(error, stackTrace);
    }

    // 提前安装错误处理，覆盖同步流、文件打开失败及磁盘写入失败。
    final transfer = Future.any<void>([
      completed.future,
      token.whenCancel.then<void>((error) => throw error),
    ]);
    // 请求响应前也可能取消，提前订阅结果以防未处理的异步错误。
    unawaited(
      transfer.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    try {
      final response = await httpClient.openStream(url, cancelToken: token);
      final body = response.data;
      if (body == null) throw const HttpException('服务器未返回下载内容。');
      // 先订阅响应，确保后续任何校验失败都能显式释放通道。
      subscription = body.stream.listen(null);
      subscription.pause();
      _checkCancelled(handle);
      final status = response.statusCode;
      if (status != 200 || response.headers.value('content-range') != null) {
        throw HttpException('下载请求失败，服务器状态码：${status ?? '未知'}。');
      }
      final contentType =
          response.headers.value('content-type')?.toLowerCase() ?? '';
      if (contentType.startsWith('text/') ||
          contentType.contains('json') ||
          contentType.contains('xml')) {
        throw const HttpException('下载服务返回了错误页面。');
      }
      final parsedLength = int.tryParse(
        response.headers.value('content-length') ?? '',
      );
      final total = parsedLength != null && parsedLength > 0
          ? parsedLength
          : null;
      final output = part.openWrite();
      sink = output;
      unawaited(output.done.then<void>((_) {}, onError: fail));
      var received = 0;
      subscription.onData((chunk) {
        subscription!.pause();
        // 每次写入完成后再恢复读取，使内存占用不随文件大小增长。
        pendingWrite = () async {
          try {
            _checkCancelled(handle);
            output.add(chunk);
            await output.flush();
            _checkCancelled(handle);
            received += chunk.length;
            report(received, total);
          } catch (error, stackTrace) {
            fail(error, stackTrace);
          } finally {
            if (!completed.isCompleted) subscription?.resume();
          }
        }();
      });
      subscription.onError(fail);
      subscription.onDone(() {
        if (!completed.isCompleted) completed.complete();
      });
      subscription.resume();
      await transfer;
      _checkCancelled(handle);
      if (total != null && received != total) {
        throw const HttpException('下载内容不完整，请重新下载。');
      }
      succeeded = true;
    } finally {
      // 先中断网络，再取消订阅，等待写入结束后依次刷新、关闭文件。
      token.cancel('attempt_cleanup');
      Object? cleanupError;
      Future<void> safely(Future<void> Function() action) async {
        try {
          await action();
        } catch (error, stackTrace) {
          cleanupError ??= error;
          logger.warn(_tag, '释放下载资源失败。', error: error, stackTrace: stackTrace);
        }
      }

      await safely(() async {
        await subscription?.cancel();
      });
      await safely(() async {
        await pendingWrite;
      });
      await safely(() async {
        await sink?.flush();
      });
      await safely(() async {
        await sink?.close();
      });
      logger.info(_tag, '旧下载通道已关闭');
      if (!succeeded || cleanupError != null) {
        await safely(() async {
          if (await part.exists()) await part.delete();
        });
      }
      if (succeeded && cleanupError != null) {
        throw const FileSystemException('下载文件写入失败，请检查存储空间。');
      }
    }
  }

  void _sessionStarted(TaskExecutionHandle handle, int sessionId) {
    handle.activeFfmpegSessionId = sessionId;
    // 取消可能早于原生会话启动通知；此时补发定向取消。
    if (handle.isCancelled) {
      unawaited(() async {
        try {
          await transcoder.cancelSession(sessionId);
        } catch (error, stackTrace) {
          logger.warn(
            _tag,
            '取消媒体处理会话失败。',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }());
    }
  }

  Future<void> _waitBackoff(Duration delay, TaskExecutionHandle handle) async {
    _checkCancelled(handle);
    final elapsed = Completer<void>();
    final timer = Timer(delay, elapsed.complete);
    try {
      await Future.any<void>([elapsed.future, handle._cancelled.future]);
      _checkCancelled(handle);
    } finally {
      timer.cancel();
    }
  }

  Future<void> _deleteDirectory(Directory directory) async {
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
    } catch (error, stackTrace) {
      logger.warn(_tag, '清理下载临时文件失败。', error: error, stackTrace: stackTrace);
    }
  }

  void _checkCancelled(TaskExecutionHandle handle) {
    if (handle.isCancelled) throw _cancelException();
  }

  DioException _cancelException() => DioException(
    requestOptions: RequestOptions(),
    type: DioExceptionType.cancel,
    message: '下载任务已取消。',
  );

  String _mimeType(DownloadTask task) {
    if (task.mediaItem.type == MediaType.gif) return 'image/gif';
    if (task.mediaItem.type == MediaType.video) return 'video/mp4';
    final name = task.fileName.toLowerCase();
    if (name.endsWith('.png')) return 'image/png';
    if (name.endsWith('.webp')) return 'image/webp';
    if (name.endsWith('.avif')) return 'image/avif';
    return 'image/jpeg';
  }
}
