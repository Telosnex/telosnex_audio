// The web engine (ADR D14, D15). The Track core runs as WebAssembly in an
// AudioWorklet (lib/web/telosnex_audio_worklet.js); a worker keeps the
// backing store (lib/web/telosnex_audio_storage.js). Dart sends commands
// and PCM over MessagePorts and keeps the last state the worklet posted, so
// no call waits (D10).
//
// Clock: the engine clock is the AudioContext render clock (the frame being
// rendered, in ns). The worklet's device delay is baseLatency +
// outputLatency; nowNs() maps the heard time from getOutputTimestamp() back
// to the render clock with the same delay.
//
// ManualDevice runs the same core on this thread, for tests.
import 'dart:async';
import 'dart:developer' as developer;
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'source_feed.dart';
import 'types.dart';
import 'web_runtime.g.dart';

/// The URL of a web runtime file, relative to the document base URI.
///
/// In an app, the build hook installs the files in
/// web/kiln/telosnex_audio/ (kiln ADR 002 D1, D8).
/// `flutter test --platform chrome` runs no web hook but serves
/// package:telosnex_audio/ at packages/telosnex_audio/, and
/// `kiln:web install-dev` puts the files in lib/web/. Each URL has
/// the query `v=<webRuntimeVersion>`, so a browser does not use a cached file
/// of another version (ADR 002 D7).
String webRuntimeUrl(String file, {bool test = false}) =>
    '${test ? _testAssetBase : _appAssetBase}/$file?v=$webRuntimeVersion';
const _appAssetBase = 'kiln/telosnex_audio';
const _testAssetBase = 'packages/telosnex_audio/web';
bool _testAssets = false;
String _assetUrl(String file) => webRuntimeUrl(file, test: _testAssets);

bool get engineSupported =>
    globalContext.has('AudioWorkletNode') && globalContext.has('WebAssembly');

Future<MicrophonePermission> microphonePermission() async {
  final permissions = web.window.navigator.permissions;
  try {
    final status = await permissions
        .query(JSObject()..['name'] = 'microphone'.toJS)
        .toDart;
    return switch (status.state) {
      'granted' => MicrophonePermission.granted,
      'denied' => MicrophonePermission.denied,
      _ => MicrophonePermission.notDetermined,
    };
  } catch (_) {
    // A browser without the "microphone" permission name.
    return MicrophonePermission.notDetermined;
  }
}

Future<MicrophonePermission> requestMicrophonePermission() async {
  final (stream, error) = await _getUserMedia(
    web.MediaStreamConstraints(audio: true.toJS),
  );
  if (stream != null) {
    for (final t in stream.getTracks().toDart) {
      t.stop();
    }
    return MicrophonePermission.granted;
  }
  if (_isPermissionError(error)) return MicrophonePermission.denied;
  throw AudioEngineException(
    -4,
    'requestMicrophonePermission: getUserMedia failed: $error',
  );
}

/// getUserMedia: the stream, or the name of the error (a DOMException's
/// name). The rejection is read in JS: what a caught JS error looks like in
/// Dart differs between dart2js and dart2wasm.
Future<(web.MediaStream?, String?)> _getUserMedia(
  web.MediaStreamConstraints constraints,
) {
  final navigator = web.window.navigator as JSObject;
  // Pages that are not a secure context have no mediaDevices.
  if (!navigator.has('mediaDevices')) {
    return Future.value((null, 'SecurityError'));
  }
  final done = Completer<(web.MediaStream?, String?)>();
  web.window.navigator.mediaDevices
      .getUserMedia(constraints)
      .callMethod<JSAny?>(
        'then'.toJS,
        ((web.MediaStream s) => done.complete((s, null))).toJS,
        ((JSAny? reason) {
          var name = 'Error';
          if (reason.isA<JSObject>()) {
            final n = (reason! as JSObject)['name'];
            if (n.isA<JSString>()) name = (n! as JSString).toDart;
          }
          done.complete((null, name));
        }).toJS,
      );
  return done.future;
}

bool _isPermissionError(String? name) =>
    name == 'NotAllowedError' || name == 'SecurityError';

/// The device could not start, which can mean that the browser does not open
/// a second microphone next to the current one.
bool _isBusyError(String? name) =>
    name == 'NotReadableError' || name == 'AbortError';

Future<AudioEngine> openEngine({
  required EngineDevice device,
  required AudioProcessingConfig processing,
  String? spillDir,
}) {
  if (!engineSupported) {
    throw UnsupportedError('This browser has no AudioWorklet or WebAssembly');
  }
  return _WebEngine.open(device, processing);
}

@JS('WebAssembly.compile')
external JSPromise<JSObject> _wasmCompile(JSArrayBuffer bytes);

const _kTrackStarted = 1;
const _kTrackStarved = 2;
const _kTrackResumed = 3;
const _kTrackEnded = 4;
const _kTrackFailed = 5;
const _kTrackFlushed = 6;

const _kPlay = 0;
const _kPause = 1;
const _kSeek = 2;
const _kRate = 3;
const _kGain = 4;
const _kFlush = 5;

const _kMaxTracks = 8;
const _kAheadSeconds = 30;
const _kMaxSeconds = 2 * 60 * 60;
const _kMaxSourceSeconds = 1000 * 60 * 60;

