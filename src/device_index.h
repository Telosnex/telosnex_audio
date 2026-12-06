// Maps an ID in the engine's device list to an index in the ADM's list.
//
// The engine's list is not the ADM's list:
// - It skips ADM entries without a name. The ALSA ADM has an index without
//   a device before each sound card after the first.
// - On Windows it starts with a "default" entry that the ADM does not have.
// So the engine keeps the ADM index of each entry and selects with it.
#ifndef TSNX_DEVICE_INDEX_H_
#define TSNX_DEVICE_INDEX_H_

#include <cstddef>
#include <optional>
#include <string>
#include <vector>

#include "device_info.h"

namespace tsnx {

// The ADM index of an entry that is the system default device, not an
// entry of the ADM's list (Windows "default").
constexpr int kAdmDefaultDevice = -1;

// The ADM index of the entry with `id`. `adm_index[i]` is the ADM index of
// `list[i]`. No value when `id` is empty or not in the list.
inline std::optional<int> AdmIndexOf(const std::vector<DeviceInfo>& list,
                                     const std::vector<int>& adm_index,
                                     const std::string& id) {
  if (id.empty()) return std::nullopt;
  for (size_t i = 0; i < list.size() && i < adm_index.size(); ++i)
    if (list[i].id == id) return adm_index[i];
  return std::nullopt;
}

// The ADM index to open for the selection `id`: its entry, else the first
// entry (the default), else `empty` when the list is empty.
inline int AdmIndexOrFirst(const std::vector<DeviceInfo>& list,
                           const std::vector<int>& adm_index,
                           const std::string& id, int empty) {
  if (auto i = AdmIndexOf(list, adm_index, id)) return *i;
  return adm_index.empty() ? empty : adm_index[0];
}

}  // namespace tsnx

#endif  // TSNX_DEVICE_INDEX_H_
