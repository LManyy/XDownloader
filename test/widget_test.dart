import 'dart:io';
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_downloader/core/config/app_config.dart';
import 'package:x_downloader/domain/download_manager.dart';
import 'package:x_downloader/core/logger/app_logger.dart';
import 'package:x_downloader/core/network/http_client.dart';
import 'package:x_downloader/data/models/download_task.dart';
import 'package:x_downloader/data/models/tweet_models.dart';
import 'package:x_downloader/data/parsers/tweet_parser.dart';
import 'package:x_downloader/data/parsers/tweet_url_extractor.dart';
import 'package:x_downloader/data/platform/android_platform_channels.dart';
import 'package:x_downloader/domain/download_worker.dart';
import 'package:x_downloader/domain/filename_builder.dart';
import 'package:x_downloader/domain/gif_converter.dart';

void main() {
  test('同一媒体在途去重与任务记录序列化', () async {
    SharedPreferences.setMockInitialValues({});
    final config = AppConfig();
    await config.load();
    final root = await Directory.systemTemp.createTemp();
    final logger = AppLogger();
    await logger.init(customLogDir: root);
    final transcoder = _UnexpectedTranscoder();
    final client = _StreamClient('valid');
    final blocker = Completer<String>();
    final worker = DownloadWorker(
      httpClient: client,
      transcoder: transcoder,
      storageBridge: _BlockedStorage(blocker),
      logger: logger,
      tempDirProvider: () async => root,
    );
    final manager = DownloadManager(
      config: config,
      filenameBuilder: FilenameBuilder(),
      worker: worker,
      transcoder: transcoder,
      foregroundServiceBridge: _NoService(),
      logger: logger,
    );
    final item = _media(MediaType.image);
    final info = TweetInfo(
      tweetId: '20',
      username: 'test',
      displayName: '',
      text: '',
      sourceUrl: 'https://x.com/i/status/20',
      parserEngine: 'test',
      mediaItems: [item],
    );
    final one = manager.enqueueSelections(
      tweetInfo: info,
      selections: [(item, null), (item, null)],
    );
    expect(one.length, 1);
    expect(manager.enqueueHighestQuality(info), isEmpty);
    final restored = DownloadTask.fromJson(one.single.toJson());
    expect(restored.taskId, one.single.taskId);
    expect(restored.mediaItem.originalUrl, item.originalUrl);
    blocker.complete('saved');
    await manager.cancelTask(one.single.taskId);
    manager.dispose();
    config.dispose();
    client.dio.close();
    await logger.readRecentLogs();
    await root.delete(recursive: true);
  });

  test('令牌跨年代固定向量', () {
    expect(SyndicationTweetParser.computeToken('123456789'), 'ng9m4sqe3h');
    expect(
      SyndicationTweetParser.computeToken('1865312345678901234'),
      '4is1uto318',
    );
  });

  test('作者主页之后仍能找到推文链接', () {
    expect(
      TweetUrlExtractor.findFirstCandidateUrl(
        'https://x.com/example https://x.com/example/status/20',
      ),
      'https://x.com/example/status/20',
    );
  });

  test('混合媒体缺少变体时调用 L2 并取得完整媒体', () async {
    final dio = Dio();
    final hosts = <String>[];
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          hosts.add(options.uri.host);
          final photo = {
            'type': 'photo',
            'id': 'photo',
            'url': 'https://pbs.twimg.com/media/test.jpg',
          };
          final video = {
            'type': 'video',
            'id': 'video',
            'variants': [
              {
                'url': 'https://video.twimg.com/1920x1080/test.mp4',
                'content_type': 'video/mp4',
                'bitrate': 1000,
              },
              {
                'url': 'https://video.twimg.com/1920x1080/test.mp4',
                'content_type': 'video/mp4',
                'bitrate': 1000,
              },
            ],
          };
          handler.resolve(
            Response(
              requestOptions: options,
              statusCode: 200,
              data: hosts.length == 1
                  ? {
                      'mediaDetails': [
                        {...photo, 'media_url_https': photo['url']},
                        {'type': 'video'},
                      ],
                    }
                  : {
                      'tweet': {
                        'author': {'screen_name': 'test'},
                        'media': {
                          'all': [photo, video],
                        },
                      },
                    },
            ),
          );
        },
      ),
    );
    final info = await FallbackTweetParser(httpClient: AppHttpClient(dio: dio))
        .parse('20', fetchSizes: false);
    expect(hosts.length, 2);
    expect(info.mediaItems.length, 2);
    expect(info.mediaItems.last.variants.length, 1);
    dio.close();
  });

  for (final scenario in [
    'valid',
    'partial',
    'html',
    'short',
    'broken',
    'save',
  ]) {
    test('真实响应流 $scenario 的状态与清理', () async {
      final root = await Directory.systemTemp.createTemp('worker_regression_');
      final logger = AppLogger();
      await logger.init(customLogDir: Directory('${root.path}/logs'));
      addTearDown(() async {
        await logger.readRecentLogs();
        await root.delete(recursive: true);
      });
      final client = _StreamClient(scenario);
      final storage = _RecordingStorage(fail: scenario == 'save');
      final worker = DownloadWorker(
        httpClient: client,
        transcoder: _UnexpectedTranscoder(),
        storageBridge: storage,
        logger: logger,
        tempDirProvider: () async => root,
        retryBackoffDelays: const [Duration.zero],
      );
      final now = DateTime.now();
      final result = worker.execute(
        task: DownloadTask(
          taskId: 'stream',
          tweetId: '20',
          username: 'test',
          mediaItem: _media(MediaType.image),
          fileName: 'test.jpg',
          createdAt: now,
          updatedAt: now,
        ),
        handle: TaskExecutionHandle(),
        gifMaxFps: 15,
        customTreeUri: null,
        onProgress: (s, p, r, t, c) {},
      );
      if (scenario == 'valid') {
        expect(await result, 'saved');
        expect(storage.calls, 1);
      } else {
        await expectLater(result, throwsA(isA<Exception>()));
        expect(storage.calls, scenario == 'save' ? 1 : 0);
      }
      expect(client.calls, scenario == 'valid' || scenario == 'save' ? 1 : 3);
      expect(client.tokens.every((token) => token.isCancelled), isTrue);
      expect(
        await Directory('${root.path}/xdownloader_work').list().toList(),
        isEmpty,
      );
      client.dio.close();
    });
  }

  group('推文链接提取与规范化', () {
    for (final host in ['x.com', 'twitter.com', 'fxtwitter.com']) {
      test('支持 $host 并移除分享查询参数', () {
        final url =
            'https://$host/SERobinsonJr/status/1865312345678901234?s=20';
        expect(TweetUrlExtractor.findFirstCandidateUrl(url), url);
        final result = TweetUrlExtractor.parseDirect(url);
        expect(result, isNotNull);
        expect(result!.rawUrl, url);
        expect(result.tweetId, '1865312345678901234');
        expect(result.usernameHint, 'SERobinsonJr');
        expect(
          result.normalizedUrl,
          'https://x.com/i/status/1865312345678901234',
        );
      });
    }

    test('从中文分享文案提取链接并去除末尾中英文标点', () {
      const url = 'https://twitter.com/SERobinsonJr/status/20?s=20';
      for (final punctuation in ['。', '！', '，', '.', '!?', '……']) {
        final candidate = TweetUrlExtractor.findFirstCandidateUrl(
          '分享一条推文：$url$punctuation',
        );
        expect(candidate, url, reason: '末尾标点：$punctuation');
        expect(
          TweetUrlExtractor.parseDirect(candidate!)!.normalizedUrl,
          'https://x.com/i/status/20',
        );
      }
    });

    test('识别短链但不将短链直接解析为推文', () {
      const url = 'https://t.co/AbCd1234';
      expect(TweetUrlExtractor.findFirstCandidateUrl('看看这个：$url。'), url);
      expect(TweetUrlExtractor.parseDirect(url), isNull);
    });
  });

  test('Syndication 令牌非空且仅含非零数字和小写字母', () {
    final token = SyndicationTweetParser.computeToken('1865312345678901234');
    expect(token, isNotEmpty);
    expect(token, isNot(contains('0')));
    expect(token, isNot(contains('.')));
    expect(RegExp(r'^[1-9a-z]+$').hasMatch(token), isTrue);
  });

  group('文件名规范与同秒防重名', () {
    late FilenameBuilder builder;
    // 使用本地时间构造器，避免测试依赖运行机器的时区。
    final now = DateTime(2026, 12, 7, 14, 47, 36);
    const variant = VideoVariant(
      url: 'https://video.twimg.com/example.mp4',
      bitrate: 8000000,
      contentType: 'video/mp4',
      qualityLabel: '1920p',
    );

    setUp(() {
      builder = FilenameBuilder();
    });

    test('视频使用用户名、画质和下载时间命名', () {
      expect(
        builder.buildFileName(
          username: 'SERobinsonJr',
          mediaItem: _media(MediaType.video),
          variant: variant,
          now: now,
        ),
        'SERobinsonJr_1920p_20261207_144736.mp4',
      );
    });

    test('图片使用宽高和下载时间命名', () {
      expect(
        builder.buildFileName(
          username: 'SERobinsonJr',
          mediaItem: _media(MediaType.image, width: 1920, height: 1080),
          now: now,
        ),
        'SERobinsonJr_1920x1080_20261207_144736.jpg',
      );
    });

    test('图片缺少宽高时回退为 orig', () {
      expect(
        builder.buildFileName(
          username: 'SERobinsonJr',
          mediaItem: _media(MediaType.image),
          now: now,
        ),
        'SERobinsonJr_orig_20261207_144736.jpg',
      );
    });

    test('动图使用 GIF 标签和下载时间命名', () {
      expect(
        builder.buildFileName(
          username: 'SERobinsonJr',
          mediaItem: _media(MediaType.gif),
          now: now,
        ),
        'SERobinsonJr_GIF_20261207_144736.gif',
      );
    });

    for (final type in MediaType.values) {
      test('同秒重复生成 ${type.name} 文件名追加递增后缀', () {
        final item = _media(type, width: 1920, height: 1080);
        final (label, extension) = switch (type) {
          MediaType.video => ('1920p', 'mp4'),
          MediaType.image => ('1920x1080', 'jpg'),
          MediaType.gif => ('GIF', 'gif'),
        };
        final stem = 'SERobinsonJr_${label}_20261207_144736';
        final names = List.generate(
          3,
          (_) => builder.buildFileName(
            username: 'SERobinsonJr',
            mediaItem: item,
            variant: variant,
            now: now,
          ),
        );
        expect(names, [
          '$stem.$extension',
          '${stem}_1.$extension',
          '${stem}_2.$extension',
        ]);
      });
    }
  });

  test('小编号 Snowflake 反推出 Twitter 纪元的正确 UTC 时间', () {
    final createdAt = FilenameBuilder.tweetCreatedAtFromSnowflake('20');
    expect(createdAt, DateTime.utc(2010, 11, 4, 1, 42, 54, 657));
    expect(createdAt!.isUtc, isTrue);
  });

  group('日志脱敏', () {
    const publicUrl =
        'https://cdn.syndication.twimg.com/tweet-result'
        '?id=1865312345678901234&token=public123abc';
    final cases = <String, (String, String)>{
      '完整 Cookie 请求头': (
        'Cookie: session=cookieSecret; other=secondSecret',
        'Cookie: [REDACTED]',
      ),
      'Bearer 认证请求头': (
        'Authorization: Bearer bearerSecret',
        'Authorization: [REDACTED]',
      ),
      '认证令牌参数': ('auth_token=authSecret', 'auth_token=[REDACTED]'),
      '跨站请求校验参数': ('ct0=csrfSecret', 'ct0=[REDACTED]'),
    };
    for (final entry in cases.entries) {
      test('脱敏${entry.key}且保留公开 Syndication 令牌', () {
        final (input, expected) = entry.value;
        expect(
          AppLogger.sanitize('$input\n$publicUrl'),
          '$expected\n$publicUrl',
        );
      });
    }
  });

  test('下载精确失败三次后抛错，旧通道取消且临时残留全部清理', () async {
    final sandbox = await Directory.systemTemp.createTemp('xdownloader_test_');
    final logger = AppLogger();
    // 先排空日志写入队列，再移除整个独立测试目录；断言失败也执行清理。
    addTearDown(() async {
      try {
        await logger.readRecentLogs();
      } finally {
        if (await sandbox.exists()) await sandbox.delete(recursive: true);
      }
    });
    await logger.init(customLogDir: Directory('${sandbox.path}/logs'));
    final temp = await Directory('${sandbox.path}/downloads').create();
    final workRoot = Directory('${temp.path}/xdownloader_work');
    final client = _FailingHttpClient(workRoot);
    addTearDown(() => client.dio.close(force: true));
    final handle = TaskExecutionHandle();
    final attempts = <int>[];
    final now = DateTime(2026, 12, 7, 14, 47, 36);
    final task = DownloadTask(
      taskId: 'retry-test',
      tweetId: '20',
      username: 'SERobinsonJr',
      mediaItem: _media(MediaType.image),
      fileName: 'SERobinsonJr_orig_20261207_144736.jpg',
      maxRetries: 3,
      createdAt: now,
      updatedAt: now,
    );
    final worker = DownloadWorker(
      httpClient: client,
      transcoder: _UnexpectedTranscoder(),
      storageBridge: _UnexpectedStorageBridge(),
      logger: logger,
      tempDirProvider: () async => temp,
      retryBackoffDelays: const [Duration.zero],
    );

    await expectLater(
      worker.execute(
        task: task,
        handle: handle,
        gifMaxFps: 15,
        customTreeUri: null,
        onProgress: (status, progress, received, total, retryCount) {
          expect(status, DownloadTaskStatus.downloading);
          attempts.add(retryCount);
        },
      ),
      throwsA(
        isA<Exception>().having(
          (error) => error.toString(),
          '最终失败提示',
          contains('已尝试 3 次'),
        ),
      ),
    );

    expect(attempts, [0, 1, 2]);
    expect(client.tokens, hasLength(3));
    expect(client.tokens.toSet(), hasLength(3));
    expect(client.cancelledOnOpen, [false, false, false]);
    expect(client.previousCancelledOnOpen, [true, true]);
    expect(client.tokens.every((token) => token.isCancelled), isTrue);
    expect(handle.cancelToken, isNull);
    expect(handle.isCancelled, isFalse);
    expect(client.partFiles, hasLength(3));
    for (final file in client.partFiles) {
      expect(await file.exists(), isFalse);
      expect(await file.parent.exists(), isFalse);
    }
    // 工作根目录可复用，但其中不允许残留任何尝试目录或文件。
    expect(await workRoot.list(recursive: true).toList(), isEmpty);
    final logs = await logger.readRecentLogs();
    expect('旧下载通道已关闭'.allMatches(logs).length, 3);
  });
}

