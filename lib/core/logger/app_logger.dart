import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

enum LogLevel { debug, info, warn, error }

/// 私有目录中的滚动日志。文件操作共用队列，避免读取、清理与写入冲突。
class AppLogger {
  AppLogger();

  static final AppLogger instance = AppLogger();
  static const int _maxBytes = 10 * 1024 * 1024;
  static final RegExp _fileName = RegExp(r'^xdownloader_(\d{8})\.log$');

  // Cookie 和认证头可能含空格或分号，按完整头值脱敏。
  static final RegExp _headers = RegExp(
    r'''(?<![\w-])(["']?(?:cookie|set-cookie|authorization)["']?\s*[:=]\s*)(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\r\n&,}]+)''',
    caseSensitive: false,
  );
  static final RegExp _credentials = RegExp(
    r'''(?<![\w-])(["']?(?:auth_token|ct0|x-csrf-token|password)["']?\s*[:=]\s*)(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s&;,"'<>}\]]+)''',
    caseSensitive: false,
  );
  static final RegExp _bearer = RegExp(
    r'''\b(bearer\s+)[^\s,;"'<>}\]&]+''',
    caseSensitive: false,
  );

  Directory? _logDirectory;
  Future<void> _writeChain = Future<void>.value();

  /// 保留普通查询参数，包括 Syndication URL 的公开 token。
  static String sanitize(String input) {
    var result = input.replaceAllMapped(
      _headers,
      (match) => '${match[1]}[REDACTED]',
    );
    result = result.replaceAllMapped(
      _credentials,
      (match) => '${match[1]}[REDACTED]',
    );
    return result.replaceAllMapped(_bearer, (match) => '${match[1]}[REDACTED]');
  }

  /// 默认使用应用私有文件目录下的 logs；测试可注入独立临时目录。
  Future<void> init({Directory? customLogDir}) => _enqueue(() async {
    if (customLogDir != null) {
      await customLogDir.create(recursive: true);
      _logDirectory = customLogDir;
    }
    await _ensureDirectory();
    await _cleanup();
  });

  void debug(
    String tag,
    String message, {
    Object? error,
    StackTrace? stackTrace,
  }) => _log(LogLevel.debug, tag, message, error, stackTrace);

  void info(
    String tag,
    String message, {
    Object? error,
    StackTrace? stackTrace,
  }) => _log(LogLevel.info, tag, message, error, stackTrace);

  void warn(
    String tag,
    String message, {
    Object? error,
    StackTrace? stackTrace,
  }) => _log(LogLevel.warn, tag, message, error, stackTrace);

  void error(
    String tag,
    String message, {
    Object? error,
    StackTrace? stackTrace,
  }) => _log(LogLevel.error, tag, message, error, stackTrace);

  void _log(
    LogLevel level,
    String tag,
    String message,
    Object? error,
    StackTrace? stackTrace,
  ) {
    final now = DateTime.now();
    final safeTag = sanitize(tag).replaceAll(RegExp(r'[\r\n\]]'), ' ');
    final entry = StringBuffer(
      '[${_timestamp(now)}] [${level.name.toUpperCase()}] [$safeTag] ',
    )..writeln(_indent(sanitize(message)));
    if (error != null) {
      entry.writeln('    异常：${_indent(sanitize(error.toString()))}');
    }
    if (stackTrace != null) {
      entry.writeln('    堆栈：${_indent(sanitize(stackTrace.toString()))}');
    }
    unawaited(
      _enqueue(() async {
        final directory = await _ensureDirectory();
        await _cleanup();
        final file = File(
          path.join(directory.path, 'xdownloader_${_date(now)}.log'),
        );
        await file.writeAsString(
          entry.toString(),
          mode: FileMode.append,
          flush: true,
        );
        // 大条目也不能让磁盘占用持续超出上限。
        await _cleanup();
      }).catchError((Object _, StackTrace _) {
        // 不打印原始异常，避免文件系统报错中携带敏感路径或凭据。
        try {
          stderr.writeln('应用日志写入失败，请检查存储空间或稍后重试。');
        } catch (_) {
          // 标准错误流不可用时仍不影响应用的主要功能。
        }
      }),
    );
  }

  Future<String> readRecentLogs({int maxLines = 500}) => _enqueue(() async {
    if (maxLines < 1) {
      throw RangeError.value(maxLines, 'maxLines', '日志行数须大于 0。');
    }
    await _ensureDirectory();
    await _cleanup();
    final files = await _listFiles();
    final result = Queue<String>();
    for (final file in files.reversed) {
      final remaining = maxLines - result.length;
      final tail = Queue<String>();
      await for (final line in _lines(file)) {
        tail.add(sanitize(line));
        if (tail.length > remaining) tail.removeFirst();
      }
      for (final line in tail.toList().reversed) {
        result.addFirst(line);
      }
      if (result.length >= maxLines) break;
    }
    return result.join('\n');
  });

