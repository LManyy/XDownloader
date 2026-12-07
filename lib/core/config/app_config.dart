import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 应用配置；所有变更均在持久化成功后生效。
class AppConfig extends ChangeNotifier {
  bool _autoDownloadHighestQuality = false;
  int _maxConcurrentDownloads = 3;
  String? _customTreeUri;
  String? _customDirectoryDisplayName;
  int _gifMaxFps = 15;
  String? _lastAutoHandledKey;
  String defaultDownloadDirectory = 'Download/XDownloader';
  Future<void> _changeChain = Future<void>.value();

  bool get autoDownloadHighestQuality => _autoDownloadHighestQuality;
  int get maxConcurrentDownloads => _maxConcurrentDownloads;
  String? get customTreeUri => _customTreeUri;
  String? get customDirectoryDisplayName => _customDirectoryDisplayName;
  int get gifMaxFps => _gifMaxFps;
  String? get lastAutoHandledKey => _lastAutoHandledKey;

  String get displayDownloadDirectory =>
      (customDirectoryDisplayName != null &&
          customDirectoryDisplayName!.isNotEmpty)
      ? customDirectoryDisplayName!
      : defaultDownloadDirectory;

  /// 加载时修正历史版本或外部写入的越界配置。
  Future<void> load() => _enqueue(() async {
    final preferences = await SharedPreferences.getInstance();
    _autoDownloadHighestQuality =
        preferences.getBool('autoDownloadHighestQuality') ?? false;
    _maxConcurrentDownloads =
        (preferences.getInt('maxConcurrentDownloads') ?? 3).clamp(1, 6);
    _customTreeUri = preferences.getString('customTreeUri');
    _customDirectoryDisplayName = preferences.getString(
      'customDirectoryDisplayName',
    );
    _gifMaxFps = (preferences.getInt('gifMaxFps') ?? 15).clamp(10, 24);
    _lastAutoHandledKey = preferences.getString('lastAutoHandledKey');
    notifyListeners();
  });

  Future<void> setAutoDownloadHighestQuality(bool value) => _save(
    'autoDownloadHighestQuality',
    value,
    () => _autoDownloadHighestQuality = value,
  );

  Future<void> setMaxConcurrentDownloads(int value) async {
    if (value < 1 || value > 6) {
      throw RangeError.range(
        value,
        1,
        6,
        'maxConcurrentDownloads',
        '同时下载数量须为 1 至 6。',
      );
    }
    await _save(
      'maxConcurrentDownloads',
      value,
      () => _maxConcurrentDownloads = value,
    );
  }

  Future<void> setCustomTreeUri(String? value) =>
      _save('customTreeUri', value, () => _customTreeUri = value);

  Future<void> setCustomDirectoryDisplayName(String? value) => _save(
    'customDirectoryDisplayName',
    value,
    () => _customDirectoryDisplayName = value,
  );

  Future<void> setGifMaxFps(int value) async {
    if (value < 10 || value > 24) {
      throw RangeError.range(value, 10, 24, 'gifMaxFps', 'GIF 帧率须为 10 至 24。');
    }
    await _save('gifMaxFps', value, () => _gifMaxFps = value);
  }

  Future<void> setLastAutoHandledKey(String? value) =>
      _save('lastAutoHandledKey', value, () => _lastAutoHandledKey = value);

  Future<void> resetCustomDirectory() => _enqueue(() async {
    final preferences = await SharedPreferences.getInstance();
    final oldUri = preferences.getString('customTreeUri');
    _requireSaved(await preferences.remove('customTreeUri'));
    try {
      _requireSaved(await preferences.remove('customDirectoryDisplayName'));
    } catch (_) {
      // 第二项写入失败时恢复第一项，避免目录和展示名称不一致。
      _requireSaved(
        oldUri == null
            ? await preferences.remove('customTreeUri')
            : await preferences.setString('customTreeUri', oldUri),
      );
      rethrow;
    }
    _customTreeUri = null;
    _customDirectoryDisplayName = null;
    notifyListeners();
  });

  Future<void> _save(String key, Object? value, VoidCallback apply) =>
      _enqueue(() async {
        final preferences = await SharedPreferences.getInstance();
        final saved = switch (value) {
          null => await preferences.remove(key),
          bool value => await preferences.setBool(key, value),
          int value => await preferences.setInt(key, value),
          String value => await preferences.setString(key, value),
          _ => throw ArgumentError('不支持的配置值类型。'),
        };
        _requireSaved(saved);
        apply();
        notifyListeners();
      });

  void _requireSaved(bool saved) {
    if (!saved) {
      throw StateError('无法保存应用配置，请稍后重试。');
    }
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final operation = _changeChain.then((_) => action());
    // 单次失败仍返回给调用方，但不阻塞后续配置操作。
    _changeChain = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operation;
  }
}
