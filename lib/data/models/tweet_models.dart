/// 推文媒体类型。
enum MediaType { image, video, gif }

const Object _unset = Object();

/// 格式化字节数；按 1024 进制显示，估算值带有约数前缀。
String formatFileSize(int? bytes, {bool estimated = false}) {
  if (bytes == null || bytes < 0) return '未知大小';

  const units = ['B', 'KB', 'MB', 'GB', 'TB', 'PB', 'EB'];
  var size = bytes.toDouble();
  var unitIndex = 0;
  while (size >= 1024 && unitIndex < units.length - 1) {
    size /= 1024;
    unitIndex++;
  }
  final value = unitIndex == 0 ? bytes.toString() : size.toStringAsFixed(1);
  return '${estimated ? '~' : ''}$value ${units[unitIndex]}';
}

/// 视频的一种画质或播放列表。
class VideoVariant {
  const VideoVariant({
    required this.url,
    required this.bitrate,
    required this.contentType,
    this.width,
    this.height,
    required this.qualityLabel,
    this.fileSizeBytes,
    this.estimatedSizeBytes,
    this.isHls = false,
  });

  final String url;
  final int bitrate;
  final String contentType;
  final int? width;
  final int? height;

  /// 画质标签，例如 1920p、1280p、852p 或 HLS。
  final String qualityLabel;

  /// 通过 HEAD 请求精确获取的字节数。
  final int? fileSizeBytes;

  /// 通过码率乘以时长再除以 8 估算的字节数。
  final int? estimatedSizeBytes;
  final bool isHls;

  int? get displaySizeBytes => fileSizeBytes ?? estimatedSizeBytes;

  bool get isEstimatedSize =>
      fileSizeBytes == null && estimatedSizeBytes != null;

  /// 未传入的字段保持原值，可空字段显式传入 null 时清空。
  VideoVariant copyWith({
    String? url,
    int? bitrate,
    String? contentType,
    Object? width = _unset,
    Object? height = _unset,
    String? qualityLabel,
    Object? fileSizeBytes = _unset,
    Object? estimatedSizeBytes = _unset,
    bool? isHls,
  }) {
    return VideoVariant(
      url: url ?? this.url,
      bitrate: bitrate ?? this.bitrate,
      contentType: contentType ?? this.contentType,
      width: identical(width, _unset) ? this.width : width as int?,
      height: identical(height, _unset) ? this.height : height as int?,
      qualityLabel: qualityLabel ?? this.qualityLabel,
      fileSizeBytes: identical(fileSizeBytes, _unset)
          ? this.fileSizeBytes
          : fileSizeBytes as int?,
      estimatedSizeBytes: identical(estimatedSizeBytes, _unset)
          ? this.estimatedSizeBytes
          : estimatedSizeBytes as int?,
      isHls: isHls ?? this.isHls,
    );
  }
}

/// 推文中的单个媒体，列表通过防御性复制保持不可变。
class MediaItem {
  MediaItem({
    required this.id,
    required this.index,
    required this.type,
    required this.thumbnailUrl,
    required this.originalUrl,
    this.width,
    this.height,
    this.durationMs,
    List<VideoVariant> variants = const [],
    this.selectedVariantIndex = 0,
    this.fileSizeBytes,
    this.estimatedSizeBytes,
  }) : variants = List<VideoVariant>.unmodifiable(
         List<VideoVariant>.of(variants)
           ..sort((a, b) => b.bitrate.compareTo(a.bitrate)),
       );

  final String id;

  /// 在推文内的序号，范围为 0 至 3。
  final int index;
  final MediaType type;
  final String thumbnailUrl;

  /// 图片原图地址，或视频最高画质、默认画质地址。
  final String originalUrl;
  final int? width;
  final int? height;
  final int? durationMs;

  /// 视频或动图的变体，按码率降序排列。
  final List<VideoVariant> variants;

  /// 排序后的变体索引，默认选择最高画质。
  final int selectedVariantIndex;