MediaItem _media(MediaType type, {int? width, int? height}) => MediaItem(
  id: 'media-test',
  index: 0,
  type: type,
  thumbnailUrl: 'https://pbs.twimg.com/example.jpg',
  originalUrl: 'https://pbs.twimg.com/example.jpg?format=jpg&name=orig',
  width: width,
  height: height,
);

class _FailingHttpClient extends AppHttpClient {
  _FailingHttpClient(this.workRoot);

  final Directory workRoot;
  final tokens = <CancelToken>[];
  final cancelledOnOpen = <bool>[];
  final previousCancelledOnOpen = <bool>[];
  final partFiles = <File>[];

  @override
  Future<Response<ResponseBody>> openStream(
    String url, {
    required CancelToken cancelToken,
  }) async {
    if (tokens.isNotEmpty) {
      previousCancelledOnOpen.add(tokens.last.isCancelled);
      expect(await partFiles.last.parent.exists(), isFalse);
    }
    tokens.add(cancelToken);
    cancelledOnOpen.add(cancelToken.isCancelled);
    final directories = await workRoot
        .list()
        .where((e) => e is Directory)
        .toList();
    expect(directories, hasLength(1));
    // 模拟已有部分下载，避免只对从未创建的文件断言清理成功。
    final part = File('${directories.single.path}/media.part');
    await part.writeAsBytes([1, 2, 3], flush: true);
    partFiles.add(part);
    throw DioException(
      requestOptions: RequestOptions(path: url),
      type: DioExceptionType.connectionError,
      error: const SocketException('模拟网络中断'),
    );
  }
}

