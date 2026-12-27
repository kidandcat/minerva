#include "keychain_store.h"

#include <windows.h>
#include <wincred.h>

#include <cstring>
#include <iostream>
#include <string>
#include <vector>

namespace {

bool Expect(bool cond, const std::string& message) {
  if (!cond) {
    std::cerr << "FAIL: " << message << "\n";
    return false;
  }
  return true;
}

std::wstring MakeTarget(const std::string& service, const std::string& name) {
  std::string combined = service + "/" + name;
  const int needed = ::MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, combined.data(),
      static_cast<int>(combined.size()), nullptr, 0);
  if (needed <= 0) {
    return std::wstring();
  }
  std::wstring wide(static_cast<size_t>(needed), L'\0');
  ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, combined.data(),
                        static_cast<int>(combined.size()), wide.data(), needed);
  return wide;
}

struct ScopedCleanup {
  std::string service;
  std::vector<std::string> names;

  ~ScopedCleanup() {
    for (const std::string& name : names) {
      minerva_keychain::Delete(name, service);
    }
  }
};

bool ContainsBytes(const std::vector<BYTE>& haystack,
                   const std::string& needle) {
  if (needle.empty() || haystack.size() < needle.size()) {
    return false;
  }
  for (size_t i = 0; i <= haystack.size() - needle.size(); ++i) {
    if (std::memcmp(haystack.data() + i, needle.data(), needle.size()) == 0) {
      return true;
    }
  }
  return false;
}

bool ContainsUtf16Bytes(const std::vector<BYTE>& haystack,
                        const std::string& ascii) {
  if (ascii.empty() || haystack.size() < ascii.size() * 2) {
    return false;
  }
  std::vector<BYTE> utf16(ascii.size() * 2, 0);
  for (size_t i = 0; i < ascii.size(); ++i) {
    utf16[i * 2] = static_cast<BYTE>(ascii[i]);
  }
  for (size_t i = 0; i <= haystack.size() - utf16.size(); ++i) {
    if (std::memcmp(haystack.data() + i, utf16.data(), utf16.size()) == 0) {
      return true;
    }
  }
  return false;
}

}  // namespace

