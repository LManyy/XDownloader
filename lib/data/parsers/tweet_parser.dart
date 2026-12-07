import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../core/logger/app_logger.dart';
import '../../core/network/http_client.dart';
import '../../domain/filename_builder.dart';
import '../models/tweet_models.dart';

/// 可直接展示给用户的推文解析错误。
class TweetParseException implements Exception {
  const TweetParseException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 部分媒体有效时仍标记为失败，让回退链先寻找完整结果。
class _PartialTweetParseException extends TweetParseException {
  const _PartialTweetParseException(super.message, this.info);

  final TweetInfo info;
}

/// 独立引擎接口，后续引擎可直接加入回退链。
abstract class TweetParser {
  String get engineName;

  Future<TweetInfo> parse(
    String tweetId, {
    String? sourceUrl,
    CancelToken? cancelToken,
  });
}

class SyndicationTweetParser implements TweetParser {
  SyndicationTweetParser({AppHttpClient? httpClient})
    : httpClient = httpClient ?? AppHttpClient();

  final AppHttpClient httpClient;

  @override
  String get engineName => 'syndication';

  /// 按 IEEE 754 舍入区间输出最短的 36 进制小数，按浮点精度生成所需位数。
  static String computeToken(String tweetId) {
    _validateId(tweetId);
    final value = (double.parse(tweetId) / 1e15) * math.pi;
    if (!value.isFinite || value <= 0) {
      throw const TweetParseException('推文编号无效，请检查链接后重试。');
    }
    const digits = '0123456789abcdefghijklmnopqrstuvwxyz';
    var integer = BigInt.from(value.truncateToDouble());
    var fraction = value - value.truncateToDouble();
    // 相邻浮点数间距的一半决定可回读为同一个 double 的舍入区间。
    final bits = ByteData(8)..setFloat64(0, value, Endian.big);
    bits.setUint64(0, bits.getUint64(0, Endian.big) + 1, Endian.big);
    var delta = math.max(
      (bits.getFloat64(0, Endian.big) - value) / 2,
      double.minPositive,
    );
    final fractionalDigits = <int>[];
    for (var i = 0; fraction >= delta && i < 1100; i++) {
      fraction *= 36;
      delta *= 36;
      final digit = fraction.floor();
      fractionalDigits.add(digit);
      fraction -= digit;
      if (fraction > 0.5 && fraction + delta > 1) {
        var cursor = fractionalDigits.length - 1;
        while (cursor >= 0 && fractionalDigits[cursor] == 35) {
          fractionalDigits[cursor--] = 0;
        }
        if (cursor < 0) {
          integer += BigInt.one;
        } else {
          fractionalDigits[cursor]++;
        }
        break;
      }
    }
    final encoded =
        '${integer.toRadixString(36)}.'
        '${fractionalDigits.map((digit) => digits[digit]).join()}';
    return encoded.replaceAll(RegExp(r'(0+|\.)'), '');
  }

  @override
  Future<TweetInfo> parse(
    String tweetId, {
    String? sourceUrl,
    CancelToken? cancelToken,
  }) async {
    final token = computeToken(tweetId);
    final data = await _request(
      httpClient,
      'https://cdn.syndication.twimg.com/tweet-result',
      queryParameters: {'id': tweetId, 'lang': 'en', 'token': token},
      cancelToken: cancelToken,
    );
    final video = _map(data['video']);
    final media = _parseMediaSources(
      _list(data['mediaDetails']),
      [
        for (final photo in _list(data['photos']))
          {..._map(photo), 'type': 'photo'},
        if (video.isNotEmpty) {
          ...video,
          'type': video['type'] ?? 'video',
          'variants': video['variants'] ?? video['videoVariants'],
        },
      ],
      tweetId,
    );
    final user = _map(data['user']);
    return _tweetInfo(
      tweetId: tweetId,
      username: _string(user['screen_name']),
      displayName: _string(user['name']),
      text: _string(data['text']),
      createdAt: _date(data['created_at']),
      sourceUrl: sourceUrl,
      engine: engineName,
      media: media.items,
      mediaError: media.error,
    );
  }
}

class FxTwitterParser implements TweetParser {
  FxTwitterParser({AppHttpClient? httpClient})
    : httpClient = httpClient ?? AppHttpClient();