String _errorText(int code) => switch (code) {
  -1 => 'invalid argument',
  -2 => 'no free track (8 maximum)',
  -3 => 'no such track',
  -4 => 'device error',
  -5 => 'unsupported format',
  -6 => 'command queue full',
  -9 => 'no microphone permission',
  AudioEngineException.captureRevoked => 'revoked',
  _ => 'error $code',
};

JSObject _msg(String type, [Map<String, Object?> fields = const {}]) {
  final m = JSObject()..['t'] = type.toJS;
  for (final MapEntry(:key, :value) in fields.entries) {
    m[key] = switch (value) {
      null => null,
      final int v => v.toJS,
      final double v => v.toJS,
      final bool v => v.toJS,
      final String v => v.toJS,
      _ => value as JSAny,
    };
  }
  return m;
}

JSObject _bufferOf(JSTypedArray a) => a.getProperty<JSObject>('buffer'.toJS);

extension type _Message(JSObject _) implements JSObject {
  external String get t;
  external num get id;
}

/// A startCapture or selectInput that waits for the browser. getUserMedia
/// cannot be cancelled, so revoke() ends the wait instead, and a microphone
/// that opens later is stopped before it connects.
final class _MicRequest {
  _MicRequest(this.op);

  /// 'startCapture' or 'selectInput'.
  final String op;
  final Completer<void> _revoked = Completer<void>();

  /// The result of the request.
  late final Future<void> done;

  /// Completes with [done], without its error.
  late final Future<void> settled;

  bool get isStart => op == 'startCapture';
  bool get isRevoked => _revoked.isCompleted;

  void revoke() {
    if (!isRevoked) _revoked.complete();
  }

  AudioEngineException get _error => AudioEngineException(
    AudioEngineException.captureRevoked,
    '$op: ${_errorText(AudioEngineException.captureRevoked)}',
  );

  /// Call after each await: a revoke can run before the caller continues.
  void check() {
    if (isRevoked) throw _error;
  }

  /// The result of [work], or the revoked error as soon as revoke() runs.
  /// [discard] gets a result that arrives after that.
  Future<T> wait<T>(Future<T> work, {void Function(T)? discard}) {
    final result = Completer<T>();
    work.then(
      (value) {
        if (isRevoked) {
          discard?.call(value);
        } else {
          result.complete(value);
        }
      },
      onError: (Object e, StackTrace st) {
        if (!isRevoked) result.completeError(e, st);
      },
    );
    _revoked.future.then((_) {
      if (!result.isCompleted) result.completeError(_error);
    });
    return result.future;
  }
}

final class _WebEngine implements AudioEngine {
  _WebEngine._(this._processing, this._manual);

  static Future<_WebEngine> open(
    EngineDevice device,
    AudioProcessingConfig processing,
  ) async {
    final e = _WebEngine._(processing, device is ManualDevice ? device : null);
    try {
      await e._start();
    } catch (_) {
      await e.close();
      rethrow;
    }
    return e;
  }

  final AudioProcessingConfig _processing;
  final ManualDevice? _manual;

  web.AudioContext? _ctx;
  web.AudioWorkletNode? _node;
  JSObject? _core; // ManualDevice: TsnxCore on this thread
  web.Worker? _worker;
  final String _session =
      '${DateTime.now().microsecondsSinceEpoch}-'
      '${math.Random().nextInt(1 << 30)}';

  final Map<int, _WebTrack> _tracks = {};
  int _nextId = 1;
  bool _closed = false;
  int _lastTickNs = 0;
  int _manualNowNs = 0;
  double _latencySeconds = 0;
  Timer? _latencyTimer;
  bool _latencyFixed = false;

  // Output demand (the native idle stop): the context is suspended after
  // 3 s with nothing to play and no capture, and resumed on demand.
  static const _idleStop = Duration(seconds: 3);
  Timer? _idleTimer;
  DateTime _lastDemand = DateTime.now();
  bool _suspending = false;
  bool _capturing = false;
  bool _idlePosted = false;
  String _ctxState = 'suspended';
  final List<(web.EventTarget, String, JSFunction)> _listeners = [];

  // Capture and devices.
  final StreamController<CaptureFrame> _capture =
      StreamController<CaptureFrame>.broadcast(sync: true);
  final StreamController<RouteChange> _routes =
      StreamController<RouteChange>.broadcast();
  web.MediaStream? _mic;
  web.MediaStreamAudioSourceNode? _micSource;
  // The input of the open microphone, or of the next startCapture.
  String? _inputId;
  // At most one request opens a microphone at a time.
  _MicRequest? _micRequest;
  // stopCapture() and close() increment it. Calls from before are revoked.
  int _captureEpoch = 0;
  // The sink that setSinkId accepted; null: the default.
  String? _outputId;
  RouteChange? _published;
  List<AudioDevice> _inputs = const [];
  List<AudioDevice> _outputs = const [
    AudioDevice(id: 'default', name: 'System default'),
  ];

