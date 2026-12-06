## Unreleased

- Linux (ALSA): selecting a device opens that device. The engine selected the ADM entry at the position of the device in its list, but the ALSA list has an index without a device before each sound card after the first, so on a Raspberry Pi with two HDMI cards a USB device opened another entry. The engine now keeps the ADM index of each entry.
- Linux (ALSA): device IDs are the ALSA PCM names (for example `plughw:CARD=Device,DEV=0`), not list indices. They name the card and stay the same when other cards come or go. The ID `default` does not change. Both changes ship in this one release: the app treats a non-numeric ALSA ID as a PCM name that selection opens exactly.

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