  final AppHttpClient httpClient;

  @override
  String get engineName => 'fxtwitter';

  @override
  Future<TweetInfo> parse(
    String tweetId, {
    String? sourceUrl,
    CancelToken? cancelToken,
  }) async {
    _validateId(tweetId);
    final data = await _request(
      httpClient,
      'https://api.fxtwitter.com/status/$tweetId',
      cancelToken: cancelToken,
    );
    final tweet = _map(data['tweet']);
    final author = _map(tweet['author']);
    final media = _map(tweet['media']);
    final items = _parseMediaSources(
      _list(media['all']),
      [
        for (final photo in _list(media['photos']))
          {..._map(photo), 'type': 'photo'},
        for (final video in _list(media['videos']))
          {..._map(video), 'type': _map(video)['type'] ?? 'video'},
      ],
      tweetId,
    );
    return _tweetInfo(
      tweetId: tweetId,
      username: _string(author['screen_name']),
      displayName: _string(author['name']),
      text: _string(tweet['text']),
      createdAt:
          _date(tweet['created_timestamp']) ?? _date(tweet['created_at']),
      sourceUrl: sourceUrl,
      engine: engineName,
      media: items.items,
      mediaError: items.error,
    );
  }
}

/// 按配置顺序回退，并在成功后并发补齐可下载文件的精确大小。
class FallbackTweetParser implements TweetParser {
  FallbackTweetParser({
    List<TweetParser>? parsers,
    AppHttpClient? httpClient,
    this.fetchSizes = true,
  }) : httpClient = httpClient ?? AppHttpClient() {
    this.parsers = List<TweetParser>.unmodifiable(
      parsers ??
          [
            SyndicationTweetParser(httpClient: this.httpClient),
            FxTwitterParser(httpClient: this.httpClient),
          ],
    );
  }

  late final List<TweetParser> parsers;
  final AppHttpClient httpClient;
  final bool fetchSizes;
  static const _tag = 'FallbackTweetParser';

  @override
  String get engineName => 'fallback';

  @override
  Future<TweetInfo> parse(
    String tweetId, {
    String? sourceUrl,
    CancelToken? cancelToken,
    bool? fetchSizes,
  }) async {
    _validateId(tweetId);
    final partialResults = <TweetInfo>[];
    for (var index = 0; index < parsers.length; index++) {
      _throwIfCancelled(cancelToken);
      final parser = parsers[index];
      final timer = Stopwatch()..start();
      late TweetInfo info;
      try {
        info = await parser.parse(
          tweetId,
          sourceUrl: sourceUrl,
          cancelToken: cancelToken,
        );
        if (info.mediaItems.isEmpty) {
          throw const TweetParseException('该推文中未找到可下载的媒体。');
        }
        final validMedia = info.mediaItems.where(_isDownloadableMedia).toList();
        if (validMedia.length != info.mediaItems.length) {
          throw _PartialTweetParseException(
            '部分媒体缺少下载地址，正在尝试备用解析服务。',
            info.copyWith(mediaItems: validMedia),
          );
        }
        _throwIfCancelled(cancelToken);
      } catch (error, stackTrace) {
        timer.stop();
        final cancelled =
            cancelToken?.isCancelled == true ||
            (error is DioException && CancelToken.isCancel(error));
        AppLogger.instance.warn(
          _tag,
          '引擎 ${parser.engineName} 状态：${cancelled ? '已取消' : '失败'}，'
          '耗时 ${timer.elapsedMilliseconds} ms；'
          '${cancelled
              ? '停止解析。'
              : index + 1 < parsers.length
              ? '尝试下一引擎。'
              : '无可用回退引擎。'}',
          error: error,
          stackTrace: stackTrace,
        );
        if (cancelled) {
          _throwIfCancelled(cancelToken);
          rethrow;
        }
        if (error is _PartialTweetParseException) {
          partialResults.add(error.info);
        }
        continue;
      }
      timer.stop();
      AppLogger.instance.info(
        _tag,
        '引擎 ${parser.engineName} 状态：成功，'
        '耗时 ${timer.elapsedMilliseconds} ms，媒体数 ${info.mediaItems.length}。',
      );
      return (fetchSizes ?? this.fetchSizes)
          ? enrichFileSizes(info, cancelToken: cancelToken)
          : info;
    }
    _throwIfCancelled(cancelToken);
    final merged = _mergeMedia([
      for (final info in partialResults) ...info.mediaItems,
    ]);
    if (merged.isNotEmpty) {
      final info = partialResults.first.copyWith(mediaItems: merged);
      AppLogger.instance.warn(
        _tag,
        '所有引擎均未完整解析，已合并 ${merged.length} 个可下载媒体。',
      );
      return (fetchSizes ?? this.fetchSizes)
          ? enrichFileSizes(info, cancelToken: cancelToken)
          : info;
    }
    throw const TweetParseException('未能完整解析推文媒体，请确认推文公开可访问，或稍后重试。');
  }

