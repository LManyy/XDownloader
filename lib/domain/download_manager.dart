import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../core/config/app_config.dart';
import '../core/logger/app_logger.dart';
import '../data/models/download_task.dart';
import '../data/models/tweet_models.dart';
import '../data/platform/android_platform_channels.dart';
import 'download_worker.dart';
import 'filename_builder.dart';
import 'gif_converter.dart';

/// 管理下载队列及前台通知，实际下载和媒体处理交由执行器完成。
class DownloadManager extends ChangeNotifier {
  DownloadManager({
    required this.config,
    required this.filenameBuilder,
    required this.worker,
    required this.transcoder,
    required this.foregroundServiceBridge,
    AppLogger? logger,
  }) : logger = logger ?? AppLogger.instance,
       _lastConcurrency = config.maxConcurrentDownloads {
    config.addListener(_onConfigChanged);
  }

  final AppConfig config;
  final FilenameBuilder filenameBuilder;
  final DownloadWorker worker;
  final MediaTranscoder transcoder;
  final ForegroundServiceBridge foregroundServiceBridge;
  final AppLogger logger;

  static const _tag = 'DownloadManager';
  static const _notificationInterval = Duration(milliseconds: 300);
  static int _nextTaskId = 0;

  final List<DownloadTask> _tasks = [];
  final Queue<String> _queue = Queue<String>();
  final Map<String, TaskExecutionHandle> _activeHandles = {};
  final Map<String, Completer<void>> _executions = {};
  final Set<String> _removing = {};
  Future<void> _serviceChain = Future<void>.value();
  Timer? _notificationTimer;
  int _lastConcurrency;
  bool _pumping = false;
  bool _serviceUpdatePending = false;
  bool _disposed = false;
  File? _taskStore;
  Future<void> _persistChain = Future<void>.value();

  Future<void> restoreTasks() async {
    final directory = await getApplicationSupportDirectory();
    _taskStore = File('${directory.path}/download_tasks.json');
    if (await _taskStore!.exists()) {
      List<dynamic> entries;
      try {
        entries = jsonDecode(await _taskStore!.readAsString()) as List;
      } catch (error, stack) {
        logger.error(_tag, '下载队列损坏，已保留副本。', error: error, stackTrace: stack);
        await _taskStore!.copy('${_taskStore!.path}.corrupt');
        entries = [];
      }
      for (final entry in entries) {
        final task = DownloadTask.fromJson(
          Map<String, dynamic>.from(entry as Map),
        );
        _tasks.add(
          task.isActive
              ? task.copyWith(
                  status: DownloadTaskStatus.failed,
                  errorMessage: '上次下载因应用退出而中断，请重试。',
                )
              : task,
        );
      }
    }
    _publish();
  }

  void _persist() {
    final store = _taskStore;
    if (store == null) return;
    final snapshot = jsonEncode(_tasks.map((task) => task.toJson()).toList());
    _persistChain = _persistChain
        .then((_) async {
          final pending = File('${store.path}.pending');
          await pending.writeAsString(snapshot, flush: true);
          await pending.rename(store.path);
        })
        .catchError((Object error, StackTrace stack) {
          logger.error(_tag, '保存下载队列失败。', error: error, stackTrace: stack);
        });
  }

  /// 返回不可变快照，新创建的任务排列在最前。
  List<DownloadTask> get tasks => List<DownloadTask>.unmodifiable(_tasks);

  /// 包含正在取消并等待执行器释放资源的任务，不包含排队任务。
  int get activeCount => _activeHandles.length;
  int get failedCount =>
      _tasks.where((task) => task.status == DownloadTaskStatus.failed).length;
  int get completedCount => _tasks
      .where((task) => task.status == DownloadTaskStatus.completed)
      .length;

  List<DownloadTask> enqueueSelections({
    required TweetInfo tweetInfo,
    required List<(MediaItem, VideoVariant?)> selections,
  }) {
    _ensureAvailable();
    final added = <DownloadTask>[];
    final keys = <String>{};
    for (final (mediaItem, variant) in selections) {
      final key =
          '${mediaItem.index}:${mediaItem.id}:${variant?.qualityLabel ?? 'image'}';
      if (!keys.add(key) ||
          _tasks.any(
            (task) =>
                task.isActive &&
                task.tweetId == tweetInfo.tweetId &&
                task.mediaItem.index == mediaItem.index &&
                task.mediaItem.id == mediaItem.id &&
                task.selectedVariant?.qualityLabel == variant?.qualityLabel,
          )) {
        continue;
      }
      final now = DateTime.now();
      added.add(
        DownloadTask(
          taskId: '${now.microsecondsSinceEpoch}_${_nextTaskId++}',
          tweetId: tweetInfo.tweetId,
          username: tweetInfo.username,
          mediaItem: mediaItem,
          selectedVariant: variant,
          fileName: filenameBuilder.buildFileName(
            username: tweetInfo.username,
            mediaItem: mediaItem,
            variant: variant,
            now: now,
          ),
          createdAt: now,
          updatedAt: now,
        ),
      );
    }
    if (added.isEmpty) return const <DownloadTask>[];
    _tasks.insertAll(0, added.reversed);
    _queue.addAll(added.map((task) => task.taskId));
    logger.info(_tag, '已将 ${added.length} 个下载任务加入队列。');
    _publish();
    _pumpQueue();
    return List<DownloadTask>.unmodifiable(added);
  }

