import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter/services.dart';

import 'dart:io';

import 'app_controller.dart';
import 'core/config/app_config.dart';
import 'core/logger/app_logger.dart';
import 'core/network/http_client.dart';
import 'data/parsers/tweet_parser.dart';
import 'data/platform/android_platform_channels.dart';
import 'domain/download_manager.dart';
import 'domain/download_worker.dart';
import 'domain/filename_builder.dart';
import 'domain/gif_converter.dart';
import 'presentation/home/home_page.dart';
import 'presentation/picker/media_picker_sheet.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final logger = AppLogger.instance;
  final config = AppConfig();
  final httpClient = AppHttpClient();
  final parser = FallbackTweetParser(httpClient: httpClient);
  final filenameBuilder = FilenameBuilder();
  final transcoder = GifConverter();
  final storageBridge = AndroidStorageBridge(logger: logger);
  final foregroundServiceBridge = AndroidForegroundServiceBridge(
    logger: logger,
  );
  final shareBridge = AndroidShareBridge(logger: logger);
  final worker = DownloadWorker(
    httpClient: httpClient,
    transcoder: transcoder,
    storageBridge: storageBridge,
    logger: logger,
    tempDirProvider: getTemporaryDirectory,
    refreshTask: (task, token) async {
      final info = await parser.parse(
        task.tweetId,
        cancelToken: token,
        fetchSizes: false,
      );
      final item = info.mediaItems
          .where((item) => item.id == task.mediaItem.id)
          .firstOrNull ??
          info.mediaItems
                .where(
                  (item) =>
                      item.index == task.mediaItem.index &&
                      item.type == task.mediaItem.type,
                )
                .firstOrNull;
      if (item == null) {
        throw const TweetParseException('刷新后未找到对应媒体，请重新解析。');
      }
      final variants = item.variants
          .where(
            (variant) =>
                variant.qualityLabel == task.selectedVariant?.qualityLabel,
          )
          .toList();
      if (task.selectedVariant != null && variants.isEmpty) {
        throw const TweetParseException('刷新后原画质已不可用，请重新选择。');
      }
      return task.copyWith(
        mediaItem: item,
        selectedVariant: variants.isEmpty ? null : variants.first,
      );
    },
  );
  final downloadManager = DownloadManager(
    config: config,
    filenameBuilder: filenameBuilder,
    worker: worker,
    transcoder: transcoder,
    foregroundServiceBridge: foregroundServiceBridge,
    logger: logger,
  );
  final controller = AppController(
    config: config,
    logger: logger,
    httpClient: httpClient,
    parser: parser,
    downloadManager: downloadManager,
    storageBridge: storageBridge,
    foregroundServiceBridge: foregroundServiceBridge,
    shareBridge: shareBridge,
  );

  try {
    if (Platform.isAndroid) {
      config.defaultDownloadDirectory =
          await const MethodChannel('com.xdownloader/storage')
              .invokeMethod<String>('defaultDirectory') ??
          'Download/XDownloader';
    }
    await downloadManager.restoreTasks();
    await worker.recoverTemporaryFiles();
    await controller.initialize();
  } catch (_) {
    _disposeDependencies(controller);
    rethrow;
  }
  runApp(XDownloaderApp(controller: controller));
}

// 组合层拥有这些实例；先停止业务，再释放配置和共享网络客户端。
void _disposeDependencies(AppController controller) {
  controller.dispose();
  controller.downloadManager.dispose();
  controller.config.dispose();
  controller.httpClient.dio.close(force: true);
}

/// 应用入口，同时负责组合层所创建依赖的生命周期。
class XDownloaderApp extends StatefulWidget {
  const XDownloaderApp({super.key, required this.controller});

  final AppController controller;

  @override
  State<XDownloaderApp> createState() => _XDownloaderAppState();
}

class _XDownloaderAppState extends State<XDownloaderApp> {
  final _messengerKey = GlobalKey<ScaffoldMessengerState>();

  @override
  void initState() {
    super.initState();
    widget.controller.onShowMessage = _showMessage;
  }