class _UnexpectedTranscoder implements MediaTranscoder {
  @override
  Future<void> cancelSession(int sessionId) async =>
      throw StateError('下载失败测试不应调用媒体会话');

  @override
  Future<void> convertMp4ToGif({
    required String inputMp4Path,
    required String outputGifPath,
    int maxFps = 15,
    int maxWidth = 640,
    void Function(int sessionId)? onSessionStarted,
  }) async => throw StateError('下载失败测试不应转换动图');

  @override
  Future<void> downloadHlsToMp4({
    required String hlsUrl,
    required String outputMp4Path,
    void Function(int sessionId)? onSessionStarted,
  }) async => throw StateError('下载失败测试不应调用 HLS 下载');
}

class _UnexpectedStorageBridge implements StorageBridge {
  @override
  Future<String> saveFile({
    required String sourcePath,
    required String fileName,
    required String mimeType,
    String? customTreeUri,
  }) async => throw StateError('下载失败测试不应保存文件');

  @override
  Future<PickedDirectoryResult?> pickDirectory() async =>
      throw StateError('单元测试不应选择原生目录');

  @override
  Future<void> shareLogFile({
    required String filePath,
    String subject = 'XDownloader 运行日志',
  }) async => throw StateError('单元测试不应分享日志');

  @override
  Future<void> showToast(String message) async =>
      throw StateError('单元测试不应显示原生提示');
}

