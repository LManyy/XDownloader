import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import '../../core/logger/app_logger.dart';

/// SAF 目录选择结果；原生端返回同名字段组成的映射。
class PickedDirectoryResult {
  const PickedDirectoryResult({
    required this.treeUri,
    required this.displayName,
  });

  final String treeUri;
  final String displayName;
}

/// 分享内容；时间戳为 Unix 纪元起的毫秒数。
class ShareIntentPayload {
  const ShareIntentPayload({
    required this.text,
    required this.fromShareOverlay,
    required this.timestampMs,
  });

  final String text;
  final bool fromShareOverlay;
  final int timestampMs;
}

abstract class StorageBridge {
  Future<String> saveFile({
    required String sourcePath,
    required String fileName,
    required String mimeType,
    String? customTreeUri,
  });

  Future<PickedDirectoryResult?> pickDirectory();

  Future<void> shareLogFile({
    required String filePath,
    String subject = 'XDownloader 运行日志',
  });

  Future<void> showToast(String message);
}

abstract class ForegroundServiceBridge {
  Future<void> updateProgress({
    required int activeCount,
    required int totalCount,
    required int progressPercent,
    required String title,
    required String subtitle,
  });

  Future<void> stopService();

  Future<bool> requestNotificationPermission();
}

abstract class ShareBridge {
  Future<ShareIntentPayload?> consumePendingShare();

  Stream<ShareIntentPayload> get shareEvents;

  Future<void> finishShareActivity({int? eventId});
}

/// 存储通道。可注入通道和日志实例，便于测试。
class AndroidStorageBridge extends _AndroidMethodBridge
    implements StorageBridge {
  AndroidStorageBridge({MethodChannel? channel, AppLogger? logger})
    : super(
        channel ?? const MethodChannel('com.xdownloader/storage'),
        logger ?? AppLogger.instance,
      );

  /// 参数固定包含四个同名键；未指定目录时 customTreeUri 为 null。
  /// 成功返回非空字符串，表示最终展示路径或 URI。
  @override
  Future<String> saveFile({
    required String sourcePath,
    required String fileName,
    required String mimeType,
    String? customTreeUri,
  }) => _invoke<String>(
    'saveFile',
    arguments: <String, Object?>{
      'sourcePath': sourcePath,
      'fileName': fileName,
      'mimeType': mimeType,
      'customTreeUri': customTreeUri,
    },
    decode: (value) {
      if (value is! String || value.isEmpty) {
        throw const FormatException('saveFile 必须返回非空路径或 URI 字符串。');
      }
      return value;
    },
    onUnsupported: () => throw UnsupportedError('保存文件仅支持 Android 平台。'),
  );

  /// 无参数；取消返回 null，否则返回 {treeUri: String, displayName: String}。
  @override
  Future<PickedDirectoryResult?> pickDirectory() =>
      _invoke<PickedDirectoryResult?>(
        'pickDirectory',
        decode: (value) {
          if (value == null) return null;
          final map = _requireMap(value, 'pickDirectory');
          return PickedDirectoryResult(
            treeUri: _requireField<String>(map, 'treeUri'),
            displayName: _requireField<String>(map, 'displayName'),
          );
        },
        onUnsupported: () => null,
      );

  /// 参数为 {filePath: String, subject: String}；无返回数据。
  @override
  Future<void> shareLogFile({
    required String filePath,
    String subject = 'XDownloader 运行日志',
  }) => _invoke<void>(
    'shareLogFile',
    arguments: <String, Object?>{'filePath': filePath, 'subject': subject},
    decode: (_) {},
    onUnsupported: () {},
  );

  /// 参数为 {message: String}；无返回数据。
  @override
  Future<void> showToast(String message) => _invoke<void>(
    'showToast',
    arguments: <String, Object?>{'message': message},
    decode: (_) {},
    onUnsupported: () {},
  );
}

class AndroidForegroundServiceBridge extends _AndroidMethodBridge
    implements ForegroundServiceBridge {
  AndroidForegroundServiceBridge({MethodChannel? channel, AppLogger? logger})
    : super(
        channel ?? const MethodChannel('com.xdownloader/foreground_service'),
        logger ?? AppLogger.instance,
      );

  /// 五个入参按同名键传递，计数和百分比均为整数；无返回数据。
  @override
  Future<void> updateProgress({
    required int activeCount,
    required int totalCount,
    required int progressPercent,
    required String title,
    required String subtitle,
  }) => _invoke<void>(
    'updateProgress',
    arguments: <String, Object?>{
      'activeCount': activeCount,
      'totalCount': totalCount,
      'progressPercent': progressPercent,
      'title': title,
      'subtitle': subtitle,
    },
    decode: (_) {},
    onUnsupported: () {},
  );

  /// 无参数、无返回数据。
  @override
  Future<void> stopService() =>
      _invoke<void>('stopService', decode: (_) {}, onUnsupported: () {});

  /// 无参数；已授权（含无需运行时授权的版本）返回 true，拒绝返回 false。
  /// 非 Android 平台返回 false；原生端必须返回布尔值。
  @override
  Future<bool> requestNotificationPermission() => _invoke<bool>(
    'requestNotificationPermission',
    decode: (value) {
      if (value is! bool) {
        throw const FormatException('通知权限请求必须返回布尔值。');
      }
      return value;
    },
    onUnsupported: () => false,
  );
}

