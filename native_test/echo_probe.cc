// Real-device echo probe (ADR workplan step 3 gate).
//
// Plays speech from the WAV fixture on the default output while capturing
// the default input with echo cancellation, and prints the echo level before
// and after the APM per second. Nobody should talk during the run.
//
//   echo_probe [seconds] [--no-aec] [--gain g] [--alsa | --pulse]
//              [--clock observe|control] [--device <id for both>]
//   echo_probe --routes [--apple-vp | --alsa | --pulse]
//
// --routes selects each device and checks the current device (ADR D15),
// then exits: 0 if each selection shows.
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>

#include "tsnx_audio.h"

static std::vector<uint8_t> ReadFile(const char* path) {
  std::vector<uint8_t> v;
  FILE* f = std::fopen(path, "rb");
  if (!f) return v;
  std::fseek(f, 0, SEEK_END);
  v.resize(static_cast<size_t>(std::ftell(f)));
  std::fseek(f, 0, SEEK_SET);
  if (std::fread(v.data(), 1, v.size(), f) != v.size()) v.clear();
  std::fclose(f);
  return v;
}

static std::atomic<int> g_done{0};
static std::atomic<int> g_failed{0};
static std::atomic<int> g_engine_errors{0};

static void OnNotify(int32_t kind, int32_t id, int64_t value) {
  if (kind == TSNX_NOTIFY_REQUEST_DONE) {
    if (value != 0) g_failed.fetch_add(1);
    g_done.fetch_add(1);
  }
  if (kind == TSNX_NOTIFY_REQUEST_DONE && value != 0)
    std::fprintf(stderr, "request %d failed: %lld\n", id, (long long)value);
  if (kind == TSNX_NOTIFY_ENGINE_ERROR) {
    g_engine_errors.fetch_add(1);
    std::fprintf(stderr, "engine error %lld\n", (long long)value);
  }
}

