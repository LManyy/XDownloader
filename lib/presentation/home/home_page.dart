import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/config/app_config.dart';
import '../../core/logger/app_logger.dart';
import '../../data/models/download_task.dart';
import '../../data/models/tweet_models.dart';
import '../../data/platform/android_platform_channels.dart';
import '../../domain/download_manager.dart';
import '../logs/logs_page.dart';
import '../settings/settings_page.dart';

/// 链接解析入口与下载队列监控页面。
class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.config,
    required this.downloadManager,
    required this.storageBridge,
    required this.logger,
    required this.isParsingListenable,
    required this.onSubmitLink,
    required this.onManualPaste,
  });

  final AppConfig config;
  final DownloadManager downloadManager;
  final StorageBridge storageBridge;
  final AppLogger logger;
  final ValueListenable<bool> isParsingListenable;
  final Future<void> Function(String text) onSubmitLink;
  final Future<void> Function() onManualPaste;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final TextEditingController _linkController = TextEditingController();
  final Set<String> _pendingTaskIds = <String>{};
  bool _inputBusy = false;
  bool _savingConfig = false;

  @override
  void dispose() {
    _linkController.dispose();
    super.dispose();
  }

  void _reportError(String message, Object error, StackTrace stackTrace) {
    widget.logger.error(
      'HomePage',
      message,
      error: error,
      stackTrace: stackTrace,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _submit({bool manualPaste = false}) async {
    if (_inputBusy || widget.isParsingListenable.value) return;
    final text = _linkController.text.trim();
    if (!manualPaste && text.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请先输入或粘贴推文链接。')));
      return;
    }
    setState(() => _inputBusy = true);
    try {
      if (manualPaste) {
        // 显式粘贴交由上层强制读取并解析，不使用自动识别的去重逻辑。
        await widget.onManualPaste();
      } else {
        await widget.onSubmitLink(text);
      }
    } catch (error, stackTrace) {
      _reportError(
        manualPaste ? '粘贴或解析失败，请稍后重试。' : '链接解析失败，请检查链接后重试。',
        error,
        stackTrace,
      );
    } finally {
      if (mounted) setState(() => _inputBusy = false);
    }
  }

  Future<void> _setAutoDownload(bool value) async {
    if (_savingConfig) return;
    setState(() => _savingConfig = true);
    try {
      await widget.config.setAutoDownloadHighestQuality(value);
    } catch (error, stackTrace) {
      _reportError('设置保存失败，请稍后重试。', error, stackTrace);
    } finally {
      if (mounted) setState(() => _savingConfig = false);
    }
  }

  Future<void> _taskAction(
    DownloadTask task,
    Future<void> Function() action,
  ) async {
    if (_pendingTaskIds.contains(task.taskId)) return;
    setState(() => _pendingTaskIds.add(task.taskId));
    try {
      await action();
    } catch (error, stackTrace) {
      _reportError('任务操作失败，请稍后重试。', error, stackTrace);
    } finally {
      if (mounted) setState(() => _pendingTaskIds.remove(task.taskId));
    }
  }

  void _clearCompleted() {
    try {
      widget.downloadManager.clearCompleted();
    } catch (error, stackTrace) {
      _reportError('清理已完成记录失败，请稍后重试。', error, stackTrace);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('XDownloader'),
      actions: [
        IconButton(
          tooltip: '运行日志',
          icon: const Icon(Icons.article_outlined),
          onPressed: () => Navigator.of(context).push<void>(
            MaterialPageRoute<void>(
              builder: (_) => LogsPage(
                logger: widget.logger,
                storageBridge: widget.storageBridge,
              ),
            ),
          ),
        ),
        IconButton(
          tooltip: '设置',
          icon: const Icon(Icons.settings_outlined),
          onPressed: () => Navigator.of(context).push<void>(
            MaterialPageRoute<void>(
              builder: (_) => SettingsPage(
                config: widget.config,
                storageBridge: widget.storageBridge,
                logger: widget.logger,
              ),
            ),
          ),
        ),
      ],
    ),
    body: SafeArea(
      child: ListenableBuilder(
        listenable: widget.downloadManager,
        builder: (context, child) {
          final tasks = widget.downloadManager.tasks;
          // 与任务卡片的活跃状态保持一致，计数包含排队中的任务。
          final activeCount = tasks.where((task) => task.isActive).length;
          return CustomScrollView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                sliver: SliverToBoxAdapter(child: _inputCard()),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 8,
                  ),
                  child: Wrap(
                    spacing: 12,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '下载队列',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      Text('活跃 $activeCount / 总计 ${tasks.length}'),
                      if (tasks.any(
                        (task) => task.status == DownloadTaskStatus.completed,
                      ))
                        TextButton(
                          onPressed: _clearCompleted,
                          child: const Text('清理已完成'),
                        ),
                    ],
                  ),
                ),
              ),
              if (tasks.isEmpty)
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  sliver: SliverToBoxAdapter(child: _emptyCard()),
                )
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  sliver: SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (context, index) => _taskCard(tasks[index]),
                      childCount: tasks.length,
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    ),
  );

  Widget _inputCard() => ValueListenableBuilder<bool>(
    valueListenable: widget.isParsingListenable,
    builder: (context, isParsing, child) {
      final busy = isParsing || _inputBusy;
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: _linkController,
                builder: (context, value, child) => TextField(
                  controller: _linkController,
                  keyboardType: TextInputType.url,
                  textInputAction: TextInputAction.go,
                  autocorrect: false,
                  enableSuggestions: false,
                  onSubmitted: busy ? null : (_) => _submit(),
                  decoration: InputDecoration(
                    hintText: '粘贴 X / Twitter 推文链接...',
                    labelText: '推文链接',
                    border: const OutlineInputBorder(),
                    suffixIcon: value.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '清空链接',
                            onPressed: _linkController.clear,
                            icon: const Icon(Icons.clear),
                          ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: busy ? null : () => _submit(manualPaste: true),
                    icon: const Icon(Icons.content_paste),
                    label: const Text('粘贴'),
                  ),
                  FilledButton.icon(
                    onPressed: busy ? null : () => _submit(),
                    icon: const Icon(Icons.link),
                    label: const Text('解析'),
                  ),
                ],
              ),
              if (isParsing) ...[
                const SizedBox(height: 12),
                const LinearProgressIndicator(minHeight: 2),
                const SizedBox(height: 8),
                const Text('正在解析推文媒体...'),
              ],
              const Divider(height: 24),
              ListenableBuilder(
                listenable: widget.config,
                builder: (context, child) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('保存目录：${widget.config.displayDownloadDirectory}'),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FilterChip(
                        label: const Text('自动下载最高画质'),
                        selected: widget.config.autoDownloadHighestQuality,
                        onSelected: _savingConfig ? null : _setAutoDownload,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    },
  );

  Widget _emptyCard() => const Card(
    child: Padding(
      padding: EdgeInsets.all(24),
      child: Column(
        children: [
          Icon(Icons.download_outlined, size: 48),
          SizedBox(height: 12),
          Text('暂无下载任务'),
          SizedBox(height: 8),
          Text(
            '复制推文链接后进入应用，即可自动识别剪贴板中的链接。'
            '也可以点击“粘贴”、输入链接后点击“解析”，或从 X 客户端直接分享至本应用下载。',
            textAlign: TextAlign.center,
          ),
        ],
      ),
    ),
  );

  String _statusText(DownloadTask task) => switch (task.status) {
    DownloadTaskStatus.queued => '排队中',
    DownloadTaskStatus.downloading =>
      '下载中 ${(task.progress * 100).round()}% · '
          '${formatFileSize(task.receivedBytes)} / ${formatFileSize(task.totalBytes)}',
    DownloadTaskStatus.converting => 'GIF 转码中...',
    DownloadTaskStatus.saving => '正在保存...',
    DownloadTaskStatus.completed =>
      task.savedPath == null || task.savedPath!.trim().isEmpty
          ? '已完成'
          : '已完成 · ${task.savedPath}',
    DownloadTaskStatus.failed =>
      '失败（已尝试 ${task.retryCount + 1}/${task.maxRetries}）：'
          '${task.errorMessage?.trim().isNotEmpty == true ? task.errorMessage : '未知原因，请查看运行日志。'}',
    DownloadTaskStatus.cancelled => '已取消',
  };

  Widget _taskCard(DownloadTask task) {
    final busy = _pendingTaskIds.contains(task.taskId);
    final manager = widget.downloadManager;
    return Card(
      key: ValueKey(task.taskId),
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _thumbnail(task.mediaItem),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    task.fileName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    _statusText(task),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: task.status == DownloadTaskStatus.failed
                          ? Theme.of(context).colorScheme.error
                          : Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (task.isActive) ...[
                    const SizedBox(height: 10),
                    LinearProgressIndicator(
                      minHeight: 3,
                      value:
                          task.status == DownloadTaskStatus.downloading &&
                              (task.totalBytes ?? 0) > 0
                          ? task.progress.clamp(0.0, 1.0).toDouble()
                          : null,
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 4),
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (task.isActive)
                  IconButton(
                    tooltip: busy ? '正在处理任务' : '取消下载',
                    onPressed: busy
                        ? null
                        : () => _taskAction(
                            task,
                            () => manager.cancelTask(task.taskId),
                          ),
                    icon: const Icon(Icons.close),
                  ),
                if (task.canRetry)
                  IconButton(
                    tooltip: '重试下载',
                    onPressed: busy
                        ? null
                        : () => _taskAction(
                            task,
                            () => manager.retryTask(task.taskId),
                          ),
                    icon: const Icon(Icons.refresh),
                  ),
                if (!task.isActive)
                  IconButton(
                    tooltip: task.status == DownloadTaskStatus.completed
                        ? '删除记录（保留已保存文件）'
                        : '删除记录',
                    onPressed: busy
                        ? null
                        : () => _taskAction(
                            task,
                            () => manager.removeTask(task.taskId),
                          ),
                    icon: const Icon(Icons.delete_outline),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _thumbnail(MediaItem item) {
    final typeName = switch (item.type) {
      MediaType.image => '图片',
      MediaType.video => '视频',
      MediaType.gif => 'GIF 动图',
    };
    final typeIcon = switch (item.type) {
      MediaType.image => Icons.image_outlined,
      MediaType.video => Icons.play_arrow,
      MediaType.gif => Icons.gif,
    };
    final colors = Theme.of(context).colorScheme;
    final placeholder = ColoredBox(
      color: colors.surfaceContainerHighest,
      child: Center(child: Icon(typeIcon, color: colors.onSurfaceVariant)),
    );
    return Semantics(
      label: '$typeName 缩略图',
      image: true,
      child: ExcludeSemantics(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: SizedBox(
            width: 64,
            height: 64,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (item.thumbnailUrl.trim().isEmpty)
                  placeholder
                else
                  Image.network(
                    item.thumbnailUrl,
                    fit: BoxFit.cover,
                    errorBuilder: (context, error, stackTrace) => placeholder,
                    loadingBuilder: (context, child, progress) =>
                        progress == null ? child : placeholder,
                  ),
                Positioned(
                  right: 2,
                  bottom: 2,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: colors.inverseSurface,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: item.type == MediaType.gif
                          ? Text(
                              'GIF',
                              style: TextStyle(
                                color: colors.onInverseSurface,
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                              ),
                            )
                          : Icon(
                              typeIcon,
                              size: 16,
                              color: colors.onInverseSurface,
                            ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
