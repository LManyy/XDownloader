import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'core/config/app_config.dart';
import 'core/logger/app_logger.dart';
import 'core/network/http_client.dart';
import 'data/models/tweet_models.dart';
import 'data/parsers/tweet_parser.dart';
import 'data/parsers/tweet_url_extractor.dart';
import 'data/platform/android_platform_channels.dart';
import 'domain/download_manager.dart';

/// 画质选择期间的可观察数据及独立的大小探测生命周期。
class PendingPickerSession {
  PendingPickerSession({
    required TweetInfo tweetInfo,
    required this.fromShareOverlay,
  }) : tweetNotifier = ValueNotifier<TweetInfo>(tweetInfo);

  final ValueNotifier<TweetInfo> tweetNotifier;
  final ValueNotifier<bool> isLoadingSizes = ValueNotifier<bool>(true);
  final bool fromShareOverlay;
  final CancelToken _sizeCancelToken = CancelToken();
  bool _disposed = false;
  final Completer<void> closed = Completer<void>();

  void _cancelSizes() {
    if (!_sizeCancelToken.isCancelled) {
      _sizeCancelToken.cancel('画质选择已结束，停止文件大小探测。');
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (!closed.isCompleted) closed.complete();
    _cancelSizes();
    tweetNotifier.dispose();
    isLoadingSizes.dispose();
  }
}

/// 协调输入、双引擎解析、画质选择与下载队列。
///
/// 服务由应用组合层注入并负责释放，本类仅释放自身的订阅和通知器。
class AppController extends ChangeNotifier {
  AppController({
    required this.config,
    required this.logger,
    required this.httpClient,
    required this.parser,
    required this.downloadManager,
    required this.storageBridge,
    required this.foregroundServiceBridge,
    required this.shareBridge,
    this.onShowMessage,
  });

  final AppConfig config;
  final AppLogger logger;
  final AppHttpClient httpClient;
  final FallbackTweetParser parser;
  final DownloadManager downloadManager;
  final StorageBridge storageBridge;
  final ForegroundServiceBridge foregroundServiceBridge;
  final ShareBridge shareBridge;

  final ValueNotifier<bool> isParsing = ValueNotifier<bool>(false);
  void Function(String message)? onShowMessage;

  static const _tag = 'AppController';
  bool _disposed = false;
  bool _isShareOverlayMode = false;
  int? _overlayEventId;
  PendingPickerSession? _activePickerSession;
  String? _statusBannerMessage;
  CancelToken? _parseCancelToken;
  StreamSubscription<ShareIntentPayload>? _shareSubscription;
  Future<void>? _initialization;
  Future<void> _flowChain = Future<void>.value();
  Future<void> _shareChain = Future<void>.value();
  final Set<(int, String, bool)> _handledShares = {};

  bool get isShareOverlayMode => _isShareOverlayMode;
  PendingPickerSession? get activePickerSession => _activePickerSession;
  String? get statusBannerMessage => _statusBannerMessage;

  Future<void> initialize() {
    if (_disposed) return Future<void>.value();
    return _initialization ??= _initialize();
  }

  Future<void> _initialize() async {
    try {
      await logger.init();
      if (_disposed) return;
      await config.load();
      if (_disposed) return;
      _shareSubscription = shareBridge.shareEvents.listen(
        (payload) => unawaited(handleSharePayload(payload)),
        onError: (Object error, StackTrace stackTrace) {
          unawaited(
            _schedule(() async {
              logger.error(
                _tag,
                '接收分享事件失败。',
                error: error,
                stackTrace: stackTrace,
              );
              try {
                _showMessage('接收分享失败，请重试。');
              } finally {
                _closePicker();
                await _finishOverlay();
              }
            }),
          );
        },
      );
      while (!_disposed) {
        final pending = await shareBridge.consumePendingShare();
        if (pending == null) break;
        unawaited(handleSharePayload(pending));
      }
    } catch (error, stackTrace) {
      logger.error(_tag, '应用协调器初始化失败。', error: error, stackTrace: stackTrace);
      _closePicker();
      await _finishOverlay();
      rethrow;
    }
  }

  Future<void> checkClipboardAutomatically() {
    if (_disposed || _inputBusy) return Future<void>.value();
    return _schedule(() async {
      if (_inputBusy) return;
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (_disposed || _inputBusy) return;
      final text = data?.text;
      if (text == null ||
          TweetUrlExtractor.findFirstCandidateUrl(text) == null) {
        return;
      }
      final url = await TweetUrlExtractor.extractAndResolve(
        text,
        httpClient: httpClient,
        logger: logger,
      );
      if (_disposed || url == null || _inputBusy) return;
      final key = url.tweetId;
      if (config.lastAutoHandledKey == key) return;
      logger.info(_tag, 'source = clipboard_auto；推文编号：$key。');
      if (_disposed) return;
      await _parseText(text, source: 'clipboard_auto', resolved: url);
    });
  }

