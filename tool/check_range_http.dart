import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:brighton_video_player/brighton_playback_engine.dart';

/// Real sockets and DartIoRangeTransport, separate from transport-double tests.
/// Exit 2 means the environment could not bind localhost; it is not a pass.
Future<void> main() async {
  late final HttpServer server;
  try {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  } on SocketException catch (error) {
    stderr.writeln(
      'BLOCKED: cannot listen on localhost '
      '(errno=${error.osError?.errorCode ?? 'unknown'}); HTTP checks not run.',
    );
    exitCode = 2;
    return;
  }
  final loader = Mp4RangeLoader(
    transport: DartIoRangeTransport(),
    requestTimeout: const Duration(seconds: 3),
  );
  final requests = <String, int>{};
  final proxy = Mp4LoopbackProxy(loader);
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  final proxyTail = Completer<void>();
  var sentProxyTail = false;
  final releaseTail = Completer<void>();
  final holdHeaders = Completer<void>();
  final pendingStarted = Completer<void>();
  final handlers = <Future<void>>[];
  var sentTail = false;
  Future<void> serve(HttpRequest request) async {
    final route = request.uri.path;
    requests.update(route, (value) => value + 1, ifAbsent: () => 1);
    try {
      final range = RegExp(
        r'^bytes=(\d+)-(\d+)$',
      ).firstMatch(request.headers.value('range') ?? '');
      if (range == null ||
          request.headers.value('accept-encoding') != 'identity') {
        request.response.statusCode = 400;
        await request.response.close();
        return;
      }
      final start = int.parse(range[1]!);
      final total = route == '/gateway-slow' ? 4 : 100;
      final last = min(total - 1, int.parse(range[2]!));
      if (route == '/pending') {
        if (!pendingStarted.isCompleted) pendingStarted.complete();
        await holdHeaders.future;
      }
      if (route == '/unsatisfiable' || start >= total) {
        request.response.statusCode = 416;
        request.response.headers.set('content-range', 'bytes */$total');
      } else {
        request.response.headers.contentType = ContentType('video', 'mp4');
        request.response.headers.set(
          'etag',
          route == '/changed' ? '"v2"' : '"v1"',
        );
        final full = route == '/ignored';
        request.response.statusCode = full ? 200 : 206;
        if (!full) {
          request.response.headers.set(
            'content-range',
            'bytes $start-$last/$total',
          );
        }
        request.response.contentLength = full ? total : last - start + 1;
        if (route == '/slow' || route == '/gateway-slow') {
          request.response.bufferOutput = false;
          request.response.add([0, 1]);
          await request.response.flush();
          if (route == '/slow') {
            await releaseTail.future;
            sentTail = true;
          } else {
            await proxyTail.future;
            sentProxyTail = true;
          }
          request.response.add([2, 3]);
        } else {
          request.response.add(
            full
                ? List.generate(100, (i) => i)
                : List.generate(last - start + 1, (i) => start + i),
          );
        }
      }
      await request.response.close();
    } catch (_) {
      // Disconnects are expected for cancelled requests and bounded 200 reads.
      request.response.done.ignore();
    }
  }

  final subscription = server.listen((request) {
    handlers.add(serve(request));
  });
  MediaSource source(String route, {String? etag}) => MediaSource(
    key: ResourceKey(
      tenant: 'http-check',
      permissionScope: 'public',
      contentId: route,
      assetVersion: 'v1',
    ),
    uri: Uri.parse('http://127.0.0.1:${server.port}$route'),
    expectedETag: etag,
  );
  Future<List<int>> consume(RangeReadLease lease) async {
    try {
      await lease.headers;
      return await lease.stream.expand((chunk) => chunk).toList();
    } finally {
      lease.cancel();
    }
  }

  void check(bool condition, String name) {
    if (!condition) throw StateError('FAIL $name');
    stdout.writeln('PASS $name');
  }

  Future<void> rejects(
    Future<Object?> future,
    Type expected,
    String name,
  ) async {
    try {
      await future;
    } catch (error) {
      check(error.runtimeType == expected, name);
      return;
    }
    throw StateError('FAIL $name: expected $expected');
  }

  try {
    check(
      (await consume(
            loader.read(source('/partial'), ByteRange(10, 14)),
          )).join(',') ==
          '10,11,12,13',
      'real 206 preserves nonzero offsets',
    );
    check(
      (await consume(
            loader.read(source('/ignored'), ByteRange(0, 4)),
          )).length ==
          4,
      'ignored zero Range has bounded output',
    );
    await rejects(
      consume(loader.read(source('/ignored'), ByteRange(10, 14))),
      RangeNotSupported,
      'ignored nonzero Range rejects shifted data',
    );
    await rejects(
      consume(loader.read(source('/unsatisfiable'), ByteRange(100, 104))),
      RangeNotSatisfiable,
      'real 416 preserves protocol error',
    );
    await rejects(
      consume(loader.read(source('/changed', etag: '"v1"'), ByteRange(0, 4))),
      RepresentationChanged,
      'real ETag mismatch rejects response',
    );
    final slow = loader.read(source('/slow'), ByteRange(0, 4));
    await slow.headers;
    final first = Completer<void>();
    final data = <int>[];
    final stream = slow.stream.listen((chunk) {
      data.addAll(chunk);
      if (!first.isCompleted) first.complete();
    });
    await first.future.timeout(const Duration(seconds: 2));
    check(
      data.length == 2 && !sentTail,
      'first bytes arrive before response tail',
    );
    releaseTail.complete();
    await slow.done;
    await stream.cancel();
    check(data.join(',') == '0,1,2,3', 'slow response completes in order');
    final a = loader.read(source('/shared'), ByteRange(0, 4));
    final b = loader.read(source('/shared'), ByteRange(0, 4));
    final bData = consume(b);
    a.cancel();
    check(
      (await bData).length == 4 && requests['/shared'] == 1,
      'one lease cancellation preserves shared HTTP request',
    );
    final pending = loader.read(source('/pending'), ByteRange(0, 4));
    final pendingData = consume(pending);
    final cancelled = rejects(
      pendingData,
      RangeRequestCancelled,
      'last lease cancels real pending HTTP headers',
    );
    await pendingStarted.future.timeout(const Duration(seconds: 2));
    pending.cancel();
    await cancelled;
    final openingTransport = DartIoRangeTransport();
    final openingOperation = openingTransport.open(
      source('/cancel-opening'),
      ByteRange(0, 4),
    );
    final openingCancelled = rejects(
      openingOperation.response,
      RangeRequestCancelled,
      'cancellation before TCP opening settles owns the request error',
    );
    openingOperation.cancel();
    await openingCancelled;
    await openingOperation.settled.timeout(const Duration(seconds: 3));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    openingTransport.close();
    final uri = await proxy.register(source('/gateway'));
    final request = await client.getUrl(uri);
    request.headers.set('range', 'bytes=7-12');
    final response = await request.close();
    final bytes = await response.expand((e) => e).toList();
    check(
      response.statusCode == 206 &&
          bytes.join(',') == '7,8,9,10,11,12' &&
          response.headers.value('content-range') == 'bytes 7-12/100',
      'native-style GET receives exact proxy range',
    );
    final suffixRequest = await client.getUrl(uri);
    suffixRequest.headers.set('range', 'bytes=-3');
    final suffix = await suffixRequest.close();
    check(
      (await suffix.expand((e) => e).toList()).join(',') == '97,98,99',
      'proxy suffix GET',
    );
    final head = await (await client.openUrl('HEAD', uri)).close();
    check(
      head.statusCode == 200 &&
          head.contentLength == 100 &&
          (await head.expand((e) => e).toList()).isEmpty,
      'proxy HEAD has length and no body',
    );
    final slowUri = await proxy.register(source('/gateway-slow'));
    final slowResponse = await (await client.getUrl(slowUri)).close();
    final proxyFirst = Completer<void>();
    final proxyBytes = <int>[];
    final bodyDone = Completer<void>();
    final proxyStream = slowResponse.listen(
      (chunk) {
        proxyBytes.addAll(chunk);
        if (!proxyFirst.isCompleted) proxyFirst.complete();
      },
      onDone: bodyDone.complete,
      onError: bodyDone.completeError,
    );
    await proxyFirst.future.timeout(const Duration(seconds: 2));
    check(
      proxyBytes.length == 2 && !sentProxyTail,
      'proxy forwards bytes before upstream tail',
    );
    proxyTail.complete();
    await bodyDone.future.timeout(const Duration(seconds: 2));
    await proxyStream.cancel();
    check(
      proxyBytes.join(',') == '0,1,2,3',
      'proxy slow stream completes without buffering a full window',
    );
    proxy.revoke(uri);
    final revoked = await (await client.getUrl(uri)).close();
    check(revoked.statusCode == 404, 'revoked proxy route cannot fetch origin');
    await revoked.drain<void>();
    stdout.writeln('HTTP_RESULTS passed=16 failed=0');
  } catch (error, stack) {
    stderr.writeln('$error\n$stack');
    exitCode = 1;
  } finally {
    if (!releaseTail.isCompleted) releaseTail.complete();
    if (!holdHeaders.isCompleted) holdHeaders.complete();
    if (!proxyTail.isCompleted) proxyTail.complete();
    client.close(force: true);
    await proxy.close();
    await loader.close();
    await server.close(force: true);
    await subscription.cancel();
    await Future.wait(handlers).timeout(const Duration(seconds: 5));
  }
}