  List<DownloadTask> enqueueHighestQuality(TweetInfo tweetInfo) =>
      enqueueSelections(
        tweetInfo: tweetInfo,
        selections: [
          for (final item in tweetInfo.mediaItems)
            (item, item.type == MediaType.image ? null : item.highestVariant),
        ],
      );

  /// 已失败或已取消的任务重新排到队尾，沿用原文件名。
  Future<void> retryTask(String taskId) async {
    _ensureAvailable();
    final task = _findTask(taskId);
    if (task == null ||
        !task.canRetry ||
        _activeHandles.containsKey(taskId) ||
        _removing.contains(taskId)) {
      return;
    }
    _replace(
      task.copyWith(
        status: DownloadTaskStatus.queued,
        progress: 0,
        receivedBytes: 0,
        totalBytes: null,
        retryCount: 0,
        savedPath: null,
        errorMessage: null,
        updatedAt: DateTime.now(),
      ),
    );
    _queue.addLast(taskId);
    _publish();
    _pumpQueue();
  }

  Future<void> cancelTask(String taskId) async {
    _ensureAvailable();
    final task = _findTask(taskId);
    if (task == null) return;
    final handle = _activeHandles[taskId];
    if (handle != null) {
      final completion = _executions[taskId]!.future;
      await _cancelHandle(taskId, handle);
      // 保存成功优先于取消请求，最终状态由执行器返回结果决定。
      await completion;
    } else if (task.status == DownloadTaskStatus.queued) {
      _queue.remove(taskId);
      _replace(
        task.copyWith(
          status: DownloadTaskStatus.cancelled,
          errorMessage: null,
          updatedAt: DateTime.now(),
        ),
      );
      _publish();
      _pumpQueue();
    }
  }

  /// 仅移除任务记录，不删除已保存的文件。
  Future<void> removeTask(String taskId) async {
    _ensureAvailable();
    if (!_removing.add(taskId)) return;
    try {
      await cancelTask(taskId);
      if (_disposed) return;
      _queue.remove(taskId);
      _tasks.removeWhere((task) => task.taskId == taskId);
      _publish();
    } finally {
      _removing.remove(taskId);
    }
  }

  void clearCompleted() {
    _ensureAvailable();
    _tasks.removeWhere((task) => task.status == DownloadTaskStatus.completed);
    _publish();
  }

  void _onConfigChanged() {
    final concurrency = config.maxConcurrentDownloads;
    final increased = concurrency > _lastConcurrency;
    _lastConcurrency = concurrency;
    if (increased) _pumpQueue();
  }

  void _pumpQueue() {
    if (_disposed || _pumping) return;
    _pumping = true;
    try {
      while (!_disposed &&
          _activeHandles.length < config.maxConcurrentDownloads &&
          _queue.isNotEmpty) {
        final task = _findTask(_queue.removeFirst());
        if (task == null || task.status != DownloadTaskStatus.queued) continue;
        final handle = TaskExecutionHandle();
        final completion = Completer<void>();
        _activeHandles[task.taskId] = handle;
        _executions[task.taskId] = completion;
        final started = task.copyWith(
          status: DownloadTaskStatus.downloading,
          updatedAt: DateTime.now(),
        );
        _replace(started);
        // 先登记句柄与完成信号，再启动执行，覆盖同步进度回调。
        unawaited(_execute(started, handle, completion));
        _publish();
      }
    } finally {
      _pumping = false;
    }
  }