  bool get _inputBusy =>
      _isShareOverlayMode || isParsing.value || _activePickerSession != null;

  Future<void> pasteFromClipboardManually() => _schedule(() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (_disposed) return;
    final text = data?.text;
    if (text == null || text.trim().isEmpty) {
      _showMessage('剪贴板中没有文本');
      return;
    }
    await _parseText(text, source: 'manual_paste');
  });

  Future<void> handleManualInput(String rawText) =>
      _schedule(() => _parseText(rawText, source: 'manual_input'));

  Future<void> handleSharePayload(ShareIntentPayload payload) {
    final operation = _shareChain.then((_) async {
      if (_disposed) return;
      await _schedule(() async {
        final key = (
          payload.timestampMs,
          payload.text,
          payload.fromShareOverlay,
        );
        if (!_handledShares.add(key)) return;
        if (_handledShares.length > 64) {
          _handledShares.remove(_handledShares.first);
        }
        await _parseText(
          payload.text,
          source: 'x_share',
          fromShareOverlay: payload.fromShareOverlay,
          eventId: payload.timestampMs,
        );
      });
      final session = _activePickerSession;
      if (session != null && session.fromShareOverlay) {
        await session.closed.future;
      }
    });
    _shareChain = operation.catchError((Object error, StackTrace stack) {
      logger.error(_tag, '处理分享失败。', error: error, stackTrace: stack);
    });
    return _shareChain;
  }

  Future<void> _parseText(
    String rawText, {
    required String source,
    bool fromShareOverlay = false,
    ExtractedTweetUrl? resolved,
    int? eventId,
  }) async {
    _closePicker();
    await _finishOverlay();
    if (_disposed) return;
    logger.info(_tag, 'source = $source；开始处理推文链接。');
    final token = CancelToken();
    _parseCancelToken = token;
    try {
      if (fromShareOverlay) {
        _overlayEventId = eventId;
        _isShareOverlayMode = true;
        _publish();
      }
      if (_disposed) return;
      isParsing.value = true;
      final url =
          resolved ??
          await TweetUrlExtractor.extractAndResolve(
            rawText,
            httpClient: httpClient,
            logger: logger,
          );
      if (_disposed) return;
      if (url == null) {
        await _report('未找到有效的 X 推文链接', overlay: fromShareOverlay);
        return;
      }
      final tweetInfo = await parser.parse(
        url.tweetId,
        sourceUrl: url.normalizedUrl,
        cancelToken: token,
        fetchSizes: false,
      );
      if (_disposed) return;
      if (tweetInfo.mediaItems.isEmpty) {
        throw const TweetParseException('该推文中未找到可下载的媒体。');
      }
      if (source == 'clipboard_auto' &&
          config.lastAutoHandledKey == url.tweetId) {
        return;
      }
      if (config.autoDownloadHighestQuality) {
        await foregroundServiceBridge.requestNotificationPermission();
        if (_disposed) return;
        final tasks = downloadManager.enqueueHighestQuality(tweetInfo);
        await _report('已加入后台下载 (${tasks.length} 项)', overlay: fromShareOverlay);
      } else {
        final session = PendingPickerSession(
          tweetInfo: tweetInfo,
          fromShareOverlay: fromShareOverlay,
        );
        _activePickerSession = session;
        _publish();
        unawaited(_refreshSizes(session));
      }
      if (source == 'clipboard_auto' || source == 'x_share') {
        await config.setLastAutoHandledKey(url.tweetId);
      }
    } catch (error, stackTrace) {
      if (!_disposed && !token.isCancelled) {
        logger.error(
          _tag,
          '推文处理失败；source = $source。',
          error: error,
          stackTrace: stackTrace,
        );
        _closePicker();
        await _report(
          error is TweetParseException ? error.message : '解析或加入下载失败，请稍后重试。',
          overlay: fromShareOverlay,
        );
      }
    } finally {
      if (identical(_parseCancelToken, token)) _parseCancelToken = null;
      if (!_disposed) isParsing.value = false;
      if (fromShareOverlay && _activePickerSession?.fromShareOverlay != true) {
        await _finishOverlay();
      }
    }
  }

