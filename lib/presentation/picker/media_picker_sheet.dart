import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/config/app_config.dart';
import '../../data/models/tweet_models.dart';

/// 下载选择：图片的清晰度为 null，视频和动图携带所选变体。
typedef MediaPickerSelections = List<(MediaItem, VideoVariant?)>;

/// 画质与混合媒体选择弹窗，可放入 showModalBottomSheet 中使用。
///
/// 传入 tweetListenable 后以其当前值为准；仅更新大小时保留勾选、
/// 清晰度和网格滚动位置。父组件也可直接更新 tweetInfo。
class MediaPickerSheet extends StatefulWidget {
  const MediaPickerSheet({
    super.key,
    required this.tweetInfo,
    required this.config,
    this.isLoadingSizes = false,
    this.tweetListenable,
    required this.onClose,
    required this.onConfirmDownload,
  });

  final TweetInfo tweetInfo;
  final AppConfig config;
  final bool isLoadingSizes;
  final ValueListenable<TweetInfo>? tweetListenable;
  final VoidCallback onClose;
  final void Function(MediaPickerSelections selections) onConfirmDownload;

  @override
  State<MediaPickerSheet> createState() => _MediaPickerSheetState();
}

class _MediaPickerSheetState extends State<MediaPickerSheet> {
  static const _blue = Color(0xFF159FDA);
  static const _downloadBlue = Color(0xFF9DDBEE);
  final Set<String> _selected = <String>{};
  final Map<String, String> _variantUrls = <String, String>{};
  late TweetInfo _tweet;
  bool _savingConfig = false;

  String _mediaKey(MediaItem item) => 'media:${item.index}:${item.id}';

  List<String> _keys(TweetInfo tweet) => tweet.isSingleVideo
      ? tweet.mediaItems.first.variants.map((variant) => variant.url).toList()
      : tweet.mediaItems.map(_mediaKey).toList();

  @override
  void initState() {
    super.initState();
    _tweet = widget.tweetListenable?.value ?? widget.tweetInfo;
    _selectDefaults();
    widget.tweetListenable?.addListener(_onTweetChanged);
  }

