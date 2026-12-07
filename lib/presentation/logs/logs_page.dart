import 'package:material_ui/material_ui.dart';

import '../../core/logger/app_logger.dart';
import '../../data/platform/android_platform_channels.dart';

/// 展示最近日志，并提供导出分享与清理操作。
class LogsPage extends StatefulWidget {
  const LogsPage({
    super.key,
    required this.logger,
    required this.storageBridge,
  });

  final AppLogger logger;
  final StorageBridge storageBridge;

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  String _logs = '';
  String? _readError;
  bool _busy = false;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _refresh() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _loading = true;
    });
    try {
      final logs = await widget.logger.readRecentLogs(maxLines: 500);
      if (!mounted) return;
      setState(() {
        _logs = logs;
        _readError = null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _readError = '日志读取失败，请点击刷新重试。');
      _showMessage('日志读取失败，请稍后重试。');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _loading = false;
        });
      }
    }
  }

  Future<void> _export() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final file = await widget.logger.exportMergedLogFile();
      if (!mounted) return;
      if (file == null) {
        _showMessage('暂无可导出的日志。');
        return;
      }
      // 导出结果可能是空文件，以实际文件内容判断是否可以分享。
      final length = await file.length();
      if (!mounted) return;
      if (length == 0) {
        _showMessage('暂无可导出的日志。');
        return;
      }
      await widget.storageBridge.shareLogFile(filePath: file.path);
    } catch (_) {
      if (!mounted) return;
      _showMessage('日志导出或分享失败，请稍后重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clear() async {
    if (_busy) return;
    // 确认期间也锁定操作，避免重复弹窗或与导出交叉执行。
    setState(() => _busy = true);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('清空日志'),
          content: const Text('确定清空所有运行日志吗？此操作无法撤销。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('清空'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
      await widget.logger.clearLogs();
      if (!mounted) return;
      setState(() {
        _logs = '';
        _readError = null;
      });
      _showMessage('日志已清空。');
    } catch (_) {
      if (!mounted) return;
      _showMessage('日志清空失败，请刷新查看或稍后重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('运行日志'),
      actions: [
        IconButton(
          tooltip: '刷新日志',
          onPressed: _busy ? null : _refresh,
          icon: const Icon(Icons.refresh),
        ),
        IconButton(
          tooltip: '导出并分享日志',
          onPressed: _busy ? null : _export,
          icon: const Icon(Icons.share_outlined),
        ),
        IconButton(
          tooltip: '清空日志',
          onPressed: _busy ? null : _clear,
          icon: const Icon(Icons.delete_outline),
        ),
      ],
    ),
    body: SafeArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_busy) const LinearProgressIndicator(),
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('显示最近 500 行日志，可长按选择并复制。导出时将合并所有保留的日志。'),
          ),
          if (_readError != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Text(
                _readError!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          Expanded(
            child: _logs.trim().isEmpty
                ? Center(
                    child: Text(
                      _loading
                          ? '正在读取日志…'
                          : _readError != null
                          ? '暂时无法显示日志。'
                          : '暂无日志。',
                    ),
                  )
                : Scrollbar(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                      child: SelectableText(
                        _logs,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                          height: 1.5,
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    ),
  );
}