  Future<void> _refreshSizes(PendingPickerSession session) async {
    final token = session._sizeCancelToken;
    try {
      if (!_canRefresh(session)) return;
      final updated = await parser.enrichFileSizes(
        session.tweetNotifier.value,
        cancelToken: token,
      );
      if (_canRefresh(session)) session.tweetNotifier.value = updated;
    } catch (error, stackTrace) {
      if (!token.isCancelled && !_disposed) {
        logger.warn(
          _tag,
          '刷新文件大小失败，保留已有估算值。',
          error: error,
          stackTrace: stackTrace,
        );
      }
    } finally {
      if (_canRefresh(session)) session.isLoadingSizes.value = false;
    }
  }

  bool _canRefresh(PendingPickerSession session) =>
      !_disposed &&
      !session._disposed &&
      !session._sizeCancelToken.isCancelled &&
      identical(_activePickerSession, session);

  Future<void> confirmPickerSelection(
    List<(MediaItem, VideoVariant?)> selections,
  ) {
    final session = _activePickerSession;
    // 权限弹窗出现前即取消 HEAD，不等待入队操作完成。
    session?._cancelSizes();
    final selected = List<(MediaItem, VideoVariant?)>.of(selections);
    return _schedule(() async {
      if (session == null ||
          session._disposed ||
          !identical(_activePickerSession, session)) {
        return;
      }
      try {
        if (selected.isEmpty) {
          await _report('未选择下载媒体', overlay: session.fromShareOverlay);
          return;
        }
        await foregroundServiceBridge.requestNotificationPermission();
        if (_disposed) return;
        final tasks = downloadManager.enqueueSelections(
          tweetInfo: session.tweetNotifier.value,
          selections: selected,
        );
        _closePicker();
        await _report(
          '已加入后台下载 (${tasks.length} 项)',
          overlay: session.fromShareOverlay,
        );
      } finally {
        if (identical(_activePickerSession, session)) _closePicker();
        if (session.fromShareOverlay) await _finishOverlay();
      }
    });
  }

  Future<void> dismissPicker() {
    final session = _activePickerSession;
    session?._cancelSizes();
    return _schedule(() async {
      if (session == null || !identical(_activePickerSession, session)) return;
      try {
        _closePicker();
      } finally {
        if (session.fromShareOverlay) await _finishOverlay();
      }
    });
  }

  void _closePicker() {
    final session = _activePickerSession;
    _activePickerSession = null;
    session?.dispose();
    if (session != null) _publish();
  }

  Future<void> _finishOverlay() async {
    if (!_isShareOverlayMode) return;
    _isShareOverlayMode = false;
    try {
      _publish();
    } finally {
      try {
        await shareBridge.finishShareActivity(eventId: _overlayEventId);
      } catch (error, stackTrace) {
        logger.error(_tag, '关闭分享窗口失败。', error: error, stackTrace: stackTrace);
      }
    }
  }

  Future<void> _report(String message, {required bool overlay}) async {
    if (_disposed) return;
    if (overlay) {
      await storageBridge.showToast(message);
    } else {
      _showMessage(message);
    }
  }

  void _showMessage(String message) {
    if (_disposed) return;
    _statusBannerMessage = message;
    _publish();
    if (_disposed) return;
    try {
      onShowMessage?.call(message);
    } catch (error, stackTrace) {
      logger.warn(_tag, '界面消息回调执行失败。', error: error, stackTrace: stackTrace);
    }
  }

  void _publish() {
    if (!_disposed) notifyListeners();
  }

  /// 串行修改流程状态，大小探测独立并发执行。
  Future<void> _schedule(Future<void> Function() action) {
    if (_disposed) return Future<void>.value();
    final operation = _flowChain.then((_) async {
      if (_disposed) return;
      try {
        await action();
      } catch (error, stackTrace) {
        logger.error(_tag, '应用协调操作失败。', error: error, stackTrace: stackTrace);
        try {
          _showMessage('操作失败，请稍后重试。');
        } finally {
          _closePicker();
          await _finishOverlay();
        }
      }
    });
    _flowChain = operation;
    return operation;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final subscription = _shareSubscription;
    _shareSubscription = null;
    if (subscription != null) {
      unawaited(
        subscription.cancel().catchError((Object error, StackTrace stackTrace) {
          logger.warn(_tag, '取消分享订阅失败。', error: error, stackTrace: stackTrace);
        }),
      );
    }
    _parseCancelToken?.cancel('应用协调器已关闭。');
    _parseCancelToken = null;
    _closePicker();
    unawaited(_finishOverlay());
    onShowMessage = null;
    isParsing.dispose();
    super.dispose();
  }
}
