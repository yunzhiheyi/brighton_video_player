import 'dart:async';
import 'dart:math';

import 'package:brighton_video_player/brighton_playback_engine.dart';

class MemoryTransport implements RangeTransport {
  MemoryTransport({int? total, this.handler, this.bytes})
    : total = total ?? bytes?.length ?? 20;
  final int total;
  final RawRangeResponse Function(ByteRange)? handler;
  final List<int>? bytes;
  final ranges = <ByteRange>[];
  final sources = <MediaSource>[];
  int cancellations = 0;
  int transferred = 0;
  bool closed = false;
  @override
  RangeTransportOperation open(MediaSource source, ByteRange range) {
    ranges.add(range);
    sources.add(source);
    final end = min(total, range.endExclusive);
    final response =
        handler?.call(range) ??
        (range.start >= total
            ? RawRangeResponse(
                statusCode: 416,
                headers: {'content-range': 'bytes */$total'},
                body: const Stream.empty(),
              )
            : RawRangeResponse(
                statusCode: 206,
                headers: {
                  'content-range': 'bytes ${range.start}-${end - 1}/$total',
                  'content-length': '${end - range.start}',
                  'etag': '"v1"',
                  'content-type': 'video/mp4',
                },
                body: Stream.value(
                  bytes?.sublist(range.start, end) ??
                      List.generate(
                        end - range.start,
                        (i) => (i + range.start) % 256,
                      ),
                ),
              ));
    return _Operation(
      RawRangeResponse(
        statusCode: response.statusCode,
        headers: response.headers,
        body: response.body.map((chunk) {
          transferred += chunk.length;
          return chunk;
        }),
      ),
      () => cancellations++,
    );
  }

  @override
  void close() {
    closed = true;
  }
}

class _Operation implements RangeTransportOperation {
  _Operation(this.value, this.onCancel);
  final RawRangeResponse value;
  final void Function() onCancel;
  bool cancelled = false;
  @override
  Future<RawRangeResponse> get response => Future.value(value);
  @override
  Future<void> get settled => Future.value();
  @override
  void cancel() {
    if (!cancelled) {
      cancelled = true;
      onCancel();
    }
  }
}

MediaSource memorySource({String id = 'a', bool immutable = true}) =>
    MediaSource(
      key: ResourceKey(
        tenant: 'test',
        permissionScope: 'public',
        contentId: id,
        assetVersion: 'v1',
      ),
      uri: Uri.parse('https://cdn.example/$id.mp4'),
      immutableVersion: immutable,
    );