  Future<void> _start() async {
    var wasmResponse = await web.window
        .fetch(_assetUrl('telosnex_audio.wasm').toJS)
        .toDart;
    if (wasmResponse.status == 404 && !_testAssets) {
      _testAssets = true;
      wasmResponse = await web.window
          .fetch(_assetUrl('telosnex_audio.wasm').toJS)
          .toDart;
    }
    if (!wasmResponse.ok) {
      throw AudioEngineException(
        -4,
        'telosnex_audio.wasm: HTTP ${wasmResponse.status}',
      );
    }
    final wasm = await wasmResponse.arrayBuffer().toDart;

    final worker = web.Worker(_assetUrl('telosnex_audio_storage.js').toJS);
    _worker = worker;
    worker.postMessage(_msg('init', {'session': _session}));
    final channel = web.MessageChannel();
    worker.postMessage(
      _msg('port', {'port': channel.port2}),
      <JSObject>[channel.port2].toJS,
    );

    final manual = _manual;
    if (manual != null) {
      await _loadCoreScript();
      final module = await _wasmCompile(wasm).toDart;
      final post = ((JSObject m, [JSAny? _]) => _onCore(m)).toJS;
      _core = (globalContext['TsnxCore']! as JSFunction).callAsConstructor(
        module,
        post,
        48000.toJS,
      );
      _send(_msg('storage', {'port': channel.port1}));
      _send(_msg('delay', {'ns': manual.delay.inMicroseconds * 1000}));
      _outputs = const [];
      return;
    }

    final ctx = web.AudioContext(
      web.AudioContextOptions(
        latencyHint: 'interactive'.toJS,
        sampleRate: 48000,
      ),
    );
    _ctx = ctx;
    await ctx.audioWorklet
        .addModule(_assetUrl('telosnex_audio_worklet.js'))
        .toDart;
    final options = JSObject()..['wasm'] = wasm;
    final node = web.AudioWorkletNode(
      ctx,
      'telosnex-audio',
      web.AudioWorkletNodeOptions(
        numberOfInputs: 1,
        numberOfOutputs: 1,
        outputChannelCount: <JSNumber>[2.toJS].toJS,
        processorOptions: options,
      ),
    );
    _node = node;
    node.port.onmessage = ((web.MessageEvent e) {
      _onCore(e.data! as JSObject);
    }).toJS;
    node.onprocessorerror = ((web.Event _) {
      developer.log('worklet processor error', name: 'telosnex_audio');
      for (final t in _tracks.values) {
        t._emit(const TrackFailed('audio worklet failed'));
      }
    }).toJS;
    node.connect(ctx.destination);
    _send(_msg('storage', {'port': channel.port1}), <JSObject>[channel.port1]);
    _updateLatency();
    _latencyTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _updateLatency(),
    );
    _ctxState = ctx.state;
    _listen(ctx, 'statechange', (web.Event _) => _onStateChange());
    _idleTimer = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _checkIdle(),
    );
    // Autoplay rules: the context runs after the first user gesture.
    unawaited(_resume());
    for (final type in ['pointerdown', 'keydown', 'touchend']) {
      _listen(web.document, type, (web.Event _) => unawaited(_resume()));
    }
    final media = web.window.navigator.mediaDevices;
    _listen(media, 'devicechange', (web.Event _) async {
      await _refreshDevices();
      _publishRoutes();
    });
    await _refreshDevices();
    _published = _routeState();
  }

  RouteChange _routeState() => RouteChange(
    inputs: _inputs,
    outputs: _outputs,
    currentInput: _current(_inputs, _inputId),
    currentOutput: _current(_outputs, _outputId),
  );

  // Sends a RouteChange when the lists or a current device changed.
  void _publishRoutes() {
    if (_closed || _routes.isClosed || _manual != null) return;
    final now = _routeState();
    final last = _published;
    _published = now;
    if (last != null &&
        _sameDevices(last.inputs, now.inputs) &&
        _sameDevices(last.outputs, now.outputs) &&
        last.currentInput == now.currentInput &&
        last.currentOutput == now.currentOutput) {
      return;
    }
    _routes.add(now);
  }

  static bool _sameDevices(List<AudioDevice> a, List<AudioDevice> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  // The selected entry, or "default" (the first entry) when nothing is
  // selected or the device is gone. Browsers do not give a kind.
  CurrentDevice? _current(List<AudioDevice> list, String? selected) {
    if (_manual != null || list.isEmpty) return null;
    final want = selected ?? 'default';
    final d = list.firstWhere((d) => d.id == want, orElse: () => list.first);
    return CurrentDevice(id: d.id, name: d.name, kind: AudioDeviceKind.other);
  }

  void _listen(
    web.EventTarget target,
    String type,
    void Function(web.Event) fn,
  ) {
    final f = fn.toJS;
    target.addEventListener(type, f);
    _listeners.add((target, type, f));
  }

  Future<void> _resume() async {
    _lastDemand = DateTime.now();
    final ctx = _ctx;
    if (ctx == null || _closed || ctx.state == 'running') return;
    try {
      await ctx.resume().toDart;
    } catch (_) {
      // Not allowed yet; a later gesture retries.
    }
  }

  void _onStateChange() {
    final ctx = _ctx;
    if (ctx == null) return;
    final was = _ctxState;
    _ctxState = ctx.state;
    if (was == 'running' && _ctxState != 'running') {
      // The engine suspends only when nothing plays. Otherwise the browser
      // stopped the output (an interruption or a device change) and the
      // audio in its buffer was not heard (ADR I10).
      if (!_suspending) _send(_msg('restart'));
      _suspending = false;
      _postIdle();
    }
  }

  bool get _hasDemand =>
      _capturing ||
      _tracks.values.any((t) {
        final w = t._words;
        final status = w == null ? 0 : w[1].toInt();
        return t._wantsPlay ||
            status == TrackStatus.playing.index ||
            status == TrackStatus.starved.index;
      });

  void _checkIdle() {
    final ctx = _ctx;
    if (ctx == null || _closed) return;
    if (_hasDemand) {
      _lastDemand = DateTime.now();
      return;
    }
    if (ctx.state != 'running' ||
        DateTime.now().difference(_lastDemand) < _idleStop) {
      return;
    }
    _suspending = true;
    unawaited(
      ctx.suspend().toDart.then(
        (_) {},
        onError: (Object _) {
          _suspending = false;
        },
      ),
    );
  }

  /// Without rendering, the worklet applies commands only when asked.
  void _postIdle() {
    final ctx = _ctx;
    if (ctx == null || ctx.state == 'running' || _idlePosted) return;
    _idlePosted = true;
    scheduleMicrotask(() {
      _idlePosted = false;
      if (!_closed) _node?.port.postMessage(_msg('idle'));
    });
  }

  static Future<void> _loadCoreScript() async {
    if (globalContext.has('TsnxCore')) return;
    final script = web.document.createElement('script') as web.HTMLScriptElement
      ..src = _assetUrl('telosnex_audio_worklet.js');
    final done = Completer<void>();
    script
      ..onload = ((web.Event _) => done.complete()).toJS
      ..onerror = ((web.Event _) => done.completeError(
        const AudioEngineException(-4, 'telosnex_audio_worklet.js failed'),
      )).toJS;
    web.document.head!.append(script);
    await done.future;
  }

  void _updateLatency() {
    final ctx = _ctx;
    if (ctx == null || _latencyFixed) return;
    double seconds(String name) {
      final v = ctx.getProperty<JSAny?>(name.toJS);
      return v.isA<JSNumber>() ? (v! as JSNumber).toDartDouble : 0;
    }

    final latency = seconds('baseLatency') + seconds('outputLatency');
    if ((latency - _latencySeconds).abs() < 0.001 && _latencyTimer != null) {
      return;
    }
    _latencySeconds = latency;
    _send(_msg('delay', {'ns': (latency * 1e9).round()}));
  }

  void _send(JSObject msg, [List<JSObject>? transfer]) {
    final core = _core;
    if (core != null) {
      core.callMethod('handle'.toJS, msg);
      return;
    }
    final node = _node;
    if (node == null) return;
    if (transfer == null) {
      node.port.postMessage(msg);
    } else {
      node.port.postMessage(msg, transfer.toJS);
    }
    _postIdle();
  }

  void _toStorage(JSObject msg, [List<JSObject>? transfer]) {
    final w = _worker;
    if (w == null) return;
    if (transfer == null) {
      w.postMessage(msg);
    } else {
      w.postMessage(msg, transfer.toJS);
    }
  }

  void _checkOpen() {
    if (_closed) throw StateError('AudioEngine is closed');
  }

  // ---- Messages ----

  void _onCore(JSObject raw) {
    if (_closed) return;
    final m = raw as _Message;
    switch (m.t) {
      case 'tick':
        _lastTickNs = (m['now']! as JSNumber).toDartDouble.round();
        final s = (m['s']! as JSFloat64Array).toDart;
        for (var i = 0; i + 9 <= s.length; i += 9) {
          final t = _tracks[s[i].toInt()];
          if (t == null) continue;
          t._words = Float64List.sublistView(s, i, i + 9);
          // The status now covers the demand from play().
          if (s[i + 1] != TrackStatus.idle.index &&
              s[i + 1] != TrackStatus.paused.index) {
            t._wantsPlay = false;
          }
        }
        final e = (m['e']! as JSFloat64Array).toDart;
        for (var i = 0; i + 3 <= e.length; i += 3) {
          _onEvent(e[i].toInt(), e[i + 1].toInt(), e[i + 2].toInt());
        }
      case 'need':
        _tracks[m.id.toInt()]?._feed?.need((m['k']! as JSNumber).toDartInt);
      case 'cap':
        if (!_capture.hasListener) return;
        _capture.add(
          CaptureFrame(
            pcm: (m['pcm']! as JSInt16Array).toDart,
            sampleRate: (m['rate']! as JSNumber).toDartInt,
            capturedAtNs: (m['at']! as JSNumber).toDartDouble.round(),
          ),
        );
      case 'err':
        final code = (m['code']! as JSNumber).toDartInt;
        final op = (m['op']! as JSString).toDart;
        developer.log(
          'core $op on track ${m.id}: ${_errorText(code)}',
          name: 'telosnex_audio',
        );
        _tracks[m.id.toInt()]?._emit(TrackFailed('$op: ${_errorText(code)}'));
    }
  }

  void _onEvent(int kind, int id, int value) {
    final t = _tracks[id];
    if (t == null) return;
    switch (kind) {
      case _kTrackStarted:
        t._emit(const TrackStarted());
      case _kTrackStarved:
        t._emit(const TrackStarved());
      case _kTrackResumed:
        t._emit(const TrackResumed());
      case _kTrackEnded:
        t._emit(const TrackEnded());
      case _kTrackFailed:
        t._emit(const TrackFailed('track storage failed'));
      case _kTrackFlushed:
        t._flushed(value);
    }
  }

  // ---- AudioEngine ----

  @override
  int nowNs() {
    if (_manual != null) return _manualNowNs;
    final ctx = _ctx!;
    if (ctx.state != 'running') return _lastTickNs;
    final ts = ctx.getOutputTimestamp();
    final perf = ts.performanceTime;
    if (perf <= 0) return _lastTickNs;
    final now = web.window.performance.now();
    final render = ts.contextTime + (now - perf) / 1000 + _latencySeconds;
    return (render * 1e9).round();
  }

  @override
  Duration get outputDelay =>
      _manual?.delay ?? Duration(microseconds: (_latencySeconds * 1e6).round());

  static void _checkFormat(PcmFormat format, String what) {
    final rate = format.sampleRate;
    if (rate < 8000 || rate > 48000 || rate % 100 != 0) {
      throw AudioEngineException(-5, '$what: ${_errorText(-5)}');
    }
  }

  int _reserveId() {
    _checkOpen();
    if (_tracks.length >= _kMaxTracks) {
      throw AudioEngineException(-2, 'createTrack: ${_errorText(-2)}');
    }
    return _nextId++;
  }

  @override
  Track createTrack(PcmFormat format, {Retention retention = Retention.all}) {
    _checkOpen();
    _checkFormat(format, 'createTrack');
    final rate = format.sampleRate;
    final id = _reserveId();
    final all = retention == Retention.all;
    _send(
      _msg('create', {
        'id': id,
        'rate': rate,
        'ch': format.channels,
        'retention': all ? 0 : 1,
      }),
    );
    if (all) {
      _toStorage(_msg('pcm', {'id': id, 'rate': rate, 'ch': format.channels}));
    }
    return _tracks[id] = _WebTrack(this, id, format, retention, null);
  }

  @override
  Track createSourceTrack(
    PcmFormat format, {
    required int frames,
    required PcmReader read,
  }) {
    _checkFormat(format, 'createSourceTrack');
    if (frames <= 0 || frames > _kMaxSourceSeconds * format.sampleRate) {
      throw AudioEngineException(-1, 'createSourceTrack: ${_errorText(-1)}');
    }
    final id = _reserveId();
    final track = _WebTrack(this, id, format, Retention.all, frames);
    _tracks[id] = track;
    track._feed = SourceFeed(
      format: format,
      frames: frames,
      read: read,
      playhead: () => track._words?[7].toInt() ?? 0,
      deliver: (index, pcm) {
        final copy = Int16List.fromList(pcm).toJS;
        _send(
          _msg('deliver', {
            'id': id,
            'k': index,
            'ch': format.channels,
            'pcm': copy,
          }),
          [_bufferOf(copy)],
        );
      },
      fail: (_) => _send(_msg('fail', {'id': id})),
    );
    _send(
      _msg('source', {
        'id': id,
        'rate': format.sampleRate,
        'ch': format.channels,
        'frames': frames,
      }),
    );
    return track;
  }

  @override
  Future<void> startCapture(CaptureConfig config) async {
    _checkOpen();
    final rate = config.sampleRate;
    if (rate < 8000 || rate > 48000 || rate % 100 != 0) {
      throw AudioEngineException(-1, 'startCapture: ${_errorText(-1)}');
    }
    final epoch = _captureEpoch;
    _capturing = true;
    final ctx = _ctx;
    while (ctx != null && _mic == null) {
      final pending = _micRequest;
      if (pending == null) {
        await _runMicRequest('startCapture', (r) => _startMic(ctx, r));
      } else if (pending.isStart) {
        await pending.done;
      } else {
        // A switch that had to close the old microphone first.
        await pending.settled;
      }
      _checkEpoch(epoch, 'startCapture');
    }
    _send(_msg('capture', {'rate': rate}));
  }

  Future<void> _startMic(web.AudioContext ctx, _MicRequest request) async {
    final error = await _openMic(ctx, request, _inputId);
    request.check();
    if (error != null) {
      _capturing = false;
      throw _openError('startCapture', error);
    }
    await request.wait(_micChanged());
  }

  void _checkEpoch(int epoch, String op) {
    if (epoch != _captureEpoch) throw _MicRequest(op)._error;
  }

  Future<void> _runMicRequest(
    String op,
    Future<void> Function(_MicRequest) body,
  ) {
    final request = _micRequest = _MicRequest(op);
    Future<void> run() async {
      try {
        await body(request);
      } finally {
        if (identical(_micRequest, request)) _micRequest = null;
      }
    }

    request.done = run();
    request.settled = request.done.then((_) {}, onError: (Object _) {});
    return request.done;
  }

  void _revokeMicRequest() {
    _micRequest?.revoke();
    _micRequest = null;
  }

  AudioEngineException _openError(String op, String name) =>
      _isPermissionError(name)
      ? AudioEngineException(
          AudioEngineException.noMicrophonePermission,
          '$op: no microphone permission',
        )
      : AudioEngineException(-4, '$op: getUserMedia: $name');

  /// Opens [input] and connects it in place of the current microphone.
  /// Returns null, or the name of the error; then the current microphone is
  /// unchanged. Throws when [request] is revoked.
  Future<String?> _openMic(
    web.AudioContext ctx,
    _MicRequest request,
    String? input,
  ) async {
    final audio = JSObject()
      ..['echoCancellation'] = _processing.echoCancellation.toJS
      ..['noiseSuppression'] = _processing.noiseSuppression.toJS
      ..['autoGainControl'] = _processing.autoGain.toJS;
    if (input != null) {
      audio['deviceId'] = (JSObject()..['exact'] = input.toJS);
    }
    final (stream, error) = await request.wait(
      _getUserMedia(web.MediaStreamConstraints(audio: audio)),
      discard: (late) {
        final stream = late.$1;
        if (stream != null) _stopStream(stream);
      },
    );
    if (stream == null) {
      request.check();
      return error ?? 'Error';
    }
    if (request.isRevoked) {
      _stopStream(stream);
      request.check();
    }
    final web.MediaStreamAudioSourceNode source;
    try {
      source = ctx.createMediaStreamSource(stream);
      source.connect(_node!);
    } catch (e) {
      _stopStream(stream);
      return '$e';
    }
    _closeMic();
    _mic = stream;
    _micSource = source;
    _inputId = input;
    return null;
  }

  /// Device labels are visible after the permission. The microphone records
  /// without them, so this waits only a moment: Firefox 158 can leave
  /// enumerateDevices() without an answer (2026-12-26). A later answer still
  /// updates the lists.
  Future<void> _micChanged() async {
    unawaited(_resume());
    await _refreshDevices()
        .then((_) => _publishRoutes())
        .timeout(const Duration(milliseconds: 500), onTimeout: _publishRoutes);
  }

  void _closeMic() {
    _micSource?.disconnect();
    _micSource = null;
    final mic = _mic;
    _mic = null;
    if (mic != null) _stopStream(mic);
  }

  static void _stopStream(web.MediaStream stream) {
    for (final t in stream.getTracks().toDart) {
      t.stop();
    }
  }

  @override
  Future<void> stopCapture() async {
    _checkOpen();
    _captureEpoch++;
    _revokeMicRequest();
    _capturing = false;
    _send(_msg('capture', {'rate': 0}));
    _closeMic();
  }

  @override
  Stream<CaptureFrame> get capture => _capture.stream;

  Future<void> _refreshDevices() async {
    if (_manual != null) return;
    final List<web.MediaDeviceInfo> all;
    try {
      all = (await web.window.navigator.mediaDevices.enumerateDevices().toDart)
          .toDart;
    } catch (_) {
      return;
    }
    var mics = 0;
    var speakers = 0;
    final inputs = <AudioDevice>[];
    final outputs = <AudioDevice>[];
    for (final d in all) {
      if (d.kind == 'audioinput') {
        mics++;
        inputs.add(
          AudioDevice(
            id: d.deviceId.isEmpty ? 'default' : d.deviceId,
            name: d.label.isEmpty ? 'Microphone $mics' : d.label,
          ),
        );
      } else if (d.kind == 'audiooutput' && _canSelectOutput) {
        speakers++;
        outputs.add(
          AudioDevice(
            id: d.deviceId.isEmpty ? 'default' : d.deviceId,
            name: d.label.isEmpty ? 'Speaker $speakers' : d.label,
          ),
        );
      }
    }
    // "default" first, as on native. Firefox does not list it; there the
    // browser picks the device.
    for (final list in [inputs, outputs]) {
      final i = list.indexWhere((d) => d.id == 'default');
      if (i > 0) list.insert(0, list.removeAt(i));
      if (i < 0 && list.isNotEmpty) {
        list.insert(
          0,
          const AudioDevice(id: 'default', name: 'System default'),
        );
      }
    }
    _inputs = List.unmodifiable(inputs);
    if (_canSelectOutput && outputs.isNotEmpty) {
      _outputs = List.unmodifiable(outputs);
    }
  }

  bool get _canSelectOutput => _ctx?.has('setSinkId') ?? false;

  @override
  List<AudioDevice> get inputs {
    _checkOpen();
    return _inputs;
  }

  @override
  List<AudioDevice> get outputs {
    _checkOpen();
    return _outputs;
  }

  @override
  CurrentDevice? get currentInput {
    _checkOpen();
    return _current(_inputs, _inputId);
  }

  @override
  CurrentDevice? get currentOutput {
    _checkOpen();
    return _current(_outputs, _outputId);
  }

  @override
  Future<void> selectInput(String deviceId) async {
    _checkOpen();
    final input = deviceId == 'default' ? null : deviceId;
    final epoch = _captureEpoch;
    while (_micRequest?.isStart ?? false) {
      await _micRequest!.settled;
      _checkEpoch(epoch, 'selectInput');
    }
    // The newest selection wins.
    _revokeMicRequest();
    final ctx = _ctx;
    if (ctx == null || !_capturing) {
      _inputId = input;
      _publishRoutes();
      return;
    }
    await _runMicRequest('selectInput', (r) => _switchMic(ctx, r, input));
  }

  Future<void> _switchMic(
    web.AudioContext ctx,
    _MicRequest request,
    String? input,
  ) async {
    // The current microphone records until the new one is open.
    var error = await _openMic(ctx, request, input);
    request.check();
    if (_mic != null && _isBusyError(error)) {
      // Some browsers open one microphone at a time.
      _closeMic();
      error = await _openMic(ctx, request, input);
      request.check();
    }
    if (error != null) {
      final failure = _openError('selectInput', error);
      if (_mic == null) {
        final lost = await _openMic(ctx, request, _inputId);
        request.check();
        if (lost != null) {
          // _capturing stays true: the next selectInput or startCapture
          // opens a microphone again.
          throw AudioEngineException(
            failure.code,
            '${failure.message}; the previous microphone did not reopen: $lost',
          );
        }
        unawaited(_resume());
      }
      throw failure;
    }
    await request.wait(_micChanged());
  }

  @override
  Future<void> selectOutput(String deviceId) async {
    _checkOpen();
    final ctx = _ctx;
    if (ctx == null) return;
    if (!_canSelectOutput) {
      if (deviceId == 'default') return;
      throw const AudioEngineException(
        -4,
        'selectOutput: this browser cannot choose the output device',
      );
    }
    final id = deviceId == 'default' ? '' : deviceId;
    await ctx.callMethod<JSPromise<JSAny?>>('setSinkId'.toJS, id.toJS).toDart;
    _outputId = id.isEmpty ? null : id;
    _publishRoutes();
  }

  @override
  Stream<RouteChange> get routeChanges => _routes.stream;

  @override
  Int16List renderManual(int blocks, {Int16List? captureIn}) {
    _checkOpen();
    final manual = _manual;
    final core = _core;
    if (manual == null || core == null) {
      throw StateError('renderManual needs a ManualDevice');
    }
    if (captureIn != null && captureIn.length != blocks * 480) {
      throw ArgumentError.value(
        captureIn.length,
        'captureIn',
        'must hold $blocks blocks of 480 mono samples',
      );
    }
    final start = _manualNowNs;
    _manualNowNs += blocks * 10000000;
    final out = core.callMethod<JSInt16Array>(
      'renderManual'.toJS,
      blocks.toJS,
      manual.channels.toJS,
      start.toJS,
      captureIn?.toJS,
    );
    return out.toDart;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _captureEpoch++;
    _revokeMicRequest();
    _latencyTimer?.cancel();
    _idleTimer?.cancel();
    for (final (target, type, f) in _listeners) {
      target.removeEventListener(type, f);
    }
    _listeners.clear();
    for (final t in _tracks.values.toList()) {
      t._closeLocal();
    }
    _tracks.clear();
    _closeMic();
    _toStorage(_msg('close'));
    _worker = null;
    _node?.disconnect();
    _node = null;
    _core = null;
    final ctx = _ctx;
    _ctx = null;
    if (ctx != null) {
      try {
        await ctx.close().toDart;
      } catch (_) {}
    }
    await _capture.close();
    await _routes.close();
  }
}