  @override
  void didUpdateWidget(covariant XDownloaderApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.onShowMessage = null;
      _disposeDependencies(oldWidget.controller);
      widget.controller.onShowMessage = _showMessage;
    }
  }

  void _showMessage(String message) {
    if (!mounted || widget.controller.isShareOverlayMode) return;
    _messengerKey.currentState?.showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  void dispose() {
    widget.controller.onShowMessage = null;
    _disposeDependencies(widget.controller);
    super.dispose();
  }

  ThemeData _theme(Brightness brightness, bool overlay) {
    final scheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF159FDA),
      brightness: brightness,
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: overlay ? Colors.transparent : scheme.surface,
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, child) {
        final overlay = widget.controller.isShareOverlayMode;
        return MaterialApp(
          title: 'XDownloader',
          debugShowCheckedModeBanner: false,
          scaffoldMessengerKey: _messengerKey,
          color: overlay ? Colors.transparent : const Color(0xFF159FDA),
          theme: _theme(Brightness.light, overlay),
          darkTheme: _theme(Brightness.dark, overlay),
          themeMode: ThemeMode.system,
          // 覆盖模式切换时立即更新背景，避免主题动画短暂绘制不透明底色。
          themeAnimationDuration: Duration.zero,
          home: _RootShell(controller: widget.controller),
        );
      },
    );
  }
}

class _RootShell extends StatefulWidget {
  const _RootShell({required this.controller});

  final AppController controller;

  @override
  State<_RootShell> createState() => _RootShellState();
}

class _RootShellState extends State<_RootShell> with WidgetsBindingObserver {
  Timer? _clipboardTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _scheduleClipboardCheck();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _scheduleClipboardCheck();
    } else {
      _clipboardTimer?.cancel();
      _clipboardTimer = null;
    }
  }

  void _scheduleClipboardCheck() {
    _clipboardTimer?.cancel();
    // Android 10+ 需等待窗口获焦后才能读取剪贴板。
    _clipboardTimer = Timer(const Duration(milliseconds: 250), () {
      _clipboardTimer = null;
      if (mounted) {
        unawaited(widget.controller.checkClipboardAutomatically());
      }
    });
  }

  @override
  void dispose() {
    _clipboardTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Widget _picker(PendingPickerSession session) {
    final controller = widget.controller;
    return Stack(
      fit: StackFit.expand,
      children: [
        ModalBarrier(
          color: Colors.black.withValues(alpha: 0.45),
          dismissible: true,
          semanticsLabel: '关闭媒体选择',
          onDismiss: () => unawaited(controller.dismissPicker()),
        ),
        SafeArea(
          bottom: false,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              width: double.infinity,
              child: ValueListenableBuilder<bool>(
                key: ObjectKey(session),
                valueListenable: session.isLoadingSizes,
                builder: (context, loading, child) => MediaPickerSheet(
                  tweetInfo: session.tweetNotifier.value,
                  tweetListenable: session.tweetNotifier,
                  config: controller.config,
                  isLoadingSizes: loading,
                  onClose: () => unawaited(controller.dismissPicker()),
                  onConfirmDownload: (selections) =>
                      unawaited(controller.confirmPickerSelection(selections)),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _overlayBody(PendingPickerSession? session) {
    if (session != null) return _picker(session);
    return ValueListenableBuilder<bool>(
      valueListenable: widget.controller.isParsing,
      builder: (context, parsing, child) => AnimatedBuilder(
        animation: widget.controller.config,
        builder: (context, child) {
          if (!parsing || widget.controller.config.autoDownloadHighestQuality) {
            return const SizedBox.shrink();
          }
          return Center(
            child: Material(
              color: Colors.black.withValues(alpha: 0.65),
              borderRadius: BorderRadius.circular(28),
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 24, vertical: 16),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    ),
                    SizedBox(width: 12),
                    Text('正在解析推文...', style: TextStyle(color: Colors.white)),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final session = controller.activePickerSession;
    return PopScope<void>(
      canPop: session == null,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && controller.activePickerSession != null) {
          unawaited(controller.dismissPicker());
        }
      },
      child: controller.isShareOverlayMode
          ? Scaffold(
              backgroundColor: Colors.transparent,
              body: _overlayBody(session),
            )
          : Stack(
              fit: StackFit.expand,
              children: [
                HomePage(
                  config: controller.config,
                  downloadManager: controller.downloadManager,
                  storageBridge: controller.storageBridge,
                  logger: controller.logger,
                  isParsingListenable: controller.isParsing,
                  onSubmitLink: controller.handleManualInput,
                  onManualPaste: controller.pasteFromClipboardManually,
                ),
                if (session != null) _picker(session),
              ],
            ),
    );
  }
}
