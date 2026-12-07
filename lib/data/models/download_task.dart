import 'tweet_models.dart';

/// 下载任务的生命周期状态。
enum DownloadTaskStatus {
  queued,
  downloading,
  converting,
  saving,
  completed,
  failed,
  cancelled,
}

const Object _unset = Object();

/// 不可变下载任务；状态更新通过 copyWith 创建新实例。
class DownloadTask {
  const DownloadTask({
    required this.taskId,
    required this.tweetId,
    required this.username,
    required this.mediaItem,
    this.selectedVariant,
    required this.fileName,
    this.status = DownloadTaskStatus.queued,
    this.progress = 0.0,
    this.receivedBytes = 0,
    this.totalBytes,
    this.retryCount = 0,
    this.maxRetries = 3,
    this.savedPath,
    this.errorMessage,
    required this.createdAt,
    required this.updatedAt,
  }) : assert(progress >= 0.0 && progress <= 1.0);

  final String taskId;
  final String tweetId;
  final String username;
  final MediaItem mediaItem;
  final VideoVariant? selectedVariant;
  final String fileName;
  final DownloadTaskStatus status;

  /// 下载进度，范围为 0.0 至 1.0。
  final double progress;
  final int receivedBytes;
  final int? totalBytes;
  final int retryCount;
  final int maxRetries;
  final String? savedPath;
  final String? errorMessage;
  final DateTime createdAt;
  final DateTime updatedAt;

  Map<String, Object?> toJson() {
    Map<String, Object?> variant(VideoVariant value) => {
      'url': value.url,
      'bitrate': value.bitrate,
      'contentType': value.contentType,
      'qualityLabel': value.qualityLabel,
      'isHls': value.isHls,
      'width': value.width,
      'height': value.height,
      'fileSizeBytes': value.fileSizeBytes,
    };
    return {
      'taskId': taskId,
      'tweetId': tweetId,
      'username': username,
      'fileName': fileName,
      'status': status.name,
      'savedPath': savedPath,
      'createdAt': createdAt.toIso8601String(),
      'updatedAt': updatedAt.toIso8601String(),
      'retryCount': retryCount,
      'maxRetries': maxRetries,
      'errorMessage': errorMessage,
      'selectedVariant': selectedVariant == null
          ? null
          : variant(selectedVariant!),
      'media': {
        'id': mediaItem.id,
        'index': mediaItem.index,
        'type': mediaItem.type.name,
        'thumbnailUrl': mediaItem.thumbnailUrl,
        'originalUrl': mediaItem.originalUrl,
        'width': mediaItem.width,
        'height': mediaItem.height,
        'variants': mediaItem.variants.map(variant).toList(),
      },
    };
  }

  factory DownloadTask.fromJson(Map<String, dynamic> data) {
    VideoVariant variant(dynamic raw) {
      final value = Map<String, dynamic>.from(raw as Map);
      return VideoVariant(
        url: value['url'] as String,
        bitrate: value['bitrate'] as int,
        contentType: value['contentType'] as String,
        qualityLabel: value['qualityLabel'] as String,
        isHls: value['isHls'] == true,
        width: value['width'] as int?,
        height: value['height'] as int?,
        fileSizeBytes: value['fileSizeBytes'] as int?,
      );
    }

    final media = Map<String, dynamic>.from(data['media'] as Map);
    return DownloadTask(
      taskId: data['taskId'] as String,
      tweetId: data['tweetId'] as String,
      username: data['username'] as String,
      fileName: data['fileName'] as String,
      status: DownloadTaskStatus.values.byName(data['status'] as String),
      savedPath: data['savedPath'] as String?,
      retryCount: data['retryCount'] as int? ?? 0,
      maxRetries: data['maxRetries'] as int? ?? 3,
      errorMessage: data['errorMessage'] as String?,
      createdAt: DateTime.parse(data['createdAt'] as String),
      updatedAt: DateTime.parse(data['updatedAt'] as String),
      selectedVariant: data['selectedVariant'] == null
          ? null
          : variant(data['selectedVariant']),
      mediaItem: MediaItem(
        id: media['id'] as String,
        index: media['index'] as int,
        type: MediaType.values.byName(media['type'] as String),
        thumbnailUrl: media['thumbnailUrl'] as String,
        originalUrl: media['originalUrl'] as String,
        width: media['width'] as int?,
        height: media['height'] as int?,
        variants: (media['variants'] as List).map(variant).toList(),
      ),
    );
  }

  bool get isActive => switch (status) {
    DownloadTaskStatus.queued ||
    DownloadTaskStatus.downloading ||
    DownloadTaskStatus.converting ||
    DownloadTaskStatus.saving => true,
    _ => false,
  };

  /// 表示状态是否允许重试；重试次数限制由调用方判断。
  bool get canRetry =>
      status == DownloadTaskStatus.failed ||
      status == DownloadTaskStatus.cancelled;

  /// 未传入的字段保持原值，包括 updatedAt。
  ///
  /// 可空字段显式传入 null 时清空，例如 copyWith(errorMessage: null)。
  DownloadTask copyWith({
    String? taskId,
    String? tweetId,
    String? username,
    MediaItem? mediaItem,
    Object? selectedVariant = _unset,
    String? fileName,
    DownloadTaskStatus? status,
    double? progress,
    int? receivedBytes,
    Object? totalBytes = _unset,
    int? retryCount,
    int? maxRetries,
    Object? savedPath = _unset,
    Object? errorMessage = _unset,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return DownloadTask(
      taskId: taskId ?? this.taskId,
      tweetId: tweetId ?? this.tweetId,
      username: username ?? this.username,
      mediaItem: mediaItem ?? this.mediaItem,
      selectedVariant: identical(selectedVariant, _unset)
          ? this.selectedVariant
          : selectedVariant as VideoVariant?,
      fileName: fileName ?? this.fileName,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      receivedBytes: receivedBytes ?? this.receivedBytes,
      totalBytes: identical(totalBytes, _unset)
          ? this.totalBytes
          : totalBytes as int?,
      retryCount: retryCount ?? this.retryCount,
      maxRetries: maxRetries ?? this.maxRetries,
      savedPath: identical(savedPath, _unset)
          ? this.savedPath
          : savedPath as String?,
      errorMessage: identical(errorMessage, _unset)
          ? this.errorMessage
          : errorMessage as String?,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}
