// Linux audio backend choice (TelosnexConfig.linux_audio_backend):
// 0 auto, 1 PulseAudio, 2 ALSA. Auto tries the WebRTC default (PulseAudio
// when it is built in) and then ALSA, so a machine without a running
// PulseAudio or PipeWire-Pulse server (a Raspberry Pi with a bare ALSA
// setup, a service started before the user session) still gets audio.
// A backend the user chose is used alone. Pure C++, so the native tests run
// it on every host.
#ifndef TSNX_LINUX_BACKEND_H_
#define TSNX_LINUX_BACKEND_H_

#include <functional>
#include <optional>
#include <vector>

namespace tsnx::linux_backend {

enum class Layer { kDefault, kPulseAudio, kAlsa };

// The layers to try for a config value, in order.
inline std::vector<Layer> Attempts(int backend) {
  switch (backend) {
    case 1:
      return {Layer::kPulseAudio};
    case 2:
      return {Layer::kAlsa};
    default:
      return {Layer::kDefault, Layer::kAlsa};
  }
}

// Calls `open` for each layer in order until one returns true. Returns
// that layer, or nullopt when every layer failed.
inline std::optional<Layer> Open(int backend,
                                 const std::function<bool(Layer)>& open) {
  for (Layer layer : Attempts(backend))
    if (open(layer)) return layer;
  return std::nullopt;
}

}  // namespace tsnx::linux_backend

#endif  // TSNX_LINUX_BACKEND_H_
