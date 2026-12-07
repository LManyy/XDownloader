import 'package:dio/dio.dart';

import '../logger/app_logger.dart';

/// 统一网络配置，并为元数据探测及时释放响应流。
class AppHttpClient {
  AppHttpClient({Dio? dio})
    : _dio = dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 30),
              sendTimeout: const Duration(seconds: 15),
              headers: {
                'User-Agent':
                    'Mozilla/5.0 (Linux; Android 14; Pixel 8) '
                    'AppleWebKit/537.36 (KHTML, like Gecko) '
                    'Chrome/131.0.0.0 Mobile Safari/537.36',
              },
            ),
          );

  final Dio _dio;
  static const _tag = 'AppHttpClient';
  static const _redirectCodes = {301, 302, 303, 307, 308};

  Dio get dio => _dio;

  /// 手动处理相对或绝对跳转地址，最多跟随五次重定向。
  Future<String> resolveRedirects(String url) async {
    try {
      var current = Uri.parse(url);
      for (var hops = 0; ; hops++) {
        if ((current.scheme != 'http' && current.scheme != 'https') ||
            current.host.isEmpty) {
          throw const FormatException('链接须为有效的 HTTP 或 HTTPS 地址。');
        }
        final response = await _dio.get<ResponseBody>(
          current.toString(),
          options: Options(
            responseType: ResponseType.stream,
            followRedirects: false,
            maxRedirects: 5,
            receiveDataWhenStatusError: false,
            validateStatus: (status) =>
                _isSuccess(status) || _redirectCodes.contains(status),
          ),
        );
        try {
          if (!_redirectCodes.contains(response.statusCode)) {
            return current.toString();
          }
          if (hops == 5) {
            throw Exception('展开链接失败：重定向次数超过 5 次。');
          }
          final location = response.headers.value('location');
          if (location == null || location.trim().isEmpty) {
            throw Exception('展开链接失败：服务器未提供重定向地址。');
          }
          current = current.resolve(location.trim());
        } finally {
          await _closeProbe(response.data);
        }
      }
    } on DioException catch (error) {
      final reason = switch (error.type) {
        DioExceptionType.connectionTimeout ||
        DioExceptionType.receiveTimeout ||
        DioExceptionType.transformTimeout ||
        DioExceptionType.sendTimeout => '网络请求超时，请稍后重试。',
        DioExceptionType.connectionError => '无法连接服务器，请检查网络连接。',
        DioExceptionType.badCertificate => '服务器证书验证失败。',
        DioExceptionType.badResponse =>
          '服务器返回异常状态码 ${error.response?.statusCode ?? '未知'}。',
        DioExceptionType.cancel => '网络请求已取消。',
        DioExceptionType.unknown => '网络请求失败，请检查链接或稍后重试。',
      };
      throw Exception('展开链接失败：$reason');
    } on FormatException {
      throw Exception('展开链接失败：链接或重定向地址格式无效。');
    }
  }

  /// 优先使用 HEAD，必要时用单字节范围请求探测完整文件大小。
  Future<int?> fetchContentLength(
    String url, {
    CancelToken? cancelToken,
  }) async {
    try {
      final response = await _dio.head<ResponseBody>(
        url,
        cancelToken: cancelToken,
        options: _probeOptions(),
      );
      try {
        final length = _parseLength(response.headers.value('content-length'));
        if (length != null) return length;
        AppLogger.instance.debug(_tag, 'HEAD 未返回有效文件大小，尝试范围请求。');
      } finally {
        await _closeProbe(response.data);
      }
    } catch (error) {
      AppLogger.instance.debug(_tag, 'HEAD 文件大小探测失败。', error: error);
      if (cancelToken?.isCancelled == true ||
          (error is DioException && CancelToken.isCancel(error))) {
        return null;
      }
    }

    if (cancelToken?.isCancelled == true) return null;
    try {
      final response = await _dio.get<ResponseBody>(
        url,
        cancelToken: cancelToken,
        options: _probeOptions(range: true),
      );
      try {
        final contentRange = response.headers.value('content-range');
        final match = RegExp(
          r'^bytes\s+\d+-\d+/(\d+)$',
          caseSensitive: false,
        ).firstMatch(contentRange?.trim() ?? '');
        final total = match == null ? null : _parseLength(match[1]);
        if (total != null) return total;
        // 服务器忽略 Range 并返回完整内容时，响应头仍可提供总大小。
        if (response.statusCode == 200) {
          final length = _parseLength(response.headers.value('content-length'));
          if (length != null) return length;
        }
        AppLogger.instance.debug(_tag, '范围请求未返回有效文件总大小。');
      } finally {
        // 仅需响应头；即使服务器忽略 Range，也不下载完整响应体。
        await _closeProbe(response.data);
      }
    } catch (error) {
      if (cancelToken?.isCancelled == true ||
          (error is DioException && CancelToken.isCancel(error))) {
        AppLogger.instance.debug(_tag, '文件大小探测已取消。');
      } else {
        AppLogger.instance.warn(_tag, '范围请求文件大小探测失败。', error: error);
      }
    }
    return null;
  }

  /// 将响应流及取消控制权交给下载器，由调用方负责消费或关闭流。
  Future<Response<ResponseBody>> openStream(
    String url, {
    required CancelToken cancelToken,
  }) => _dio.get<ResponseBody>(
    url,
    cancelToken: cancelToken,
    options: Options(
      responseType: ResponseType.stream,
      followRedirects: true,
      maxRedirects: 5,
      receiveDataWhenStatusError: false,
      validateStatus: _isSuccess,
    ),
  );

  static Options _probeOptions({bool range = false}) => Options(
    responseType: ResponseType.stream,
    followRedirects: true,
    maxRedirects: 5,
    receiveDataWhenStatusError: false,
    validateStatus: _isSuccess,
    headers: {
      'Accept-Encoding': 'identity',
      if (range) 'Range': 'bytes=0-0',
    },
  );

  static bool _isSuccess(int? status) =>
      status != null && status >= 200 && status < 300;

  static int? _parseLength(String? value) {
    final length = int.tryParse(value?.trim() ?? '');
    return length != null && length >= 0 ? length : null;
  }

  static Future<void> _closeProbe(ResponseBody? body) async {
    if (body != null) await body.stream.listen(null).cancel();
  }
}