  Future<TweetInfo> enrichFileSizes(
    TweetInfo info, {
    CancelToken? cancelToken,
  }) async {
    _throwIfCancelled(cancelToken);
    final urls = <String>{
      for (final item in info.mediaItems)
        if (item.type == MediaType.image) item.originalUrl,
      for (final item in info.mediaItems)
        for (final variant in item.variants)
          if (!variant.isHls && variant.contentType == 'video/mp4') variant.url,
    }..remove('');
    final timer = Stopwatch()..start();
    final results = await Future.wait(
      urls.map((url) async {
        try {
          final size = await httpClient.fetchContentLength(
            url,
            cancelToken: cancelToken,
          );
          final validSize = size != null && size >= 0 ? size : null;
          AppLogger.instance.debug(
            _tag,
            '文件大小探测${validSize == null ? '未取得结果' : '成功：$validSize 字节'}：$url',
          );
          return MapEntry(url, validSize);
        } catch (error) {
          AppLogger.instance.debug(_tag, '文件大小探测失败：$url', error: error);
          return MapEntry<String, int?>(url, null);
        }
      }),
    );
    _throwIfCancelled(cancelToken);
    final sizes = Map<String, int?>.fromEntries(results);
    final items = info.mediaItems.map((item) {
      final variants = [
        for (final variant in item.variants)
          variant.copyWith(
            fileSizeBytes: sizes[variant.url] ?? variant.fileSizeBytes,
          ),
      ];
      final selected = item.selectedVariantIndex;
      final size = item.type == MediaType.image
          ? sizes[item.originalUrl]
          : selected >= 0 && selected < variants.length
          ? variants[selected].fileSizeBytes
          : null;
      return item.copyWith(
        variants: variants,
        fileSizeBytes: size ?? item.fileSizeBytes,
      );
    }).toList();
    timer.stop();
    AppLogger.instance.info(
      _tag,
      '文件大小填充完成：${sizes.values.whereType<int>().length}/${urls.length}，'
      '耗时 ${timer.elapsedMilliseconds} ms。',
    );
    return info.copyWith(mediaItems: items);
  }
}

void _throwIfCancelled(CancelToken? cancelToken) {
  if (cancelToken?.isCancelled ?? false) {
    throw DioException.requestCancelled(
      requestOptions: RequestOptions(path: ''),
      reason: cancelToken!.cancelError?.error ?? '请求已取消',
    );
  }
}

