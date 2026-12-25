import 'package:flutter/services.dart';
import 'package:telosnex_audio/telosnex_audio.dart';

/// A track with the speech clip: 24 kHz mono PCM16 after a 44-byte header.
Future<Track> createSpeechTrack(AudioEngine engine) async {
  final wav = await rootBundle.load('assets/speech.wav');
  final pcm = wav.buffer.asInt16List(
    wav.offsetInBytes + 44,
    (wav.lengthInBytes - 44) ~/ 2,
  );
  return engine.createTrack(const PcmFormat(sampleRate: 24000, channels: 1))
    ..write(pcm)
    ..endOfStream();
}
