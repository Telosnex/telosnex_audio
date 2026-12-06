// The engine's device ID to ADM index map (src/device_index.h).
#include "device_index.h"
#include "test.h"

using tsnx::AdmIndexOf;
using tsnx::AdmIndexOrFirst;
using tsnx::DeviceInfo;

namespace {

// An ALSA list on a Raspberry Pi: cards HDMI0, HDMI1 and a USB microphone.
// The ADM has no device at index 3 and 6 (one before each card after the
// first), so the engine's list has gaps in the ADM indices.
const std::vector<DeviceInfo> kAlsaList = {
    {"default", "default"},
    {"hdmi:CARD=vc4hdmi0,DEV=0", "vc4-hdmi-0"},
    {"sysdefault:CARD=vc4hdmi0", "vc4-hdmi-0 default"},
    {"hdmi:CARD=vc4hdmi1,DEV=0", "vc4-hdmi-1"},
    {"sysdefault:CARD=vc4hdmi1", "vc4-hdmi-1 default"},
    {"sysdefault:CARD=Device", "USB Audio Device"},
    {"plughw:CARD=Device,DEV=0", "USB Audio Device, USB Audio"},
};
const std::vector<int> kAlsaAdm = {0, 1, 2, 4, 5, 7, 8};

}  // namespace

TEST(DeviceIndexUsesTheAdmIndexNotThePosition) {
  CHECK_EQ(*AdmIndexOf(kAlsaList, kAlsaAdm, "default"), 0);
  CHECK_EQ(*AdmIndexOf(kAlsaList, kAlsaAdm, "sysdefault:CARD=vc4hdmi0"), 2);
  CHECK_EQ(*AdmIndexOf(kAlsaList, kAlsaAdm, "hdmi:CARD=vc4hdmi1,DEV=0"), 4);
  CHECK_EQ(*AdmIndexOf(kAlsaList, kAlsaAdm, "sysdefault:CARD=Device"), 7);
  CHECK_EQ(*AdmIndexOf(kAlsaList, kAlsaAdm, "plughw:CARD=Device,DEV=0"), 8);
}

TEST(DeviceIndexUnknownOrEmptyIdHasNoIndex) {
  CHECK(!AdmIndexOf(kAlsaList, kAlsaAdm, "").has_value());
  CHECK(!AdmIndexOf(kAlsaList, kAlsaAdm, "hw:CARD=Gone,DEV=0").has_value());
  CHECK(!AdmIndexOf({}, {}, "default").has_value());
}

// A selection whose device is gone opens the first entry, the default.
TEST(DeviceIndexFallsBackToTheFirstEntry) {
  CHECK_EQ(AdmIndexOrFirst(kAlsaList, kAlsaAdm, "", 0), 0);
  CHECK_EQ(AdmIndexOrFirst(kAlsaList, kAlsaAdm, "hw:CARD=Gone,DEV=0", 0), 0);
  CHECK_EQ(AdmIndexOrFirst(kAlsaList, kAlsaAdm, "sysdefault:CARD=Device", 0),
           7);
  CHECK_EQ(AdmIndexOrFirst({}, {}, "x", tsnx::kAdmDefaultDevice),
           tsnx::kAdmDefaultDevice);
}

// Windows: the engine's "default" entry is the system default device; the
// other entries keep their ADM index.
TEST(DeviceIndexWindowsDefaultEntry) {
  const std::vector<DeviceInfo> list = {
      {"default", "Speakers"}, {"{a}", "Speakers"}, {"{b}", "Headset"}};
  const std::vector<int> adm = {tsnx::kAdmDefaultDevice, 0, 1};
  CHECK_EQ(*AdmIndexOf(list, adm, "default"), tsnx::kAdmDefaultDevice);
  CHECK_EQ(*AdmIndexOf(list, adm, "{b}"), 1);
  CHECK_EQ(AdmIndexOrFirst(list, adm, "{gone}", 0), tsnx::kAdmDefaultDevice);
}