Future<Map<String, dynamic>> _request(
  AppHttpClient client,
  String url, {
  Map<String, dynamic>? queryParameters,
  CancelToken? cancelToken,
}) async {
  try {
    _throwIfCancelled(cancelToken);
    final response = await client.dio.get<dynamic>(
      url,
      queryParameters: queryParameters,
      cancelToken: cancelToken,
      options: Options(responseType: ResponseType.json),
    );
    if (response.statusCode != 200) {
      throw const TweetParseException('解析服务暂时不可用，请稍后重试。');
    }
    final raw = response.data;
    final data = _map(raw is String ? jsonDecode(raw) : raw);
    if (data.isEmpty) {
      throw const TweetParseException('解析服务未返回有效推文信息，请稍后重试。');
    }
    return data;
  } on DioException catch (error) {
    if (CancelToken.isCancel(error)) rethrow;
    AppLogger.instance.warn(
      'TweetParser',
      '解析 HTTP 失败：$url，状态码：${error.response?.statusCode}',
      error: error,
    );
    throw TweetParseException(
      '无法获取推文信息（HTTP ${error.response?.statusCode ?? '连接失败'}），请稍后重试。',
    );
  } on FormatException {
    throw const TweetParseException('解析服务返回的数据格式异常，请稍后重试。');
  }
}

TweetInfo _tweetInfo({
  required String tweetId,
  required String username,
  required String displayName,
  required String text,
  required DateTime? createdAt,
  required String? sourceUrl,
  required String engine,
  required List<MediaItem> media,
  TweetParseException? mediaError,
}) {
  if (media.isEmpty) {
    throw mediaError ?? const TweetParseException('该推文中未找到可下载的媒体。');
  }
  final info = TweetInfo(
    tweetId: tweetId,
    username: username.replaceFirst(RegExp(r'^@+'), ''),
    displayName: displayName,
    text: text,
    createdAt:
        createdAt ?? FilenameBuilder.tweetCreatedAtFromSnowflake(tweetId),
    sourceUrl: sourceUrl ?? 'https://x.com/i/status/$tweetId',
    parserEngine: engine,
    mediaItems: media,
  );
  if (mediaError != null) {
    throw _PartialTweetParseException(mediaError.message, info);
  }
  return info;
}

class _MediaParseResult {
  const _MediaParseResult(this.items, [this.error]);

  final List<MediaItem> items;
  final TweetParseException? error;

  bool get isComplete => error == null && items.isNotEmpty;
}

_MediaParseResult _parseMediaSources(
  List<dynamic> primary,
  List<dynamic> backup,
  String tweetId,
) {
  final main = _parseMedia(primary, tweetId);
  if (main.isComplete) return main;
  final alternate = _parseMedia(backup, tweetId);
  if (alternate.isComplete) return alternate;
  // 两组字段都不完整时保留有效项，同时让外层继续尝试下一引擎。
  return _MediaParseResult(
    _mergeMedia([...main.items, ...alternate.items]),
    main.error ??
        alternate.error ??
        const TweetParseException('该推文中未找到可下载的媒体。'),
  );
}

bool _isDownloadableMedia(MediaItem item) => item.type == MediaType.image
    ? _url(item.originalUrl).isNotEmpty
    : item.variants.any((variant) => _url(variant.url).isNotEmpty);

List<MediaItem> _mergeMedia(Iterable<MediaItem> items) {
  final merged = <MediaItem>[];
  for (final item in items.where(_isDownloadableMedia)) {
    final duplicate = merged.any(
      (old) =>
          (item.id.isNotEmpty && old.id == item.id) ||
          (old.index == item.index && old.type == item.type),
    );
    if (!duplicate) merged.add(item);
  }
  // 缺项不压缩原序号，跨引擎合并后仍按推文中的媒体顺序展示。
  merged.sort((a, b) {
    final order = a.index.compareTo(b.index);
    return order != 0 ? order : a.type.index.compareTo(b.type.index);
  });
  return merged;
}

_MediaParseResult _parseMedia(List<dynamic> entries, String tweetId) {
  final items = <MediaItem>[];
  TweetParseException? error;
  for (var index = 0; index < entries.length; index++) {
    try {
      final item = _parseMediaItem(entries[index], tweetId, index);
      if (item != null) items.add(item);
    } on TweetParseException catch (failure) {
      // 单项缺失不丢弃之前或之后的有效媒体，也不标记为完整成功。
      error ??= failure;
    }
  }
  return _MediaParseResult(items, error);
}