class AndroidShareBridge extends _AndroidMethodBridge implements ShareBridge {
  AndroidShareBridge({
    MethodChannel? channel,
    EventChannel? eventChannel,
    AppLogger? logger,
  }) : _eventChannel =
           eventChannel ?? const EventChannel('com.xdownloader/share_events'),
       super(
         channel ?? const MethodChannel('com.xdownloader/share'),
         logger ?? AppLogger.instance,
       );

  final EventChannel _eventChannel;

  // 惰性创建并复用广播流，避免每次读取属性都重新注册原生事件监听。
  late final Stream<ShareIntentPayload> _shareEvents = _createShareEvents();

  /// 无参数；获取后由原生端清空待处理内容，无待处理内容时返回 null。
  /// 非空结果与事件载荷一致：{text: String, fromShareOverlay: bool,
  /// timestampMs: int}，所有字段必填。
  @override
  Future<ShareIntentPayload?> consumePendingShare() =>
      _invoke<ShareIntentPayload?>(
        'consumePendingShare',
        decode: (value) => value == null ? null : _decodeShare(value),
        onUnsupported: () => null,
      );

  /// 无订阅参数；非 Android 平台返回空广播流。
  /// 通道错误和载荷解析错误记录日志后传给订阅者，不静默丢弃事件。
  @override
  Stream<ShareIntentPayload> get shareEvents => _shareEvents;

  /// 无参数、无返回数据；关闭透明分享 Activity，返回 X。
  @override
  Future<void> finishShareActivity({int? eventId}) => _invoke<void>(
    'finishShareActivity',
    arguments: {'eventId': eventId},
    decode: (_) {},
    onUnsupported: () {},
  );

  Stream<ShareIntentPayload> _createShareEvents() {
    try {
      if (!Platform.isAndroid) {
        return const Stream<ShareIntentPayload>.empty();
      }
      return _eventChannel
          .receiveBroadcastStream()
          .map<ShareIntentPayload>(_decodeShare)
          .handleError((Object error, StackTrace stackTrace) {
            _logFailure(_eventChannel.name, error, stackTrace);
            Error.throwWithStackTrace(error, stackTrace);
          });
    } catch (error, stackTrace) {
      _logFailure(_eventChannel.name, error, stackTrace);
      rethrow;
    }
  }
}

/// 统一平台保护、方法调用和异常日志；不把原生错误伪装成成功结果。
abstract class _AndroidMethodBridge {
  _AndroidMethodBridge(this._channel, this._logger);

  final MethodChannel _channel;
  final AppLogger _logger;

  Future<T> _invoke<T>(
    String method, {
    Map<String, Object?>? arguments,
    required T Function(Object? value) decode,
    required T Function() onUnsupported,
  }) async {
    try {
      if (!Platform.isAndroid) return onUnsupported();
      final value = await _channel.invokeMethod<Object?>(method, arguments);
      return decode(value);
    } catch (error, stackTrace) {
      _logFailure('${_channel.name}/$method', error, stackTrace);
      rethrow;
    }
  }

  void _logFailure(String operation, Object error, StackTrace stackTrace) {
    _logger.error(
      'AndroidPlatformChannels',
      '原生通道调用失败：$operation',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

Map<Object?, Object?> _requireMap(Object? value, String operation) {
  if (value is! Map<Object?, Object?>) {
    throw FormatException('$operation 必须返回字段映射。');
  }
  return value;
}

T _requireField<T>(Map<Object?, Object?> map, String key) {
  final value = map[key];
  if (value is! T) {
    throw FormatException('原生通道字段 $key 缺失或类型不正确，应为 $T。');
  }
  return value;
}

ShareIntentPayload _decodeShare(Object? value) {
  final map = _requireMap(value, '分享载荷');
  return ShareIntentPayload(
    text: _requireField<String>(map, 'text'),
    fromShareOverlay: _requireField<bool>(map, 'fromShareOverlay'),
    timestampMs: _requireField<int>(map, 'timestampMs'),
  );
}