class _StreamClient extends AppHttpClient {
  _StreamClient(this.scenario);
  final String scenario;
  var calls = 0;
  final tokens = <CancelToken>[];
  @override
  Future<Response<ResponseBody>> openStream(
    String url, {
    required CancelToken cancelToken,
  }) async {
    calls++;
    tokens.add(cancelToken);
    final data = scenario == 'html'
        ? '<html>error</html>'.codeUnits
        : [255, 216, 255, 1, 2, 3];
    final headers = {
      'content-length': [
        '${scenario == 'short' ? data.length + 10 : data.length}',
      ],
      'content-type': [
        scenario == 'html' ? 'text/html' : 'application/octet-stream',
      ],
      if (scenario == 'partial') 'content-range': ['bytes 0-5/100'],
    };
    final body = Stream<List<int>>.fromIterable([
      data.sublist(0, 3),
      data.sublist(3),
    ]);
    final stream = scenario == 'broken'
        ? body.asyncExpand((chunk) async* {
            yield chunk;
            throw const HttpException('中断');
          })
        : body;
    return Response(
      requestOptions: RequestOptions(path: url),
      statusCode: scenario == 'partial' ? 206 : 200,
      headers: Headers.fromMap(headers),
      data: ResponseBody(
        stream.map((chunk) => Uint8List.fromList(chunk)),
        200,
        headers: headers,
      ),
    );
  }
}

class _RecordingStorage extends _UnexpectedStorageBridge {
  _RecordingStorage({required this.fail});
  final bool fail;
  var calls = 0;
  @override
  Future<String> saveFile({
    required String sourcePath,
    required String fileName,
    required String mimeType,
    String? customTreeUri,
  }) async {
    calls++;
    expect(await File(sourcePath).readAsBytes(), [255, 216, 255, 1, 2, 3]);
    if (fail) throw const FileSystemException('保存失败');
    return 'saved';
  }
}

class _BlockedStorage extends _UnexpectedStorageBridge {
  _BlockedStorage(this.completion);
  final Completer<String> completion;
  @override
  Future<String> saveFile({
    required String sourcePath,
    required String fileName,
    required String mimeType,
    String? customTreeUri,
  }) => completion.future;
}

class _NoService implements ForegroundServiceBridge {
  @override
  Future<void> stopService() async {}
  @override
  Future<bool> requestNotificationPermission() async => true;
  @override
  Future<void> updateProgress({
    required int activeCount,
    required int totalCount,
    required int progressPercent,
    required String title,
    required String subtitle,
  }) async {}
}