MediaItem? _parseMediaItem(Object? entry, String tweetId, int index) {
  final data = _map(entry);
  final type = _string(data['type']).toLowerCase();
  final isPhoto = type == 'photo' || type == 'image';
  final isGif = type == 'animated_gif' || type == 'gif';
  if (!isPhoto && !isGif && type != 'video') return null;
  final videoInfo = _map(data['video_info']);
  final originalInfo = _map(data['original_info']);
  final size = _map(data['size']);
  final width = _positiveInt(
    data['width'] ?? originalInfo['width'] ?? size['w'],
  );
  final height = _positiveInt(
    data['height'] ?? originalInfo['height'] ?? size['h'],
  );
  final thumbnail = _firstUrl([
    data['media_url_https'],
    data['media_url'],
    data['thumbnail_url'],
    data['poster'],
    data['preview_url'],
    isPhoto ? data['url'] : null,
  ]);
  final rawDuration = _number(data['duration']);
  final duration =
      _positiveInt(
        videoInfo['duration_millis'] ??
            data['duration_millis'] ??
            data['duration_ms'],
      ) ??
      (rawDuration != null && rawDuration > 0
          ? (rawDuration * 1000).round()
          : null);
  final variants = <VideoVariant>[];
  if (!isPhoto) {
    var rawVariants = _list(videoInfo['variants']);
    if (rawVariants.isEmpty) rawVariants = _list(data['variants']);
    if (rawVariants.isEmpty) rawVariants = _list(data['videoVariants']);
    if (rawVariants.isEmpty && _url(data['url']).isNotEmpty) {
      rawVariants = [data];
    }
    for (final raw in rawVariants) {
      final variant = _map(raw);
      final url = _firstUrl([variant['url'], variant['src']]);
      if (url.isEmpty) continue;
      final path = Uri.parse(url).path.toLowerCase();
      final contentType = _string(
        variant['content_type'] ?? variant['contentType'] ?? variant['type'],
      ).toLowerCase().split(';').first.trim();
      final hls =
          contentType == 'application/x-mpegurl' ||
          contentType == 'application/vnd.apple.mpegurl' ||
          path.endsWith('.m3u8');
      final mp4 =
          contentType == 'video/mp4' ||
          (contentType.isEmpty && path.endsWith('.mp4')) ||
          (identical(raw, data) && !hls);
      if (!mp4 && !hls) continue;
      final bitrate = _positiveInt(variant['bitrate']) ?? 0;
      final dimensions = RegExp(r'/(\d+)x(\d+)(?:/|$)').firstMatch(path);
      final variantWidth = dimensions == null
          ? null
          : _positiveInt(dimensions[1]);
      final variantHeight = dimensions == null
          ? null
          : _positiveInt(dimensions[2]);
      variants.add(
        VideoVariant(
          url: url,
          bitrate: bitrate,
          contentType: hls ? 'application/x-mpegURL' : 'video/mp4',
          width: variantWidth,
          height: variantHeight,
          qualityLabel: hls
              ? 'HLS'
              : variantWidth != null && variantHeight != null
              ? '${math.max(variantWidth, variantHeight)}p'
              : '${bitrate ~/ 1000}k',
          estimatedSizeBytes: !hls && bitrate > 0 && duration != null
              ? (bitrate * (duration / 1000.0) / 8).round()
              : null,
          isHls: hls,
        ),
      );
    }
    // 有 MP4 时仅展示 MP4；无 MP4 时仍保留 HLS 下载入口。
    if (variants.any((variant) => !variant.isHls)) {
      variants.removeWhere((variant) => variant.isHls);
    }
    variants.sort((a, b) => b.bitrate.compareTo(a.bitrate));
    if (variants.isEmpty) {
      throw const TweetParseException('部分媒体缺少下载地址，正在尝试备用解析服务。');
    }
    final unique = <String, VideoVariant>{};
    for (final variant in variants) {
      final old = unique[variant.url];
      if (old == null || variant.bitrate > old.bitrate) {
        unique[variant.url] = variant;
      }
    }
    variants
      ..clear()
      ..addAll(unique.values);
  } else if (thumbnail.isEmpty) {
    throw const TweetParseException('部分图片缺少原图地址，请稍后重试。');
  }
  return MediaItem(
    id: _string(data['id_str'] ?? data['id']).isEmpty
        ? '${tweetId}_$index'
        : _string(data['id_str'] ?? data['id']),
    index: index,
    type: isPhoto
        ? MediaType.image
        : isGif
        ? MediaType.gif
        : MediaType.video,
    thumbnailUrl: thumbnail,
    originalUrl: isPhoto ? _originalImage(thumbnail) : variants.first.url,
    width: width,
    height: height,
    durationMs: duration,
    variants: variants,
    estimatedSizeBytes: variants.isEmpty
        ? null
        : variants.first.estimatedSizeBytes,
  );
}