final class _WebTrack implements Track {
  _WebTrack(this._engine, this.id, this.format, this._retention, int? whole)
    : _written = whole ?? 0,
      _ended = whole != null;

  final _WebEngine _engine;
  @override
  final int id;
  @override
  final PcmFormat format;
  final Retention _retention;
  final StreamController<TrackEvent> _events =
      StreamController<TrackEvent>.broadcast();
  final List<Completer<Duration>> _flushes = [];
  SourceFeed? _feed;
  int _written;
  bool _ended;
  bool _disposed = false;

  /// play() was called and no state since shows the track stopped.
  bool _wantsPlay = false;

  /// The last state the core posted: id, status, position, sampled_at,
  /// rate, written, duration, mixer position, underruns.
  Float64List? _words;

  void _checkLive() {
    if (_disposed) throw StateError('Track $id is disposed');
    _engine._checkOpen();
  }

  void _emit(TrackEvent e) {
    if (!_events.isClosed) _events.add(e);
  }

  void _flushed(int frames) {
    final d = format.durationOf(frames);
    for (final c in _flushes) {
      c.complete(d);
    }
    _flushes.clear();
  }

  void _command(int kind, {int i = 0, double d = 0}) {
    _checkLive();
    _engine._send(_msg('cmd', {'id': id, 'k': kind, 'i': i, 'd': d}));
  }