  Future<void> _execute(
    DownloadTask task,
    TaskExecutionHandle handle,
    Completer<void> completion,
  ) async {
    try {
      final savedPath = await worker.execute(
        task: task,
        handle: handle,
        gifMaxFps: config.gifMaxFps,
        customTreeUri: config.customTreeUri,
        onTaskRefreshed: (refreshedTask) {
          if (_disposed) return;
          final current = _findTask(task.taskId);
          if (current == null) return;
          _replace(
            current.copyWith(
              mediaItem: refreshedTask.mediaItem,
              selectedVariant: refreshedTask.selectedVariant,
              updatedAt: DateTime.now(),
            ),
          );
          // 立即发布并持久化新直链，后续手动重试沿用刷新结果。
          _publish();
        },
        onProgress: (status, progress, receivedBytes, totalBytes, retryCount) {
          if (_disposed || handle.isCancelled) return;
          final current = _findTask(task.taskId);
          if (current == null) return;
          _replace(
            current.copyWith(
              status: status,
              progress: progress.isFinite ? progress.clamp(0.0, 1.0) : 0.0,
              receivedBytes: receivedBytes,
              totalBytes: totalBytes,
              retryCount: retryCount,
              updatedAt: DateTime.now(),
            ),
          );
          _publish(force: current.status != status);
        },
      );
      final current = _findTask(task.taskId);
      if (current != null) {
        _replace(
          current.copyWith(
            status: DownloadTaskStatus.completed,
            progress: 1.0,
            savedPath: savedPath,
            errorMessage: null,
            updatedAt: DateTime.now(),
          ),
        );
      }
    } catch (error, stackTrace) {
      final cancelled =
          handle.isCancelled ||
          (error is DioException && error.type == DioExceptionType.cancel);
      final current = _findTask(task.taskId);
      if (current != null) {
        _replace(
          current.copyWith(
            status: cancelled
                ? DownloadTaskStatus.cancelled
                : DownloadTaskStatus.failed,
            errorMessage: cancelled ? null : error.toString(),
            updatedAt: DateTime.now(),
          ),
        );
      }
      if (cancelled) {
        logger.info(_tag, '下载任务已取消，任务：${task.taskId}。');
      } else {
        logger.error(
          _tag,
          '下载任务执行失败，任务：${task.taskId}。',
          error: error,
          stackTrace: stackTrace,
        );
      }
    } finally {
      _activeHandles.remove(task.taskId);
      _executions.remove(task.taskId);
      completion.complete();
      _publish();
      _pumpQueue();
    }
  }

  Future<void> _cancelHandle(String taskId, TaskExecutionHandle handle) async {
    try {
      await handle.cancel(transcoder);
    } catch (error, stackTrace) {
      logger.warn(
        _tag,
        '取消媒体处理会话失败，正在等待任务结束，任务：$taskId。',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  DownloadTask? _findTask(String taskId) {
    for (final task in _tasks) {
      if (task.taskId == taskId) return task;
    }
    return null;
  }

  void _replace(DownloadTask task) {
    final index = _tasks.indexWhere((item) => item.taskId == task.taskId);
    if (index >= 0) _tasks[index] = task;
  }

  void _publish({bool force = true}) {
    if (_disposed) return;
    if (force) _persist();
    notifyListeners();
    if (_disposed) return;
    if (force || activeCount == 0) {
      _notificationTimer?.cancel();
      _notificationTimer = null;
      _scheduleServiceUpdate();
    } else {
      _notificationTimer ??= Timer(_notificationInterval, () {
        _notificationTimer = null;
        _scheduleServiceUpdate();
      });
    }
  }

  void _scheduleServiceUpdate() {
    // 串行调用并在执行时读取最新状态，避免旧通知覆盖停止服务操作。
    if (_serviceUpdatePending) return;
    _serviceUpdatePending = true;
    _serviceChain = _serviceChain.then((_) async {
      _serviceUpdatePending = false;
      try {
        if (_disposed || activeCount == 0) {
          await foregroundServiceBridge.stopService();
          return;
        }
        var progress = 0.0;
        for (final task in _tasks) {
          if (_activeHandles.containsKey(task.taskId)) {
            progress += task.progress;
          }
        }
        await foregroundServiceBridge.updateProgress(
          activeCount: activeCount,
          totalCount: _tasks.length,
          progressPercent: (progress / activeCount * 100).round().clamp(0, 100),
          title: 'XDownloader 正在下载',
          subtitle: '活跃任务平均进度；正在处理 $activeCount 项，等待 ${_queue.length} 项',
        );
      } catch (error, stackTrace) {
        logger.warn(
          _tag,
          '同步下载前台服务状态失败。',
          error: error,
          stackTrace: stackTrace,
        );
      }
    });
  }

  void _ensureAvailable() {
    if (_disposed) throw StateError('下载管理器已关闭，无法操作下载任务。');
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    config.removeListener(_onConfigChanged);
    _notificationTimer?.cancel();
    _notificationTimer = null;
    _queue.clear();
    for (final entry in _activeHandles.entries.toList()) {
      unawaited(_cancelHandle(entry.key, entry.value));
    }
    _scheduleServiceUpdate();
    super.dispose();
  }
}
