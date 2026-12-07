import '../../core/logger/app_logger.dart';
import '../../core/network/http_client.dart';

/// 推文链接的不可变解析结果，原始链接保留来源中的地址。
final class ExtractedTweetUrl {
  const ExtractedTweetUrl({
    required this.rawUrl,
    required this.normalizedUrl,
    required this.tweetId,
    this.usernameHint,
  });

  final String rawUrl;
  final String normalizedUrl;
  final String tweetId;
  final String? usernameHint;
}

/// 从分享文案中查找推文地址，并按需展开短链。
class TweetUrlExtractor {
  static const _tag = 'TweetUrlExtractor';
  static const _hosts = {
    'x.com',
    'www.x.com',
    'mobile.x.com',
    'twitter.com',
    'www.twitter.com',
    'mobile.twitter.com',
    'fxtwitter.com',
    'vxtwitter.com',
    'fixupx.com',
    't.co',
  };
  // 按完整 URL 扫描，再核对主机，避免误认恶意域名或用户信息。
  static final _urlPattern = RegExp(
    r'''https?://[^\s<>"'`\[\]{}()，。！？；：、（）【】《》「」『』“”‘’]+''',
    caseSensitive: false,
  );
  static final _trailingPunctuation = RegExp(r'[.,!?;:…。，！？；：、]+$');
  static final _statusPattern = RegExp(r'/(?:status|statuses)/([0-9]+)(?=/|$)');
  static final _usernamePattern = RegExp(r'^[A-Za-z0-9_]{1,15}$');

  /// 返回首个主机有效的 HTTP(S) 链接，保留查询参数并去除末尾标点。
  static String? findFirstCandidateUrl(String text) {
    for (final match in _urlPattern.allMatches(text)) {
      final candidate = _trimUrl(match[0]!);
      final uri = _parseSupportedUri(candidate);
      if (uri != null &&
          (uri.host.toLowerCase() == 't.co' || parseDirect(candidate) != null)) {
        return candidate;
      }
    }
    return null;
  }

  /// 只解析非短链地址；推文编号必须占据完整路径段。
  static ExtractedTweetUrl? parseDirect(String url) {
    final rawUrl = _trimUrl(url.trim());
    final uri = _parseSupportedUri(rawUrl);
    if (uri == null || uri.host.toLowerCase() == 't.co') return null;
    final match = _statusPattern.firstMatch(uri.path);
    if (match == null) return null;
    final tweetId = match[1]!;
    // 只有紧邻 status 的首段用户名可以作为提示，内部 /i 路径不提供提示。
    final prefix = uri.path.substring(0, match.start);
    final username = prefix.startsWith('/') ? prefix.substring(1) : '';
    final usernameHint =
        username.toLowerCase() != 'i' && _usernamePattern.hasMatch(username)
        ? username
        : null;
    return ExtractedTweetUrl(
      rawUrl: rawUrl,
      normalizedUrl: 'https://x.com/i/status/$tweetId',
      tweetId: tweetId,
      usernameHint: usernameHint,
    );
  }

  /// 网络展开失败或地址不含推文编号时返回空值。
  static Future<ExtractedTweetUrl?> extractAndResolve(
    String text, {
    required AppHttpClient httpClient,
    AppLogger? logger,
  }) async {
    final candidate = findFirstCandidateUrl(text);
    if (candidate == null) return null;
    final direct = parseDirect(candidate);
    if (direct != null) {
      (logger ?? AppLogger.instance).info(
        _tag,
        '规范化 URL：${direct.normalizedUrl}；tweetId：${direct.tweetId}',
      );
      return direct;
    }
    if (_parseSupportedUri(candidate)?.host.toLowerCase() != 't.co') {
      return null;
    }

    final log = logger ?? AppLogger.instance;
    // 先脱敏再截断，避免摘要截断认证字段后破坏日志脱敏规则。
    final source = AppLogger.sanitize(text)
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final summary = source.runes.take(120).toList();
    final sourceSummary =
        String.fromCharCodes(summary) +
        (source.runes.length > summary.length ? '…' : '');
    try {
      final resolvedUrl = await httpClient.resolveRedirects(candidate);
      final parsed = parseDirect(resolvedUrl);
      log.info(
        _tag,
        '来源摘要：$sourceSummary；展开后 URL：$resolvedUrl；'
        'tweetId：${parsed?.tweetId ?? '未识别'}',
      );
      if (parsed == null) return null;
      return ExtractedTweetUrl(
        rawUrl: candidate,
        normalizedUrl: parsed.normalizedUrl,
        tweetId: parsed.tweetId,
        usernameHint: parsed.usernameHint,
      );
    } catch (error, stackTrace) {
      log.warn(
        _tag,
        '短链展开失败；来源摘要：$sourceSummary；链接：$candidate',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  static String _trimUrl(String url) =>
      url.replaceFirst(_trailingPunctuation, '');

  static Uri? _parseSupportedUri(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.userInfo.isNotEmpty ||
        !_hosts.contains(uri.host.toLowerCase())) {
      return null;
    }
    return uri;
  }
}