  @override
  int write(Int16List interleaved) {
    _checkLive();
    if (interleaved.length % format.channels != 0) {
      throw ArgumentError('Sample count is not a multiple of the channels');
    }
    if (_ended) throw StateError('Track $id: write after endOfStream');
    final frames = interleaved.length ~/ format.channels;
    if (frames == 0) return 0;
    final rate = format.sampleRate;
    if (_retention == Retention.unplayed) {
      final playhead = _words == null ? 0 : _words![7].toInt();
      if (_written + frames - playhead > _kAheadSeconds * rate) {
        throw TrackFullError('Track $id is full');
      }
    } else if (_written + frames > _kMaxSeconds * rate) {
      throw TrackFullError('Track $id is full');
    }
    _written += frames;
    final ch = format.channels;
    final pcm = Int16List.fromList(interleaved).toJS;
    _engine._send(_msg('write', {'id': id, 'ch': ch, 'pcm': pcm}), [
      _bufferOf(pcm),
    ]);
    if (_retention == Retention.all) {
      final copy = Int16List.fromList(interleaved).toJS;
      _engine._toStorage(_msg('write', {'id': id, 'pcm': copy}), [
        _bufferOf(copy),
      ]);
    }
    return frames;
  }

  @override
  void endOfStream() {
    _checkLive();
    if (_ended) return;
    _ended = true;
    _engine._send(_msg('eos', {'id': id}));
    if (_retention == Retention.all) {
      _engine._toStorage(_msg('eos', {'id': id}));
    }
  }