  /// 图片或默认变体的精确字节数。
  final int? fileSizeBytes;
  final int? estimatedSizeBytes;

  /// 无变体或索引越界时返回 null。
  VideoVariant? get selectedVariant =>
      selectedVariantIndex >= 0 && selectedVariantIndex < variants.length
      ? variants[selectedVariantIndex]
      : null;

  VideoVariant? get highestVariant => variants.isEmpty ? null : variants.first;

  /// 优先使用当前选中变体的大小，避免显示其他画质的大小。
  int? get displaySizeBytes {
    final variant = selectedVariant;
    return variant != null
        ? variant.displaySizeBytes
        : fileSizeBytes ?? estimatedSizeBytes;
  }

  bool get isEstimatedSize {
    final variant = selectedVariant;
    return variant != null
        ? variant.isEstimatedSize
        : fileSizeBytes == null && estimatedSizeBytes != null;
  }

  /// 未传入的字段保持原值，可空字段显式传入 null 时清空。
  MediaItem copyWith({
    String? id,
    int? index,
    MediaType? type,
    String? thumbnailUrl,
    String? originalUrl,
    Object? width = _unset,
    Object? height = _unset,
    Object? durationMs = _unset,
    List<VideoVariant>? variants,
    int? selectedVariantIndex,
    Object? fileSizeBytes = _unset,
    Object? estimatedSizeBytes = _unset,
  }) {
    return MediaItem(
      id: id ?? this.id,
      index: index ?? this.index,
      type: type ?? this.type,
      thumbnailUrl: thumbnailUrl ?? this.thumbnailUrl,
      originalUrl: originalUrl ?? this.originalUrl,
      width: identical(width, _unset) ? this.width : width as int?,
      height: identical(height, _unset) ? this.height : height as int?,
      durationMs: identical(durationMs, _unset)
          ? this.durationMs
          : durationMs as int?,
      variants: variants ?? this.variants,
      selectedVariantIndex: selectedVariantIndex ?? this.selectedVariantIndex,
      fileSizeBytes: identical(fileSizeBytes, _unset)
          ? this.fileSizeBytes
          : fileSizeBytes as int?,
      estimatedSizeBytes: identical(estimatedSizeBytes, _unset)
          ? this.estimatedSizeBytes
          : estimatedSizeBytes as int?,
    );
  }
}

/// 解析后的推文信息。
class TweetInfo {
  TweetInfo({
    required this.tweetId,
    required this.username,
    required this.displayName,
    required this.text,
    this.createdAt,
    required this.sourceUrl,
    required this.parserEngine,
    required List<MediaItem> mediaItems,
  }) : mediaItems = List<MediaItem>.unmodifiable(mediaItems);

  final String tweetId;

  /// 用户名，不含 @。
  final String username;
  final String displayName;
  final String text;

  /// 发推时间，可由接口字段或雪花算法标识反推。
  final DateTime? createdAt;
  final String sourceUrl;

  /// 解析引擎名称：syndication 或 fxtwitter。
  final String parserEngine;
  final List<MediaItem> mediaItems;

  bool get isSingleVideo =>
      mediaItems.length == 1 && mediaItems.first.type == MediaType.video;

  /// 未传入的字段保持原值，createdAt 显式传入 null 时清空。
  TweetInfo copyWith({
    String? tweetId,
    String? username,
    String? displayName,
    String? text,
    Object? createdAt = _unset,
    String? sourceUrl,
    String? parserEngine,
    List<MediaItem>? mediaItems,
  }) {
    return TweetInfo(
      tweetId: tweetId ?? this.tweetId,
      username: username ?? this.username,
      displayName: displayName ?? this.displayName,
      text: text ?? this.text,
      createdAt: identical(createdAt, _unset)
          ? this.createdAt
          : createdAt as DateTime?,
      sourceUrl: sourceUrl ?? this.sourceUrl,
      parserEngine: parserEngine ?? this.parserEngine,
      mediaItems: mediaItems ?? this.mediaItems,
    );
  }
}