  @override
  void didUpdateWidget(covariant MediaPickerSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tweetListenable != widget.tweetListenable) {
      oldWidget.tweetListenable?.removeListener(_onTweetChanged);
      widget.tweetListenable?.addListener(_onTweetChanged);
    }
    _updateTweet(widget.tweetListenable?.value ?? widget.tweetInfo);
  }

  @override
  void dispose() {
    widget.tweetListenable?.removeListener(_onTweetChanged);
    super.dispose();
  }

  void _onTweetChanged() {
    setState(() => _updateTweet(widget.tweetListenable!.value));
  }

  void _selectDefaults() {
    _selected.clear();
    _variantUrls.clear();
    final keys = _keys(_tweet);
    if (_tweet.isSingleVideo) {
      if (keys.isNotEmpty) _selected.add(keys.first);
    } else {
      _selected.addAll(keys);
    }
  }

  void _updateTweet(TweetInfo next) {
    final previous = _tweet;
    final oldKeys = _keys(previous).toSet();
    _tweet = next;
    if (previous.tweetId != next.tweetId ||
        previous.isSingleVideo != next.isSingleVideo) {
      _selectDefaults();
      return;
    }

    final nextKeys = _keys(next).toSet();
    _selected.retainAll(nextKeys);
    if (next.isSingleVideo) {
      // 首次异步获得清晰度时默认选最高画质；不覆盖用户主动取消。
      if (oldKeys.isEmpty && nextKeys.isNotEmpty) {
        _selected.add(nextKeys.first);
      }
    } else {
      _selected.addAll(nextKeys.difference(oldKeys));
    }
    final mediaKeys = next.mediaItems.map(_mediaKey).toSet();
    _variantUrls.removeWhere((key, _) => !mediaKeys.contains(key));
  }

  VideoVariant? _variantFor(MediaItem item) {
    if (item.type == MediaType.image || item.variants.isEmpty) return null;
    final url = _variantUrls[_mediaKey(item)];
    for (final variant in item.variants) {
      if (variant.url == url) return variant;
    }
    return item.selectedVariant ?? item.highestVariant;
  }

  void _toggle(String key) {
    setState(() {
      if (!_selected.remove(key)) _selected.add(key);
    });
  }

  void _toggleAll() {
    final keys = _keys(_tweet);
    setState(() {
      if (keys.isNotEmpty && keys.every(_selected.contains)) {
        _selected.clear();
      } else {
        _selected.addAll(keys);
      }
    });
  }

  MediaPickerSelections _selections() {
    if (_tweet.isSingleVideo) {
      final item = _tweet.mediaItems.first;
      return [
        for (final variant in item.variants)
          if (_selected.contains(variant.url)) (item, variant),
      ];
    }
    return [
      for (final item in _tweet.mediaItems)
        if (_selected.contains(_mediaKey(item))) (item, _variantFor(item)),
    ];
  }

  Future<void> _setAutoDownload(bool value) async {
    setState(() => _savingConfig = true);
    try {
      await widget.config.setAutoDownloadHighestQuality(value);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(const SnackBar(content: Text('设置保存失败，请重试')));
      }
    } finally {
      if (mounted) setState(() => _savingConfig = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final keys = _keys(_tweet);
    final allSelected = keys.isNotEmpty && keys.every(_selected.contains);
    final count = _selections().length;
    final username = _tweet.username.replaceFirst(RegExp(r'^@'), '');

    return LayoutBuilder(
      builder: (context, constraints) => SizedBox(
        height: constraints.constrainHeight(
          MediaQuery.sizeOf(context).height * 0.88,
        ),
        child: Material(
          color: theme.colorScheme.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          clipBehavior: Clip.antiAlias,
          child: SafeArea(
            top: false,
            minimum: const EdgeInsets.only(bottom: 12),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
                  child: Row(
                    children: [
                      Semantics(
                        checked: allSelected,
                        child: TextButton.icon(
                          onPressed: keys.isEmpty ? null : _toggleAll,
                          style: TextButton.styleFrom(
                            foregroundColor: theme.colorScheme.onSurface,
                            minimumSize: const Size(88, 48),
                          ),
                          icon: Icon(
                            allSelected
                                ? Icons.check_circle_rounded
                                : Icons.circle_outlined,
                            color: allSelected ? _blue : null,
                            size: 26,
                          ),
                          label: const Text('全部'),
                        ),
                      ),
                      const Spacer(),
                      IconButton(
                        onPressed: widget.onClose,
                        tooltip: '关闭',
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '${username.isEmpty ? '' : '@$username · '}'
                      '${_tweet.mediaItems.length} 个媒体'
                      '${_tweet.isSingleVideo ? ' · ${keys.length} 档画质' : ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: keys.isEmpty
                      ? Center(
                          child: Text(
                            _tweet.isSingleVideo ? '暂无可用画质' : '暂无可下载媒体',
                            style: theme.textTheme.bodyMedium,
                          ),
                        )
                      : GridView.builder(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                          gridDelegate:
                              const SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: 3,
                                crossAxisSpacing: 4,
                                mainAxisSpacing: 4,
                                childAspectRatio: 0.75,
                              ),
                          itemCount: keys.length,
                          itemBuilder: (context, index) {
                            final item = _tweet.isSingleVideo
                                ? _tweet.mediaItems.first
                                : _tweet.mediaItems[index];
                            final variant = _tweet.isSingleVideo
                                ? item.variants[index]
                                : _variantFor(item);
                            return _card(item, variant, keys[index]);
                          },
                        ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: ListenableBuilder(
                    listenable: widget.config,
                    builder: (context, _) => Row(
                      children: [
                        Expanded(
                          child: Text(
                            '自动下载最高画质',
                            style: theme.textTheme.bodyMedium,
                          ),
                        ),
                        Switch(
                          value: widget.config.autoDownloadHighestQuality,
                          onChanged: _savingConfig ? null : _setAutoDownload,
                          activeTrackColor: _blue,
                        ),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                  child: SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: count == 0
                          ? null
                          : () => widget.onConfirmDownload(_selections()),
                      style: FilledButton.styleFrom(
                        backgroundColor: _downloadBlue,
                        foregroundColor: const Color(0xFF123B4A),
                        minimumSize: const Size.fromHeight(48),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      icon: const Icon(Icons.download_rounded),
                      label: Text('下载 ($count)'),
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

  Widget _card(MediaItem item, VideoVariant? variant, String key) {
    final selected = _selected.contains(key);
    final bytes =
        variant?.displaySizeBytes ??
        (variant == null
            ? item.fileSizeBytes ?? item.estimatedSizeBytes
            : null);
    final estimated = variant != null
        ? variant.isEstimatedSize
        : item.fileSizeBytes == null && item.estimatedSizeBytes != null;
    final size = bytes == null || bytes < 0
        ? (widget.isLoadingSizes ? '获取中...' : '未知大小')
        : formatFileSize(bytes, estimated: estimated);
    final quality = variant?.qualityLabel ?? '原画';
    final label = switch (item.type) {
      MediaType.video => quality,
      MediaType.gif => 'GIF',
      MediaType.image =>
        item.width != null &&
                item.height != null &&
                item.width! > 0 &&
                item.height! > 0
            ? '${item.width}×${item.height}'
            : '原图',
    };

    return Semantics(
      key: ValueKey(key),
      label: '第 ${item.index + 1} 个媒体，$label，$size',
      selected: selected,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Stack(
          fit: StackFit.expand,
          children: [
            _thumbnail(item.thumbnailUrl),
            // 图片与底部菜单各自处理点击，切换画质不会改变勾选。
            Positioned.fill(
              child: Material(
                type: MaterialType.transparency,
                child: InkWell(
                  onTap: () => _toggle(key),
                  child: Center(
                    child: selected
                        ? Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: _blue,
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.white, width: 2),
                            ),
                            child: const Icon(
                              Icons.check_rounded,
                              size: 25,
                              color: Colors.white,
                            ),
                          )
                        : null,
                  ),
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: IgnorePointer(
                child: Semantics(
                  liveRegion: widget.isLoadingSizes,
                  child: _overlay(Text(size, maxLines: 1)),
                ),
              ),
            ),
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child:
                  !_tweet.isSingleVideo &&
                      item.type == MediaType.video &&
                      item.variants.isNotEmpty
                  ? PopupMenuButton<String>(
                      tooltip: '选择视频画质',
                      initialValue: variant?.url,
                      onSelected: (url) {
                        if (!mounted) return;
                        // 菜单打开期间可能收到新的媒体列表，忽略过期选项。
                        for (final current in _tweet.mediaItems) {
                          if (_mediaKey(current) == _mediaKey(item) &&
                              current.variants.any((v) => v.url == url)) {
                            setState(() => _variantUrls[_mediaKey(item)] = url);
                            break;
                          }
                        }
                      },
                      itemBuilder: (context) => [
                        for (final option in item.variants)
                          CheckedPopupMenuItem<String>(
                            value: option.url,
                            checked: option.url == variant?.url,
                            child: Text(
                              '${option.qualityLabel} · '
                              '${option.displaySizeBytes == null ? (widget.isLoadingSizes ? '获取中...' : '未知大小') : formatFileSize(option.displaySizeBytes, estimated: option.isEstimatedSize)}',
                            ),
                          ),
                      ],
                      child: _bottomLabel(item, label, dropdown: true),
                    )
                  : IgnorePointer(child: _bottomLabel(item, label)),
            ),
            if (selected)
              Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: _blue, width: 1.5),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _bottomLabel(MediaItem item, String label, {bool dropdown = false}) {
    return _overlay(
      Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (item.type == MediaType.video)
            const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 18),
          Flexible(
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          if (dropdown)
            const Icon(Icons.arrow_drop_down, color: Colors.white, size: 18),
        ],
      ),
      minimumHeight: dropdown ? 40 : 28,
    );
  }

  Widget _overlay(Widget child, {double minimumHeight = 26}) {
    return Container(
      constraints: BoxConstraints(minHeight: minimumHeight),
      padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 4),
      color: const Color(0x88000000),
      alignment: Alignment.center,
      child: DefaultTextStyle(
        style: const TextStyle(color: Colors.white, fontSize: 12),
        textAlign: TextAlign.center,
        overflow: TextOverflow.ellipsis,
        child: child,
      ),
    );
  }

  Widget _thumbnail(String url) {
    final placeholder = ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: const Center(child: Icon(Icons.image_outlined, size: 28)),
    );
    if (url.trim().isEmpty) return placeholder;
    return Image.network(
      url,
      fit: BoxFit.cover,
      gaplessPlayback: true,
      excludeFromSemantics: true,
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) =>
          frame != null || wasSynchronouslyLoaded ? child : placeholder,
      errorBuilder: (context, error, stackTrace) => placeholder,
    );
  }
}
