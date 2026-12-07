import '../data/models/tweet_models.dart';

/// 根据本地下载时间生成文件名，同一实例内自动避免重名。
class FilenameBuilder {
  final Set<String> _allocatedKeys = <String>{};

  /// 用户名只保留英文字母、数字、下划线和连字符。
  String sanitizeUsername(String username) {
    final sanitized = username
        .replaceFirst(RegExp(r'^@+'), '')
        .replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    return sanitized.isEmpty ? 'x_user' : sanitized;
  }

  /// 可注入下载时间；传入 UTC 时间时先转为本地时间。
  String buildFileName({
    required String username,
    required MediaItem mediaItem,
    VideoVariant? variant,
    DateTime? now,
  }) {
    final user = sanitizeUsername(username);
    final time = (now ?? DateTime.now()).toLocal();
    final timestamp =
        '${time.year.toString().padLeft(4, '0')}'
        '${_two(time.month)}${_two(time.day)}_'
        '${_two(time.hour)}${_two(time.minute)}${_two(time.second)}';
    final String label;
    final String extension;
    switch (mediaItem.type) {
      case MediaType.video:
        label = variant?.qualityLabel ?? 'orig';
        extension = 'mp4';
      case MediaType.image:
        final width = mediaItem.width;
        final height = mediaItem.height;
        label = width != null && width > 0 && height != null && height > 0
            ? '${width}x$height'
            : 'orig';
        extension = _imageExtension(mediaItem.originalUrl);
      case MediaType.gif:
        label = 'GIF';
        extension = 'gif';
    }

    final stem = '${user}_${label}_$timestamp';
    var candidate = '$stem.$extension';
    var suffix = 0;
    // 同步分配完整文件名，异步下载任务共用实例时也不会分配重名。
    while (!_allocatedKeys.add(candidate)) {
      candidate = '${stem}_${++suffix}.$extension';
    }
    return candidate;
  }

  /// 全程使用大整数计算雪花时间，最后才转换为 UTC 日期所需的毫秒数。
  static DateTime? tweetCreatedAtFromSnowflake(String tweetId) {
    if (!RegExp(r'^\d+$').hasMatch(tweetId)) return null;
    try {
      final milliseconds =
          (BigInt.parse(tweetId, radix: 10) >> 22) + BigInt.from(1288834974657);
      // 先检查 DateTime 的有效范围，避免超大整数转 int 时被截断。
      if (milliseconds > BigInt.from(8640000000000000)) return null;
      return DateTime.fromMillisecondsSinceEpoch(
        milliseconds.toInt(),
        isUtc: true,
      );
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  static String _imageExtension(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return 'jpg';
    final format = uri.queryParameters['format'];
    if (format != null && RegExp(r'^[a-zA-Z0-9]+$').hasMatch(format)) {
      return format.toLowerCase();
    }
    // 兼容旧图片地址中扩展名后带有的 :orig、:large 等尺寸标记。
    final path = uri.path.split('/').last.split(':').first;
    final match = RegExp(r'\.([a-zA-Z0-9]+)$').firstMatch(path);
    return match?[1]?.toLowerCase() ?? 'jpg';
  }

  static String _two(int value) => value.toString().padLeft(2, '0');
}
