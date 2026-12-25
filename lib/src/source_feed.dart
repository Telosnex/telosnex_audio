import 'dart:async';
import 'dart:developer' as developer;
import 'dart:typed_data';

import 'types.dart';

/// Reads the chunks that the engine asks for on a source track.
final class SourceFeed {
  SourceFeed({
    required this.format,
    required this.frames,
    required this.read,
    required this.playhead,
    required this.deliver,
    required this.fail,
  });

  final PcmFormat format;
  final int frames;
  final PcmReader read;

  /// The mixer position in source frames.
  final int Function() playhead;
  final void Function(int index, Int16List pcm) deliver;
  final void Function(Object error) fail;

  final Set<int> _pending = {};
  bool _running = false;
  bool _closed = false;

  void need(int index) {
    if (_closed) return;
    _pending.add(index);
    if (_running) return;
    _running = true;
    // Not in this call: it can come from inside the engine.
    scheduleMicrotask(_run);
  }

  void close() {
    _closed = true;
    _pending.clear();
  }

  Future<void> _run() async {
    try {
      while (!_closed && _pending.isNotEmpty) {
        final index = _next();
        _pending.remove(index);
        final start = index * format.sampleRate;
        final count = (frames - start).clamp(0, format.sampleRate);
        final pcm = await read(start, count);
        if (_closed) return;
        if (pcm.length != count * format.channels) {
          throw StateError(
            'The reader gave ${pcm.length} samples, not '
            '${count * format.channels}',
          );
        }
        deliver(index, pcm);
      }
    } catch (error, stackTrace) {
      if (_closed) return;
      close();
      developer.log(
        'a source track read failed',
        name: 'telosnex_audio',
        error: error,
        stackTrace: stackTrace,
      );
      fail(error);
    } finally {
      _running = false;
    }
  }

  /// The first chunk from the playhead on, else the last one behind it. After
  /// a seek, chunks around the old position wait.
  int _next() {
    final at = playhead() ~/ format.sampleRate;
    int? ahead;
    int? behind;
    for (final k in _pending) {
      if (k >= at) {
        if (ahead == null || k < ahead) ahead = k;
      } else if (behind == null || k > behind) {
        behind = k;
      }
    }
    // A chunk far ahead can be left from before a seek backwards.
    if (ahead != null && behind != null && ahead - at > 30) return behind;
    return ahead ?? behind!;
  }
}
