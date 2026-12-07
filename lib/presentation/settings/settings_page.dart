import 'package:material_ui/material_ui.dart';

import '../../core/config/app_config.dart';
import '../../core/logger/app_logger.dart';
import '../../data/platform/android_platform_channels.dart';
import '../logs/logs_page.dart';

/// 下载行为、保存位置与诊断设置。
class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.config,
    required this.storageBridge,
    required this.logger,
  });

  final AppConfig config;
  final StorageBridge storageBridge;
  final AppLogger logger;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  bool _saving = false;

  Future<void> _save(Future<void> Function() action) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await action();
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('设置保存失败，请稍后重试。')),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _pickDirectory() => _save(() async {
    final config = widget.config;
    final result = await widget.storageBridge.pickDirectory();
    if (!mounted || result == null) return;
    final oldUri = config.customTreeUri;
    final oldName = config.customDirectoryDisplayName;
    await config.setCustomTreeUri(result.treeUri);
    try {
      await config.setCustomDirectoryDisplayName(result.displayName);
    } catch (_) {
      // 两项配置分别持久化；第二项失败时尝试恢复原目录。
      await config.setCustomTreeUri(oldUri);
      await config.setCustomDirectoryDisplayName(oldName);
      rethrow;
    }
  });

  Widget _section(String title, List<Widget> children) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Text(
            title,
            style: Theme.of(context).textTheme.titleSmall?.copyWith(
              color: Theme.of(context).colorScheme.primary,
            ),
          ),
        ),
        Card(child: Column(children: children)),
      ],
    ),
  );

  Widget _stepper({
    required String title,
    required String description,
    required int value,
    required int minimum,
    required int maximum,
    required String unit,
    required Future<void> Function(int) onChanged,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Column(
      children: [
        ListTile(title: Text(title), subtitle: Text(description)),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            IconButton(
              tooltip: '减少$title',
              onPressed: _saving || value <= minimum
                  ? null
                  : () => _save(() => onChanged(value - 1)),
              icon: const Icon(Icons.remove),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text('$value $unit'),
            ),
            IconButton(
              tooltip: '增加$title',
              onPressed: _saving || value >= maximum
                  ? null
                  : () => _save(() => onChanged(value + 1)),
              icon: const Icon(Icons.add),
            ),
          ],
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('设置')),
    body: SafeArea(
      child: ListenableBuilder(
        listenable: widget.config,
        builder: (context, child) {
          final config = widget.config;
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (_saving) const LinearProgressIndicator(),
              _section('下载行为', [
                SwitchListTile(
                  title: const Text('自动下载最高画质'),
                  subtitle: const Text(
                    '解析 X 链接或从 X 分享时跳过选择弹窗，自动按最高画质后台下载',
                  ),
                  value: config.autoDownloadHighestQuality,
                  onChanged: _saving
                      ? null
                      : (value) => _save(
                          () => config.setAutoDownloadHighestQuality(value),
                        ),
                ),
                _stepper(
                  title: '并发下载数量',
                  description: '同时下载 1–6 个任务，默认 3 个。',
                  value: config.maxConcurrentDownloads,
                  minimum: 1,
                  maximum: 6,
                  unit: '个',
                  onChanged: config.setMaxConcurrentDownloads,
                ),
              ]),
              _section('保存位置', [
                ListTile(
                  title: const Text('当前目录'),
                  subtitle: Text(config.displayDownloadDirectory),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: _saving ? null : _pickDirectory,
                        icon: const Icon(Icons.folder_open),
                        label: const Text('选择目录'),
                      ),
                      if (config.customTreeUri != null ||
                          config.customDirectoryDisplayName != null)
                        TextButton(
                          onPressed: _saving
                              ? null
                              : () => _save(config.resetCustomDirectory),
                          child: const Text('恢复默认'),
                        ),
                    ],
                  ),
                ),
              ]),
              _section('GIF 转码', [
                _stepper(
                  title: 'GIF 帧率上限',
                  description: '可设置为 10–24 fps，默认 15 fps。较高帧率会增大文件体积。',
                  value: config.gifMaxFps,
                  minimum: 10,
                  maximum: 24,
                  unit: 'fps',
                  onChanged: config.setGifMaxFps,
                ),
              ]),
              _section('诊断与日志', [
                ListTile(
                  leading: const Icon(Icons.article_outlined),
                  title: const Text('查看与导出日志'),
                  subtitle: const Text('查看最近日志、导出分享或清空日志。'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push<void>(
                    MaterialPageRoute<void>(
                      builder: (_) => LogsPage(
                        logger: widget.logger,
                        storageBridge: widget.storageBridge,
                      ),
                    ),
                  ),
                ),
              ]),
            ],
          );
        },
      ),
    ),
  );
}
