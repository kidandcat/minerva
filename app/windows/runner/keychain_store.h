#ifndef RUNNER_KEYCHAIN_STORE_H_
#define RUNNER_KEYCHAIN_STORE_H_

#include <cstdint>
#include <optional>
#include <string>

namespace minerva_keychain {

inline constexpr char kDefaultService[] = "com.kidandcat.minerva";

// Magic prefix identifying DPAPI-sealed payloads inside Windows Credential
// Manager blobs (includes 0x00 and 0xFF, which cannot appear in valid UTF-8).
inline constexpr unsigned char kDpapiMagic[8] = {
    'M', 'N', 'V', 'D', 'P', 0x01, 0x00, 0xFF};

struct KeychainResult {
  bool ok = false;
  std::optional<std::string> value;
  std::string error_code;
  std::string error_message;
  int64_t os_error = 0;
};

// Reads a generic credential sealed with DPAPI (or legacy raw UTF-8).
KeychainResult Read(const std::string& name,
                    const std::string& service = kDefaultService);

// Encrypts |value| with DPAPI (current user scope, bound to |service|/|name|)
// and persists it in Windows Credential Manager.
KeychainResult Write(const std::string& name,
                     const std::string& value,
                     const std::string& service = kDefaultService);

// Deletes the credential if present; missing items succeed silently.
KeychainResult Delete(const std::string& name,
                      const std::string& service = kDefaultService);

// Overwrites the buffer backing |secret| in memory.
void WipeString(std::string* secret);

}  // namespace minerva_keychain

#endif  // RUNNER_KEYCHAIN_STORE_H_