  @override
  void play() {
    _command(_kPlay);
    _wantsPlay = true;
    unawaited(_engine._resume());
  }

  @override
  void pause() {
    _command(_kPause);
    _wantsPlay = false;
  }

  @override
  void seek(Duration position) =>
      _command(_kSeek, i: format.framesOf(position));

  @override
  void setRate(double rate) {
    if (!(rate >= 0.5 && rate <= 3.0)) {
      throw AudioEngineException(-1, 'setRate: ${_errorText(-1)}');
    }
    _command(_kRate, d: rate);
  }

  @override
  void setGain(
    double gain, {
    Duration ramp = const Duration(milliseconds: 10),
  }) {
    if (!(gain >= 0.0 && gain <= 4.0) || ramp.isNegative) {
      throw AudioEngineException(-1, 'setGain: ${_errorText(-1)}');
    }
    _command(_kGain, i: ramp.inMilliseconds, d: gain);
  }

  @override
  Future<Duration> flush() {
    _checkLive();
    final c = Completer<Duration>();
    _flushes.add(c);
    _command(_kFlush);
    return c.future;
  }

  @override
  TrackState get state {
    if (_disposed) throw StateError('Track $id is disposed');
    final w = _words;
    if (w == null) {
      return TrackState(
        status: TrackStatus.idle,
        position: Duration.zero,
        sampledAtNs: _engine.nowNs(),
        rate: 1,
        buffered: format.durationOf(_written),
        duration: _ended ? format.durationOf(_written) : null,
        writtenFrames: _written,
        positionFrames: 0,
      );
    }
    final position = w[2].toInt();
    final written = w[5].toInt();
    final duration = w[6].toInt();
    return TrackState(
      status: TrackStatus.values[w[1].toInt()],
      position: format.durationOf(position),
      sampledAtNs: w[3].toInt(),
      rate: w[4],
      buffered: format.durationOf(math.max(0, written - position)),
      duration: duration < 0 ? null : format.durationOf(duration),
      writtenFrames: written,
      positionFrames: position,
    );
  }