int main() {
  const std::string service =
      "com.kidandcat.minerva.test." + std::to_string(::GetCurrentProcessId());
  ScopedCleanup cleanup{service,
                        {"ascii_key", "utf8_key", "empty_key", "legacy_key"}};

  bool ok = true;

  // Missing read and idempotent delete.
  auto res = minerva_keychain::Read("ascii_key", service);
  ok &= Expect(res.ok && !res.value.has_value(),
               "read missing key should return ok + empty");

  res = minerva_keychain::Delete("ascii_key", service);
  ok &= Expect(res.ok, "delete missing key should succeed");

  // ASCII round-trip and DPAPI envelope check.
  const std::string secret_ascii = "Minerva-DPAPI-Test-Secret-Value-987";
  res = minerva_keychain::Write("ascii_key", secret_ascii, service);
  ok &= Expect(res.ok, "write ascii_key: " + res.error_message);

  res = minerva_keychain::Read("ascii_key", service);
  ok &= Expect(res.ok && res.value.has_value() && *res.value == secret_ascii,
               "read ascii_key round-trip");

  const std::wstring target = MakeTarget(service, "ascii_key");
  PCREDENTIALW cred = nullptr;
  const BOOL raw_ok = ::CredReadW(target.c_str(), CRED_TYPE_GENERIC, 0, &cred);
  ok &= Expect(raw_ok != FALSE && cred != nullptr,
               "raw CredReadW should locate ascii_key");
  if (raw_ok != FALSE && cred != nullptr) {
    std::vector<BYTE> raw;
    if (cred->CredentialBlob != nullptr && cred->CredentialBlobSize > 0) {
      raw.assign(cred->CredentialBlob,
                 cred->CredentialBlob + cred->CredentialBlobSize);
    }
    ::CredFree(cred);
    ok &= Expect(
        raw.size() > sizeof(minerva_keychain::kDpapiMagic) &&
            std::memcmp(raw.data(), minerva_keychain::kDpapiMagic,
                        sizeof(minerva_keychain::kDpapiMagic)) == 0,
        "stored blob should start with DPAPI magic");
    ok &= Expect(!ContainsBytes(raw, secret_ascii),
                 "stored blob must not contain plaintext ASCII");
    ok &= Expect(!ContainsUtf16Bytes(raw, secret_ascii),
                 "stored blob must not contain plaintext UTF-16LE");
  }

  // Overwrite existing key.
  const std::string updated = "Updated-DPAPI-Value-456";
  res = minerva_keychain::Write("ascii_key", updated, service);
  ok &= Expect(res.ok, "overwrite ascii_key: " + res.error_message);
  res = minerva_keychain::Read("ascii_key", service);
  ok &= Expect(res.ok && res.value.has_value() && *res.value == updated,
               "read overwritten ascii_key");

  // Delete and verify missing.
  res = minerva_keychain::Delete("ascii_key", service);
  ok &= Expect(res.ok, "delete ascii_key: " + res.error_message);
  res = minerva_keychain::Read("ascii_key", service);
  ok &= Expect(res.ok && !res.value.has_value(),
               "read deleted ascii_key should return empty");

  // UTF-8 round-trip (Spanish, CJK, emoji).
  const std::string utf8_val =
      "clave-\xC3\xA1\xC3\xA9\xC3\xB1-\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E-"
      "\xF0\x9F\x94\x91";
  res = minerva_keychain::Write("utf8_key", utf8_val, service);
  ok &= Expect(res.ok, "write utf8_key: " + res.error_message);
  res = minerva_keychain::Read("utf8_key", service);
  ok &= Expect(res.ok && res.value.has_value() && *res.value == utf8_val,
               "read utf8_key round-trip");

  // Empty string round-trip.
  res = minerva_keychain::Write("empty_key", "", service);
  ok &= Expect(res.ok, "write empty_key: " + res.error_message);
  res = minerva_keychain::Read("empty_key", service);
  ok &= Expect(res.ok && res.value.has_value() && res.value->empty(),
               "read empty_key round-trip");

  // Legacy raw UTF-8 credential (no DPAPI magic prefix).
  const std::string legacy_val = "legacy-utf8-caf\xC3\xA9";
  std::wstring legacy_target = MakeTarget(service, "legacy_key");
  std::vector<BYTE> legacy_bytes(legacy_val.begin(), legacy_val.end());
  CREDENTIALW legacy_cred = {};
  legacy_cred.Type = CRED_TYPE_GENERIC;
  legacy_cred.TargetName = legacy_target.data();
  legacy_cred.CredentialBlobSize = static_cast<DWORD>(legacy_bytes.size());
  legacy_cred.CredentialBlob = legacy_bytes.data();
  legacy_cred.Persist = CRED_PERSIST_LOCAL_MACHINE;
  ok &= Expect(::CredWriteW(&legacy_cred, 0) != FALSE,
               "write raw legacy credential");
  res = minerva_keychain::Read("legacy_key", service);
  ok &= Expect(res.ok && res.value.has_value() && *res.value == legacy_val,
               "read legacy raw UTF-8 credential");

  // Validation errors.
  res = minerva_keychain::Read("", service);
  ok &= Expect(!res.ok && res.error_code == "args",
               "empty name should fail with args");

  res = minerva_keychain::Write("oversized_key", std::string(3000, 'x'), service);
  ok &= Expect(!res.ok && res.error_code == "keychain",
               "oversized secret should fail with keychain");

  if (!ok) {
    return 1;
  }
  std::cout << "ALL WINDOWS KEYCHAIN TESTS PASSED\n";
  return 0;
}
