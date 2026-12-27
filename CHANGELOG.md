## 2.1.0

- Web: `selectInput` during capture keeps the current microphone until the new one is open, and keeps it if the browser refuses the new one. A browser that cannot open two microphones at once closes the current one first and reopens it on failure.
- Web: `stopCapture` ends a pending `startCapture` or `selectInput` at once, with the new error code `AudioEngineException.captureRevoked`. A microphone that the browser opens later is stopped and never connects.
- Web: `startCapture` and `selectInput` no longer wait forever for a browser that does not answer `enumerateDevices` (seen in Firefox 158).

## 2.0.0

- Breaking: `AudioEngine.createMp3Track` is gone, and with it the bundled minimp3. To play an MP3, give the PCM of a decoder to the new `createSourceTrack`, or write it to a `createTrack` track.
- `AudioEngine.createSourceTrack` plays audio that a callback reads on demand. The engine keeps about 30 s on each side of the playhead in memory and nothing on disk, so tracks can be longer than 2 hours.
- The native libraries are rebuilt from the new source.

## 1.0.10

- Update minimp3 to 0dd168c. Seeking in an MP3 file that mixes free-format and normal frames now checks each earlier frame's header and size before it uses the frame.
- The native libraries are rebuilt from the new source.

## 1.0.9

- Update WebRTC to m150_release 60529c6. On iOS, the audio session is no longer deactivated on an interruption end, a media services reset, or app activation while its activation count is 0. The Apple engine state logic moves to its own file, with no behavior change.
- Update minimp3 to 71eb11b. MP3 files with an APEv2 tag no longer lose the end of their last frame.
- The native libraries are rebuilt from the new source.

## 1.0.8

- Update minimp3 to eeac2cf. It fixes an out-of-bounds read on malformed Layer III frames, seeking in files with a start delay, and decoding stops at junk bytes between frames. The native libraries are rebuilt from the new source.

## 1.0.7

- Update minimp3: initialize the free-format frame size when detecting MP3 streams, and narrow an old GCC warning workaround.

## 1.0.6

- Fix WebRTC audio-session interruption handling on iOS 13 and tvOS.

## 1.0.5

- Flutter 3.50 compatability

## 1.0.4

- iOS: WebRTC `m150_release` at 4de68c8. Audio capture recovers after interruptions and media-services resets, and does not restart an engine that is already running. The native libraries are rebuilt from the new source.
- Vendored minimp3 at 1428237. It fixes decoding of very short MP3 files and the end-of-stream check for ID3v1 tags.

## 1.0.3

- macOS: capture with Apple voice processing delivers audio. The format change that voice processing causes after the engine starts made a new engine, which caused the change again, every ~2 s. The same engine now starts again. The native libraries are rebuilt from the new source.

## 1.0.2

- Vendored minimp3 at a2ad968. It fixes undefined behaviour, overflows and reads of uninitialized memory in MP3 parsing and decoding, including two security fixes. The native libraries are rebuilt from the new source.

## 1.0.1

- Vendored WebRTC at m150_release 83af826464, which adds `RtpParameters::fec_protection`. telosnex_audio does not use it; the native libraries are rebuilt from the new source.

## 1.0.0

- First stable release. Requires kiln 1.0.0, whose source key leaves out the pubspec's `version` and `description`, so a release that changes only those needs no new native build.

## 0.1.4

- `LICENSE` has only telosnex_audio's MIT license. The notices of the bundled code are in `NOTICES`, which Flutter reads in place of `LICENSE`, so the app's license page still shows all of them.
- Shorter package description.

## 0.1.3

- Requires `code_assets` 2.2, `hooks` 2.2 and `kiln` 0.2. With `code_assets` 1.x, the package could not be installed with current `objective_c` and `shared_preferences_foundation`.
- The build uses the complete iOS and macOS deployment version, such as 12.3, not only the major version.

## 0.1.2

- `TelosnexAudio.microphonePermission()` and
  `TelosnexAudio.requestMicrophonePermission()`. Since WebRTC M144 the Apple
  audio engine no longer asks for the microphone itself, so on iOS capture
  failed with a device error when the app had not asked. Ask with
  `requestMicrophonePermission()` before `startCapture`.
- `startCapture` without the microphone permission fails with
  `AudioEngineException.noMicrophonePermission` (-9) on iOS, Android, macOS
  with Apple voice processing, and the web, instead of a device error or a
  browser exception.

## 0.1.1

- WebRTC audio processing from webrtc-sdk `m150_release` (was
  `m144_release`), with the Chromium `third_party` that its `DEPS` names.
  It includes the newer LiveKit fixes for the Apple audio engine and ALSA.
- WebRTC's mobile echo canceller (AECM), which telosnex_audio did not use,
  is no longer bundled: upstream removed it.
- The Windows build (MSVC) compiles the new WebRTC code.

## 0.1.0

- First release on pub.dev.