String _originalImage(String url) {
  final uri = Uri.parse(url);
  if (uri.host.toLowerCase() != 'pbs.twimg.com') return url;
  final path = uri.path.replaceFirst(RegExp(r':[^/]+$'), '');
  final extension = RegExp(r'\.([a-zA-Z0-9]+)$').firstMatch(path);
  final format = uri.queryParameters['format'] ?? extension?[1] ?? 'jpg';
  return uri
      .replace(
        path: extension == null ? path : path.substring(0, extension.start),
        queryParameters: {'format': format.toLowerCase(), 'name': 'orig'},
      )
      .toString();
}

void _validateId(String tweetId) {
  if (!RegExp(r'^[0-9]+$').hasMatch(tweetId) ||
      BigInt.tryParse(tweetId) == BigInt.zero) {
    throw const TweetParseException('推文编号无效，请检查链接后重试。');
  }
}

Map<String, dynamic> _map(Object? value) => value is Map
    ? {
        for (final entry in value.entries)
          if (entry.key is String) entry.key as String: entry.value,
      }
    : <String, dynamic>{};

List<dynamic> _list(Object? value) => value is List ? value : const [];
String _string(Object? value) =>
    value is String || value is num ? '$value' : '';
num? _number(Object? value) {
  final number = value is num ? value : num.tryParse(_string(value));
  return number != null && number.isFinite ? number : null;
}

int? _positiveInt(Object? value) {
  final number = _number(value);
  return number != null && number > 0 ? number.toInt() : null;
}

String _url(Object? value) {
  final text = _string(value).trim();
  final uri = Uri.tryParse(text);
  return uri != null &&
          (uri.scheme == 'https' || uri.scheme == 'http') &&
          uri.host.isNotEmpty
      ? text
      : '';
}

String _firstUrl(List<Object?> values) {
  for (final value in values) {
    final url = _url(value);
    if (url.isNotEmpty) return url;
  }
  return '';
}

DateTime? _date(Object? value) {
  final number = _number(value);
  if (number != null) {
    final milliseconds = number.abs() < 100000000000 ? number * 1000 : number;
    if (milliseconds.abs() > 8640000000000000) return null;
    return DateTime.fromMillisecondsSinceEpoch(
      milliseconds.round(),
      isUtc: true,
    );
  }
  final text = _string(value);
  final iso = DateTime.tryParse(text);
  if (iso != null) return iso.toUtc();
  // 兼容 Twitter 的英文星期、月份及数字时区日期格式。
  final match = RegExp(
    r'^\w{3} (\w{3}) (\d{1,2}) (\d{2}):(\d{2}):(\d{2}) ([+-])(\d{2})(\d{2}) (\d{4})$',
  ).firstMatch(text);
  if (match == null) return null;
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  final month = months.indexOf(match[1]!);
  if (month < 0) return null;
  final offset =
      (int.parse(match[7]!) * 60 + int.parse(match[8]!)) *
      (match[6] == '+' ? 1 : -1);
  return DateTime.utc(
    int.parse(match[9]!),
    month + 1,
    int.parse(match[2]!),
    int.parse(match[3]!),
    int.parse(match[4]!),
    int.parse(match[5]!),
  ).subtract(Duration(minutes: offset));
}
