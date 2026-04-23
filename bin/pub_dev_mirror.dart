// Builds a static tree compatible with the hosted pub repository layout:
//   <out>/api/packages/<name>     — JSON (archive_url rewritten to public-base-url)
//   <out>/api/archives/<file>   — .tar.gz blobs
//
// Serve <out> at the root of an HTTP server, then:
//   export PUB_HOSTED_URL="<public-base-url>"   # no trailing slash
//   dart pub get

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const _userAgent =
    'pub-dev-mirror-tool/1.0 (+https://github.com/; offline mirror; respects cache headers)';

const _acceptV2 = 'application/vnd.pub.v2+json';

Future<void> main(List<String> args) async {
  final opts = _parseArgs(args);
  if (opts.help) {
    stdout.writeln('''
Download pub.dev package archives and API JSON for static hosting.

Usage: dart run bin/pub_dev_mirror.dart [options]

Options:
  --out <dir>              Output directory (default: mirror)
  --upstream <url>         Hosted pub root, no trailing slash (default: https://pub.dev)
  --public-base-url <url>  Where the mirror will be served; written into JSON (default: http://127.0.0.1:8765)
  --versions latest|all    latest = one version per package; all = every non-retracted version
  --max-packages <n>       Cap package count (0 = no limit)
  --parallel <n>           Concurrent archive downloads (default: 6)
  -h, --help               This text
''');
    exit(0);
  }

  final client = HttpClient();
  try {
    await _run(
      client: client,
      outDir: opts.out,
      upstream: opts.upstream,
      publicBase: opts.publicBase,
      versionsMode: opts.versions,
      maxPackages: opts.maxPackages,
      parallel: opts.parallel.clamp(1, 32),
    );
  } finally {
    client.close(force: true);
  }
}

class _Opts {
  _Opts({
    required this.help,
    required this.out,
    required this.upstream,
    required this.publicBase,
    required this.versions,
    required this.maxPackages,
    required this.parallel,
  });

  final bool help;
  final String out;
  final String upstream;
  final String publicBase;
  final String versions;
  final int maxPackages;
  final int parallel;
}

_Opts _parseArgs(List<String> args) {
  if (args.contains('-h') || args.contains('--help')) {
    return _Opts(
      help: true,
      out: 'mirror',
      upstream: 'https://pub.dev',
      publicBase: 'http://127.0.0.1:8765',
      versions: 'latest',
      maxPackages: 0,
      parallel: 6,
    );
  }

  var out = 'mirror';
  var upstream = 'https://pub.dev';
  var publicBase = 'http://127.0.0.1:8765';
  var versions = 'latest';
  var maxPackages = 0;
  var parallel = 6;

  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    String? next() {
      if (i + 1 >= args.length) {
        stderr.writeln('Missing value after $a');
        exit(64);
      }
      return args[++i];
    }

    if (a == '--out' || a == '-o') {
      out = next()!;
    } else if (a == '--upstream') {
      upstream = next()!;
    } else if (a == '--public-base-url') {
      publicBase = next()!;
    } else if (a == '--versions') {
      versions = next()!;
      if (versions != 'latest' && versions != 'all') {
        stderr.writeln('--versions must be latest or all');
        exit(64);
      }
    } else if (a == '--max-packages') {
      maxPackages = int.tryParse(next()!) ?? -1;
      if (maxPackages < 0) {
        stderr.writeln('Invalid --max-packages');
        exit(64);
      }
    } else if (a == '--parallel') {
      parallel = int.tryParse(next()!) ?? 0;
      if (parallel < 1) {
        stderr.writeln('Invalid --parallel');
        exit(64);
      }
    } else {
      stderr.writeln('Unknown argument: $a');
      exit(64);
    }
  }

  return _Opts(
    help: false,
    out: out,
    upstream: _trimTrailingSlash(upstream),
    publicBase: _trimTrailingSlash(publicBase),
    versions: versions,
    maxPackages: maxPackages,
    parallel: parallel,
  );
}