  Future<File?> getLatestLogFile() => _enqueue(() async {
    await _ensureDirectory();
    await _cleanup();
    final files = await _listFiles();
    return files.isEmpty ? null : files.last;
  });

  /// 按日期合并保留期内的日志，输出至应用私有缓存目录。
  Future<File?> exportMergedLogFile() => _enqueue(() async {
    await _ensureDirectory();
    await _cleanup();
    final files = await _listFiles();
    if (files.isEmpty) return null;
    final cache = await getTemporaryDirectory();
    final exportDirectory = await Directory(
      path.join(cache.path, 'xdownloader_log_exports'),
    ).create(recursive: true);
    final expiredBefore = DateTime.now().subtract(const Duration(days: 1));
    await for (final entry in exportDirectory.list(followLinks: false)) {
      if (entry is Directory &&
          (await entry.stat()).modified.isBefore(expiredBefore)) {
        await entry.delete(recursive: true);
      }
    }
    final retained = await exportDirectory
        .list()
        .where((e) => e is Directory)
        .toList();
    var retainedBytes = 0;
    for (final directory in retained) {
      await for (final file in (directory as Directory).list(recursive: true)) {
        if (file is File) retainedBytes += await file.length();
      }
    }
    if (retainedBytes > 50 * 1024 * 1024) {
      throw const FileSystemException('近期日志导出缓存已达上限，请稍后重试。');
    }
    final uniqueDirectory = await exportDirectory.createTemp('export_');
    final output = File(
      path.join(uniqueDirectory.path, 'xdownloader_logs.log'),
    );
    final sink = output.openWrite();
    // 立即监听异步文件错误，避免关闭输出流之前出现未处理异常。
    Object? sinkError;
    final done = sink.done.then<void>(
      (_) {},
      onError: (Object error, StackTrace _) {
        sinkError = error;
      },
    );
    var success = false;
    try {
      for (final file in files) {
        await for (final line in _lines(file)) {
          sink.writeln(sanitize(line));
        }
      }
      await sink.flush();
      await sink.close();
      await done;
      if (sinkError != null) throw const FileSystemException('日志导出失败。');
      success = true;
    } finally {
      if (!success) {
        try {
          await sink.close();
        } catch (_) {}
        await uniqueDirectory.delete(recursive: true);
      }
    }
    if (sinkError != null) throw FileSystemException('日志导出失败，请稍后重试。');
    return output;
  });

  Future<void> clearLogs() => _enqueue(() async {
    await _ensureDirectory();
    for (final file in await _listFiles()) {
      await file.delete();
    }
  });

  Future<Directory> _ensureDirectory() async {
    final directory =
        _logDirectory ??
        Directory(
          path.join((await getApplicationSupportDirectory()).path, 'logs'),
        );
    await directory.create(recursive: true);
    _logDirectory = directory;
    return directory;
  }

  Future<List<File>> _listFiles() async {
    final files = <File>[];
    await for (final entity in _logDirectory!.list(followLinks: false)) {
      if (entity is File && _fileName.hasMatch(path.basename(entity.path))) {
        files.add(entity);
      }
    }
    files.sort(
      (a, b) => path.basename(a.path).compareTo(path.basename(b.path)),
    );
    return files;
  }

  Future<void> _cleanup() async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final cutoff = DateTime(today.year, today.month, today.day - 7);
    final retained = <(File, int)>[];
    var total = 0;
    for (final file in await _listFiles()) {
      final date = _fileName.firstMatch(path.basename(file.path))![1]!;
      final day = DateTime(
        int.parse(date.substring(0, 4)),
        int.parse(date.substring(4, 6)),
        int.parse(date.substring(6, 8)),
      );
      if (day.isBefore(cutoff)) {
        await file.delete();
      } else {
        final size = await file.length();
        retained.add((file, size));
        total += size;
      }
    }
    for (final (file, size) in retained) {
      if (total <= _maxBytes) break;
      await file.delete();
      total -= size;
    }
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final operation = _writeChain.then((_) => action());
    _writeChain = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operation;
  }

  Stream<String> _lines(File file) => file
      .openRead()
      .transform(const Utf8Decoder(allowMalformed: true))
      .transform(const LineSplitter());

  static String _indent(String text) =>
      text.replaceAll(RegExp(r'\r\n?|\n'), '\n    ');

  static String _date(DateTime time) =>
      '${time.year.toString().padLeft(4, '0')}'
      '${_two(time.month)}${_two(time.day)}';

  static String _timestamp(DateTime time) =>
      '${time.year.toString().padLeft(4, '0')}-${_two(time.month)}-${_two(time.day)} '
      '${_two(time.hour)}:${_two(time.minute)}:${_two(time.second)}.'
      '${time.millisecond.toString().padLeft(3, '0')}';

  static String _two(int value) => value.toString().padLeft(2, '0');
}
