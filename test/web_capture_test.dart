// Microphone requests of the web engine against a getUserMedia that the test
// answers. example/lib/web_check.dart checks the audio in real browsers.
@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:telosnex_audio/telosnex_audio.dart';
import 'package:web/web.dart' as web;

@JS('DOMException')
extension type _DomException._(JSObject _) implements JSObject {
  external _DomException(String message, String name);
}

/// One getUserMedia call.
class _Request {
  _Request(this.deviceId, this._ctx);
  final String? deviceId;
  final web.AudioContext _ctx;
  final _answer = Completer<web.MediaStream>();
  web.MediaStream? _stream;

  void open() {
    _stream = _ctx.createMediaStreamDestination().stream;
    _answer.complete(_stream);
  }

  void refuse(String name) =>
      _answer.completeError(_DomException('refused', name));

  bool get isLive =>
      _stream!.getTracks().toDart.every((t) => t.readyState == 'live');
}

void main() {
  late List<_Request> requests;
  late AudioEngine engine;
  // While set, enumerateDevices() has no answer.
  Completer<void>? listGate;
  const config = CaptureConfig(sampleRate: 24000);
  final revoked = throwsA(
    isA<AudioEngineException>().having(
      (e) => e.code,
      'code',
      AudioEngineException.captureRevoked,
    ),
  );
  final deviceError = throwsA(
    isA<AudioEngineException>().having((e) => e.code, 'code', -4),
  );

  Future<_Request> request(int n) async {
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (requests.length < n) {
      if (DateTime.now().isAfter(end)) fail('no getUserMedia call $n');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return requests[n - 1];
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 50));

  setUp(() async {
    requests = [];
    listGate = null;
    final ctx = web.AudioContext();
    final media = web.window.navigator.mediaDevices as JSObject;
    // Own properties hide the methods of the prototype.
    media['getUserMedia'] = ((JSObject constraints) {
      final audio = constraints['audio']! as JSObject;
      final id = audio['deviceId'] as JSObject?;
      final r = _Request((id?['exact'] as JSString?)?.toDart, ctx);
      requests.add(r);
      // A rejection must be the DOMException itself, not a Dart wrapper.
      return _promise(r._answer.future);
    }).toJS;
    media['enumerateDevices'] = (() {
      final devices = <JSObject>[
        for (final id in ['default', 'a', 'b'])
          JSObject()
            ..['kind'] = 'audioinput'.toJS
            ..['deviceId'] = id.toJS
            ..['label'] = 'Mic $id'.toJS,
      ].toJS;
      return (listGate?.future ?? Future<void>.value())
          .then((_) => devices)
          .toJS;
    }).toJS;
    addTearDown(() async {
      media.delete('getUserMedia'.toJS);
      media.delete('enumerateDevices'.toJS);
      await ctx.close().toDart;
    });
    engine = await TelosnexAudio.open();
    addTearDown(engine.close);
  });

  Future<_Request> started() async {
    final start = engine.startCapture(config);
    final first = await request(1);
    first.open();
    await start;
    return first;
  }

  test('a switch closes the old microphone after the new one opens', () async {
    final old = await started();
    final select = engine.selectInput('a');
    final next = await request(2);
    expect(next.deviceId, 'a');
    await settle();
    expect(old.isLive, isTrue);
    expect(engine.currentInput!.id, 'default');
    next.open();
    await select;
    expect(old.isLive, isFalse);
    expect(next.isLive, isTrue);
    expect(engine.currentInput!.id, 'a');
  });

  for (final name in ['OverconstrainedError', 'NotAllowedError']) {
    test('a refused switch ($name) keeps the old microphone', () async {
      final old = await started();
      final result = expectLater(
        engine.selectInput('a'),
        throwsA(
          isA<AudioEngineException>().having(
            (e) => e.code,
            'code',
            name == 'NotAllowedError'
                ? AudioEngineException.noMicrophonePermission
                : -4,
          ),
        ),
      );
      (await request(2)).refuse(name);
      await result;
      expect(old.isLive, isTrue);
      expect(engine.currentInput!.id, 'default');
      expect(requests, hasLength(2));
    });
  }

  test('a busy browser closes the old microphone, then switches', () async {
    final old = await started();
    final select = engine.selectInput('a');
    (await request(2)).refuse('NotReadableError');
    final retry = await request(3);
    expect(retry.deviceId, 'a');
    expect(old.isLive, isFalse);
    retry.open();
    await select;
    expect(engine.currentInput!.id, 'a');
  });

  test('a busy browser restores the old microphone on failure', () async {
    await started();
    final result = expectLater(engine.selectInput('a'), deviceError);
    (await request(2)).refuse('NotReadableError');
    (await request(3)).refuse('NotReadableError');
    final restored = await request(4);
    expect(restored.deviceId, isNull);
    restored.open();
    await result;
    expect(restored.isLive, isTrue);
    expect(engine.currentInput!.id, 'default');
  });

  test('a later switch recovers when the restore failed', () async {
    await started();
    final result = expectLater(
      engine.selectInput('a'),
      throwsA(
        isA<AudioEngineException>().having(
          (e) => e.message,
          'message',
          contains('did not reopen'),
        ),
      ),
    );
    for (var n = 2; n <= 4; n++) {
      (await request(n)).refuse('NotReadableError');
    }
    await result;
    final select = engine.selectInput('b');
    final next = await request(5);
    next.open();
    await select;
    expect(next.isLive, isTrue);
    expect(engine.currentInput!.id, 'b');
  });

  test('stop revokes a pending switch, and capture starts again', () async {
    final old = await started();
    final result = expectLater(engine.selectInput('a'), revoked);
    final late = await request(2);
    await engine.stopCapture();
    await result;
    expect(old.isLive, isFalse);

    final start = engine.startCapture(config);
    final next = await request(3);
    expect(next.deviceId, isNull);
    next.open();
    await start;

    late.open();
    await settle();
    expect(late.isLive, isFalse);
    expect(next.isLive, isTrue);
    expect(engine.currentInput!.id, 'default');
  });

  test('stop during a restore does not reopen capture', () async {
    await started();
    final result = expectLater(engine.selectInput('a'), revoked);
    (await request(2)).refuse('NotReadableError');
    (await request(3)).refuse('NotReadableError');
    final restore = await request(4);
    await engine.stopCapture();
    await result;
    restore.open();
    await settle();
    expect(restore.isLive, isFalse);
    // Without capture, a selection opens nothing.
    await engine.selectInput('b');
    expect(requests, hasLength(4));
  });

  test('stop revokes a pending start', () async {
    final result = expectLater(engine.startCapture(config), revoked);
    final joined = expectLater(engine.startCapture(config), revoked);
    final late = await request(1);
    await engine.stopCapture();
    await result;
    await joined;
    late.open();
    await settle();
    expect(late.isLive, isFalse);
    expect(requests, hasLength(1));
  });

  test('stop in the same turn as the answer closes the microphone', () async {
    await started();
    final result = expectLater(engine.selectInput('a'), revoked);
    final next = await request(2);
    next.open();
    await engine.stopCapture();
    await result;
    await settle();
    expect(next.isLive, isFalse);
  });

  test('the newest of two switches wins', () async {
    final old = await started();
    final result = expectLater(engine.selectInput('a'), revoked);
    final first = await request(2);
    final select = engine.selectInput('b');
    final second = await request(3);
    await result;
    second.open();
    await select;
    first.open();
    await settle();
    expect(old.isLive, isFalse);
    expect(first.isLive, isFalse);
    expect(second.isLive, isTrue);
    expect(engine.currentInput!.id, 'b');
  });

  test('a switch during a start runs after it', () async {
    final start = engine.startCapture(config);
    final first = await request(1);
    final select = engine.selectInput('a');
    await settle();
    expect(requests, hasLength(1));
    first.open();
    await start;
    final next = await request(2);
    next.open();
    await select;
    expect(first.isLive, isFalse);
    expect(engine.currentInput!.id, 'a');
  });

  test('capture does not need an answer from enumerateDevices', () async {
    listGate = Completer<void>();
    final first = await started().timeout(const Duration(seconds: 3));
    expect(first.isLive, isTrue);
    final select = engine.selectInput('a');
    (await request(2)).open();
    await select.timeout(const Duration(seconds: 3));
    expect(engine.currentInput!.id, 'a');
    listGate!.complete();
  });

  test('close revokes a pending start', () async {
    final result = expectLater(engine.startCapture(config), revoked);
    final late = await request(1);
    await engine.close();
    await result;
    late.open();
    await settle();
    expect(late.isLive, isFalse);
  });
}

JSPromise<JSObject> _promise(Future<web.MediaStream> answer) =>
    JSPromise<JSObject>(
      ((JSFunction resolve, JSFunction reject) {
        answer.then(
          (stream) => resolve.callAsFunction(null, stream),
          onError: (Object e) => reject.callAsFunction(null, e as JSObject),
        );
      }).toJS,
    );