int main(int argc, char** argv) {
  int seconds = 12;
  bool aec = true;
  bool vp = false;
  bool ns = false;
  double gain = 0.5;
  int backend = 0;
  int clock = 0;
  const char* device = nullptr;
  bool routes = false;
  for (int i = 1; i < argc; ++i) {
    if (!std::strcmp(argv[i], "--routes")) routes = true;
    else if (!std::strcmp(argv[i], "--no-aec")) aec = false;
    else if (!std::strcmp(argv[i], "--apple-vp")) vp = true;
    else if (!std::strcmp(argv[i], "--ns")) ns = true;
    else if (!std::strcmp(argv[i], "--gain") && i + 1 < argc) gain = std::atof(argv[++i]);
    else if (!std::strcmp(argv[i], "--pulse")) backend = 1;
    else if (!std::strcmp(argv[i], "--alsa")) backend = 2;
    else if (!std::strcmp(argv[i], "--device") && i + 1 < argc) device = argv[++i];
    else if (!std::strcmp(argv[i], "--clock") && i + 1 < argc)
      clock = !std::strcmp(argv[++i], "control") ? 2 : 1;
    else seconds = std::atoi(argv[i]);
  }
  // 24 kHz mono PCM16 after a 44-byte header.
  const auto wav = ReadFile(TSNX_FIXTURES "/speech_24k_mono.wav");
  if (wav.size() <= 44) return 1;
  std::vector<int16_t> speech((wav.size() - 44) / 2);
  std::memcpy(speech.data(), wav.data() + 44, speech.size() * 2);

  tsnx_engine_config c{};
  c.echo_cancellation = aec;
  c.platform_voice_processing = vp;
  c.noise_suppression = ns;  // off by default: measure echo removal only
  c.auto_gain = 0;
  c.linux_audio_backend = backend;
  c.clock_correction = clock;
  c.notify = &OnNotify;
  tsnx_engine* e = nullptr;
  if (tsnx_engine_open(&c, &e) != 0) {
    std::fprintf(stderr, "engine open failed\n");
    return 1;
  }
  char id[256], name[256];
  for (int k = 0; k < 2; ++k)
    for (int i = 0; i < tsnx_device_count(e, k); ++i)
      if (tsnx_device_get(e, k, i, id, sizeof id, name, sizeof name) == 0)
        std::fprintf(stderr, "%s[%d] %s (id %s)\n", k ? "in" : "out", i, name, id);
  auto current = [&](int k, char* cid) {
    char cname[256];
    int32_t kind = -1;
    if (tsnx_device_current(e, k, cid, 256, cname, sizeof cname, &kind) != 0) {
      std::fprintf(stderr, "current %s: none\n", k ? "in" : "out");
      cid[0] = 0;
      return;
    }
    std::fprintf(stderr, "current %s: %s (id %s, kind %d)\n", k ? "in" : "out",
                 cname, cid, kind);
  };
  char cid[256];
  current(0, cid);
  current(1, cid);
  if (routes) {
    int bad = 0;
    int unanswered = 0;
    double slowest_ms = 0;
    for (int k = 0; k < 2; ++k) {
      const int n = tsnx_device_count(e, k);
      for (int i = 0; i <= n; ++i) {
        // The last round selects "default" again.
        if (i < n) tsnx_device_get(e, k, i, id, sizeof id, name, sizeof name);
        else std::strcpy(id, "default");
        const int before = g_done.load();
        const auto t0 = std::chrono::steady_clock::now();
        tsnx_device_select(e, k, id, 100 + i);
        // Opening a device can take about 1 s (snd-aloop in a VM on CI).
        for (int w = 0; w < 5000 && g_done.load() == before; ++w)
          std::this_thread::sleep_for(std::chrono::milliseconds(2));
        if (g_done.load() == before) ++unanswered;
        const double ms = std::chrono::duration<double, std::milli>(
                              std::chrono::steady_clock::now() - t0)
                              .count();
        if (ms > slowest_ms) slowest_ms = ms;
        std::fprintf(stderr, "select %s %s (%.0f ms) -> ", k ? "in" : "out",
                     id, ms);
        current(k, cid);
        if (std::strcmp(cid, id) != 0) ++bad;
      }
    }
    const bool fail = bad || unanswered || g_failed.load();
    std::fprintf(stderr,
                 "%s: %d mismatches, %d failed requests, %d unanswered in "
                 "10 s, slowest %.0f ms\n",
                 fail ? "ROUTES FAIL" : "ROUTES PASS", bad, g_failed.load(),
                 unanswered, slowest_ms);
    tsnx_engine_close(e);
    return fail ? 1 : 0;
  }

  if (device) {
    tsnx_device_select(e, 0, device, 3);
    tsnx_device_select(e, 1, device, 4);
    std::this_thread::sleep_for(std::chrono::milliseconds(200));
  }
  tsnx_capture_start(e, 48000, 1);
  std::this_thread::sleep_for(std::chrono::milliseconds(1500));
  double pre = 0, post = 0;
  int64_t blocks = tsnx_engine_take_capture_energy(e, &pre, &post);
  const double noise_db = 10 * std::log10(pre / (blocks * 480.0) + 1e-9);
  std::fprintf(stderr, "room noise (no playback): %.1f dB\n", noise_db);

  int32_t track = -1;
  tsnx_track_create(e, 24000, 1, 0, &track);
  tsnx_track_write(e, track, speech.data(),
                   static_cast<int64_t>(speech.size()));
  tsnx_track_end_of_stream(e, track);
  tsnx_track_set_gain(e, track, gain, 0);
  tsnx_track_play(e, track);
  std::vector<double> supp;
  // CI fails on these (the levels mean nothing on virtual devices): every
  // second has capture blocks and the track position moves.
  int silent_seconds = 0;
  tsnx_track_state st{};
  tsnx_capture_block buf[64];
  for (int s = 0; s < seconds; ++s) {
    for (int k = 0; k < 10; ++k) {
      std::this_thread::sleep_for(std::chrono::milliseconds(100));
      while (tsnx_capture_read(e, buf, 64) > 0) {
      }
    }
    blocks = tsnx_engine_take_capture_energy(e, &pre, &post);
    if (blocks <= 0) ++silent_seconds;
    const double pre_db = 10 * std::log10(pre / (blocks * 480.0) + 1e-9);
    const double post_db = 10 * std::log10(post / (blocks * 480.0) + 1e-9);
    tsnx_track_get_state(e, track, &st);
    std::fprintf(stderr,
                 "t=%2ds mic %.1f dB  after APM %.1f dB  removed %.1f dB  "
                 "erle %.1f  delay %d ms  pos %.2fs\n",
                 s + 1, pre_db, post_db, pre_db - post_db,
                 tsnx_engine_erle_db(e), tsnx_engine_output_delay_ms(e),
                 st.position / 24000.0);
    if (s >= 3) supp.push_back(pre_db - post_db);
    if (st.status == 4) {
      tsnx_track_seek(e, track, 0);
      tsnx_track_play(e, track);
    }
  }
  double mean = 0;
  for (double d : supp) mean += d;
  if (!supp.empty()) mean /= supp.size();
  std::fprintf(stderr, "mean echo removed after 3 s: %.1f dB\n", mean);
  if (clock) {
    double ppm = 0;
    int32_t engaged = 0;
    const int mode = tsnx_engine_clock_state(e, &ppm, &engaged);
    std::fprintf(stderr, "clock correction: mode %d, engaged %d, %.0f ppm\n",
                 mode, engaged, ppm);
  }
  tsnx_capture_stop(e, 2);
  tsnx_engine_close(e);
  const bool ok = g_failed.load() == 0 && g_engine_errors.load() == 0 &&
                  silent_seconds == 0 && track >= 0 &&
                  (st.position > 0 || st.status == 4);
  std::fprintf(stderr,
               "%s: %d failed requests, %d engine errors, %d of %d seconds "
               "without capture, track position %.2f s\n",
               ok ? "PROBE PASS" : "PROBE FAIL", g_failed.load(),
               g_engine_errors.load(), silent_seconds, seconds,
               st.position / 24000.0);
  return ok ? 0 : 1;
}