String _trimTrailingSlash(String u) {
  var s = u.trim();
  while (s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

Future<void> _run({
  required HttpClient client,
  required String outDir,
  required String upstream,
  required String publicBase,
  required String versionsMode,
  required int maxPackages,
  required int parallel,
}) async {
  final archivesDir = '$outDir/api/archives';
  final packagesApiDir = '$outDir/api/packages';
  await Directory(archivesDir).create(recursive: true);
  await Directory(packagesApiDir).create(recursive: true);

  stderr.writeln('Collecting package names from $upstream ...');
  final names = await _fetchAllPackageNames(client, upstream);
  stderr.writeln('Found ${names.length} package names.');
  final toProcess = maxPackages > 0 && maxPackages < names.length
      ? names.sublist(0, maxPackages)
      : names;
  stderr.writeln('Processing ${toProcess.length} packages (versions=$versionsMode).');

  var ok = 0;
  var skipped = 0;
  var failed = 0;

  for (var i = 0; i < toProcess.length; i++) {
    final name = toProcess[i];
    if ((i + 1) % 200 == 0 || i == 0) {
      stderr.writeln('[${i + 1}/${toProcess.length}] $name ...');
    }

    final uri = Uri.parse('$upstream/api/packages/${Uri.encodeComponent(name)}');
    late final Uint8List body;
    try {
      final res = await _getBytesWithRetry(client, uri, accept: _acceptV2);
      if (res.status == 404) {
        skipped++;
        continue;
      }
      if (res.status != 200) {
        stderr.writeln('FAIL metadata $name: HTTP ${res.status}');
        failed++;
        continue;
      }
      body = res.bytes;
    } catch (e) {
      stderr.writeln('FAIL metadata $name: $e');
      failed++;
      continue;
    }

    Map<String, dynamic> doc;
    try {
      doc = json.decode(utf8.decode(body)) as Map<String, dynamic>;
    } catch (e) {
      stderr.writeln('FAIL decode $name: $e');
      failed++;
      continue;
    }

    if (versionsMode == 'latest') {
      final latest = doc['latest'];
      if (latest is Map<String, dynamic>) {
        doc['versions'] = [Map<String, dynamic>.from(latest)];
      } else {
        doc['versions'] = <dynamic>[];
      }
    }

    final downloads = <_ArchiveTask>[];
    if (versionsMode == 'latest') {
      final latest = doc['latest'];
      if (latest is Map<String, dynamic>) {
        final u = latest['archive_url'] as String?;
        if (u != null) downloads.add(_ArchiveTask.fromUpstreamUrl(u));
      }
    } else {
      final versions = doc['versions'];
      if (versions is List) {
        for (final v in versions) {
          if (v is! Map<String, dynamic>) continue;
          if (v['retracted'] == true) continue;
          final u = v['archive_url'] as String?;
          if (u != null) downloads.add(_ArchiveTask.fromUpstreamUrl(u));
        }
      }
    }

    final upstreamArchivePrefix = '$upstream/api/archives/';
    final publicArchivePrefix = '$publicBase/api/archives/';
    final rewritten = _rewriteArchiveUrls(doc, upstreamArchivePrefix, publicArchivePrefix);

    final outJson = File('$packagesApiDir/$name');
    await outJson.writeAsString(
      const JsonEncoder.withIndent('  ').convert(rewritten),
    );

    await _downloadArchives(
      client: client,
      tasks: downloads,
      archivesDir: archivesDir,
      maxConcurrent: parallel,
    );

    ok++;
  }

  stderr.writeln('Done. ok=$ok skipped=$skipped failed=$failed out=$outDir');
}

dynamic _rewriteArchiveUrls(
  dynamic node,
  String upstreamPrefix,
  String publicPrefix,
) {
  if (node is String) {
    if (node.startsWith(upstreamPrefix)) {
      return publicPrefix + node.substring(upstreamPrefix.length);
    }
    return node;
  }
  if (node is List) {
    return node.map((e) => _rewriteArchiveUrls(e, upstreamPrefix, publicPrefix)).toList();
  }
  if (node is Map<String, dynamic>) {
    return node.map(
      (k, v) => MapEntry(k, _rewriteArchiveUrls(v, upstreamPrefix, publicPrefix)),
    );
  }
  return node;
}

Future<List<String>> _fetchAllPackageNames(HttpClient client, String upstream) async {
  final names = <String>[];
  Uri? next = Uri.parse('$upstream/api/package-names');

  while (next != null) {
    final res = await _getBytesWithRetry(client, next, accept: 'application/json');
    if (res.status != 200) {
      throw StateError('package-names failed: HTTP ${res.status} $next');
    }
    final map = json.decode(utf8.decode(res.bytes)) as Map<String, dynamic>;
    final list = map['packages'];
    if (list is List) {
      for (final e in list) {
        if (e is String) names.add(e);
      }
    }
    final nu = map['nextUrl'];
    next = nu is String && nu.isNotEmpty ? Uri.parse(nu) : null;
  }

  names.sort();
  return names;
}

class _HttpResult {
  _HttpResult(this.status, this.bytes);

  final int status;
  final Uint8List bytes;
}

Future<_HttpResult> _getBytesWithRetry(
  HttpClient client,
  Uri uri, {
  int attempts = 6,
  String? accept,
}) async {
  Object? lastErr;
  for (var i = 0; i < attempts; i++) {
    try {
      final req = await client.getUrl(uri);
      req.headers.set(HttpHeaders.userAgentHeader, _userAgent);
      if (accept != null) {
        req.headers.set(HttpHeaders.acceptHeader, accept);
      }
      final response = await req.close();
      final status = response.statusCode;
      if (status == 429 || status == 503) {
        await Future<void>.delayed(Duration(milliseconds: 400 * (1 << i)));
        continue;
      }
      final bytes = await _readResponseBytes(response);
      return _HttpResult(status, bytes);
    } catch (e) {
      lastErr = e;
      await Future<void>.delayed(Duration(milliseconds: 300 * (1 << i)));
    }
  }
  if (lastErr != null) throw lastErr;
  throw StateError('GET failed: $uri');
}

Future<Uint8List> _readResponseBytes(HttpClientResponse response) async {
  final b = BytesBuilder(copy: false);
  await for (final chunk in response) {
    b.add(chunk);
  }
  return b.takeBytes();
}

class _ArchiveTask {
  _ArchiveTask({required this.upstreamUrl, required this.fileName});

  final String upstreamUrl;
  final String fileName;

  factory _ArchiveTask.fromUpstreamUrl(String url) {
    final path = Uri.parse(url).pathSegments.last;
    return _ArchiveTask(upstreamUrl: url, fileName: path);
  }
}

Future<void> _downloadArchives({
  required HttpClient client,
  required List<_ArchiveTask> tasks,
  required String archivesDir,
  required int maxConcurrent,
}) async {
  final sem = Semaphore(maxConcurrent);
  await Future.wait(
    tasks.map((t) async {
      await sem.acquire();
      try {
        final dest = File('$archivesDir/${t.fileName}');
        if (await dest.exists() && await dest.length() > 0) return;

        final res = await _getBytesWithRetry(
          client,
          Uri.parse(t.upstreamUrl),
          accept: '*/*',
        );
        if (res.status != 200) {
          stderr.writeln('WARN archive ${t.fileName}: HTTP ${res.status}');
          return;
        }
        await dest.writeAsBytes(res.bytes, flush: true);
      } finally {
        sem.release();
      }
    }),
  );
}

class Semaphore {
  Semaphore(this._permits);

  int _permits;
  final _waiters = Queue<Completer<void>>();

  Future<void> acquire() async {
    if (_permits > 0) {
      _permits--;
      return;
    }
    final c = Completer<void>();
    _waiters.add(c);
    return c.future;
  }

  void release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete();
    } else {
      _permits++;
    }
  }
}