  @override
  Stream<TrackEvent> get events => _events.stream;

  void _closeLocal() {
    if (_disposed) return;
    _disposed = true;
    _feed?.close();
    for (final c in _flushes) {
      c.completeError(StateError('Track disposed before flush applied'));
    }
    _flushes.clear();
    unawaited(_events.close());
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    if (!_engine._closed) {
      _engine._send(_msg('dispose', {'id': id}));
      if (_retention == Retention.all && _feed == null) {
        _engine._toStorage(_msg('dispose', {'id': id}));
      }
    }
    _engine._tracks.remove(id);
    _closeLocal();
  }
}

// ---- Test probes (lib/web_testing.dart) ----

/// Output samples recorded after the engine, with the context frame of
/// each piece. The frame clock is the engine clock: frame f is at
/// f / sampleRate seconds.
final class WebOutputTap {
  WebOutputTap._(this.sampleRate, this._node);

  final int sampleRate;
  final web.AudioWorkletNode _node;
  final List<(int, Float32List)> pieces = [];

  void start() {
    pieces.clear();
    _node.port.postMessage(JSObject()..['on'] = true.toJS);
  }

  void stop() => _node.port.postMessage(JSObject()..['on'] = false.toJS);
}

Future<WebOutputTap> debugTapOutput(AudioEngine engine) async {
  final e = engine as _WebEngine;
  final ctx = e._ctx!;
  final node = e._node!;
  final tap = web.AudioWorkletNode(
    ctx,
    'telosnex-tap',
    web.AudioWorkletNodeOptions(
      numberOfInputs: 1,
      numberOfOutputs: 1,
      outputChannelCount: <JSNumber>[2.toJS].toJS,
    ),
  );
  final t = WebOutputTap._(ctx.sampleRate.round(), tap);
  tap.port.onmessage = ((web.MessageEvent m) {
    final d = m.data! as JSObject;
    t.pieces.add((
      (d['frame']! as JSNumber).toDartInt,
      (d['pcm']! as JSFloat32Array).toDart,
    ));
  }).toJS;
  node
    ..disconnect()
    ..connect(tap);
  tap.connect(ctx.destination);
  return t;
}

/// Fixes the device delay the worklet uses (normally baseLatency +
/// outputLatency). With zero, the heard position is the position at the
/// render clock, which a tap can check.
void debugSetOutputDelay(AudioEngine engine, Duration delay) {
  final e = engine as _WebEngine
    .._latencyFixed = true
    .._latencySeconds = delay.inMicroseconds / 1e6;
  e._send(_msg('delay', {'ns': delay.inMicroseconds * 1000}));
}

/// The AudioContext state ('running', 'suspended', 'closed').
String debugContextState(AudioEngine engine) =>
    (engine as _WebEngine)._ctx?.state ?? 'manual';

/// Resumes the AudioContext (call from a user gesture where needed).
Future<void> debugResume(AudioEngine engine) =>
    (engine as _WebEngine)._resume();

void debugIdle(AudioEngine engine) =>
    (engine as _WebEngine)._send(_msg('idle'));
