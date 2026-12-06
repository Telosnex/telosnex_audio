// Linux backend fallback (src/linux_backend.h): auto falls back to ALSA when
// the default (PulseAudio) device module does not initialize.
#include "linux_backend.h"

#include <vector>

#include "test.h"

using namespace tsnx::linux_backend;

TEST(LinuxAutoTriesDefaultThenAlsa) {
  CHECK((Attempts(0) == std::vector<Layer>{Layer::kDefault, Layer::kAlsa}));
}

TEST(LinuxChosenBackendIsUsedAlone) {
  CHECK((Attempts(1) == std::vector<Layer>{Layer::kPulseAudio}));
  CHECK((Attempts(2) == std::vector<Layer>{Layer::kAlsa}));
}

TEST(LinuxUnknownBackendValueActsAsAuto) {
  CHECK(Attempts(7) == Attempts(0));
}

TEST(LinuxAutoUsesDefaultWhenItInitializes) {
  std::vector<Layer> tried;
  auto got = Open(0, [&](Layer l) { tried.push_back(l); return true; });
  CHECK(got == Layer::kDefault);
  CHECK(tried.size() == 1);
}

TEST(LinuxAutoFallsBackToAlsaWhenPulseAudioFails) {
  std::vector<Layer> tried;
  auto got = Open(0, [&](Layer l) {
    tried.push_back(l);
    return l == Layer::kAlsa;
  });
  CHECK(got == Layer::kAlsa);
  CHECK((tried == std::vector<Layer>{Layer::kDefault, Layer::kAlsa}));
}

TEST(LinuxPulseAudioChoiceDoesNotFallBack) {
  std::vector<Layer> tried;
  auto got = Open(1, [&](Layer l) { tried.push_back(l); return false; });
  CHECK(!got.has_value());
  CHECK((tried == std::vector<Layer>{Layer::kPulseAudio}));
}

TEST(LinuxAllBackendsFailing) {
  CHECK(!Open(0, [](Layer) { return false; }).has_value());
  CHECK(!Open(2, [](Layer) { return false; }).has_value());
}
