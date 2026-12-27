#include "keychain_store.h"

#include <windows.h>
#include <wincred.h>
#include <wincrypt.h>

#include <cstring>
#include <limits>
#include <string>
#include <vector>

namespace minerva_keychain {
namespace {

KeychainResult MakeError(const char* code,
                         std::string message,
                         DWORD os_error = 0) {
  KeychainResult result;
  result.ok = false;
  result.error_code = code;
  result.error_message = std::move(message);
  result.os_error = static_cast<int64_t>(os_error);
  return result;
}

const char* ErrorCodeForWin32(DWORD err) {
  if (err == ERROR_NO_SUCH_LOGON_SESSION) {
    return "unavailable";
  }
  return "keychain";
}

bool Utf8ToUtf16Strict(const std::string& utf8, std::wstring* out) {
  if (utf8.empty()) {
    if (out != nullptr) {
      out->clear();
    }
    return true;
  }
  if (utf8.size() > static_cast<size_t>(std::numeric_limits<int>::max())) {
    return false;
  }
  const int input_len = static_cast<int>(utf8.size());
  const int needed = ::MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(), input_len, nullptr, 0);
  if (needed <= 0) {
    return false;
  }
  if (out == nullptr) {
    return true;
  }
  std::wstring wide(static_cast<size_t>(needed), L'\0');
  const int written = ::MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(), input_len, wide.data(),
      needed);
  if (written != needed) {
    return false;
  }
  *out = std::move(wide);
  return true;
}

std::string Utf16ToUtf8(const wchar_t* wide, size_t len) {
  if (wide == nullptr || len == 0 ||
      len > static_cast<size_t>(std::numeric_limits<int>::max())) {
    return std::string();
  }
  const int input_len = static_cast<int>(len);
  const int needed = ::WideCharToMultiByte(
      CP_UTF8, 0, wide, input_len, nullptr, 0, nullptr, nullptr);
  if (needed <= 0) {
    return std::string();
  }
  std::string utf8(static_cast<size_t>(needed), '\0');
  const int written = ::WideCharToMultiByte(
      CP_UTF8, 0, wide, input_len, utf8.data(), needed, nullptr, nullptr);
  if (written != needed) {
    return std::string();
  }
  return utf8;
}

std::string FormatWin32Error(DWORD code) {
  wchar_t* buffer = nullptr;
  const DWORD flags = FORMAT_MESSAGE_ALLOCATE_BUFFER |
                      FORMAT_MESSAGE_FROM_SYSTEM |
                      FORMAT_MESSAGE_IGNORE_INSERTS;
  const DWORD count = ::FormatMessageW(
      flags, nullptr, code, MAKELANGID(LANG_NEUTRAL, SUBLANG_DEFAULT),
      reinterpret_cast<LPWSTR>(&buffer), 0, nullptr);
  if (count == 0 || buffer == nullptr) {
    if (buffer != nullptr) {
      ::LocalFree(buffer);
    }
    return "Windows error " + std::to_string(code);
  }
  size_t len = static_cast<size_t>(count);
  while (len > 0 && (buffer[len - 1] == L'\r' || buffer[len - 1] == L'\n' ||
                     buffer[len - 1] == L' ')) {
    --len;
  }
  std::string text = Utf16ToUtf8(buffer, len);
  ::LocalFree(buffer);
  if (text.empty()) {
    return "Windows error " + std::to_string(code);
  }
  return text;
}

bool ValidateAndBuildTarget(const std::string& name,
                            const std::string& service,
                            std::wstring* out_wide_name,
                            std::wstring* out_target,
                            KeychainResult* out_error) {
  if (name.empty()) {
    *out_error = MakeError("args", "name missing");
    return false;
  }
  if (name.find('\0') != std::string::npos ||
      service.empty() || service.find('\0') != std::string::npos) {
    *out_error = MakeError("args", "invalid name");
    return false;
  }
  std::wstring wide_name;
  std::wstring wide_service;
  if (!Utf8ToUtf16Strict(name, &wide_name) ||
      !Utf8ToUtf16Strict(service, &wide_service)) {
    *out_error = MakeError("args", "invalid name");
    return false;
  }
  std::wstring target = wide_service + L"/" + wide_name;
  if (target.size() >= CRED_MAX_GENERIC_TARGET_NAME_LENGTH) {
    *out_error = MakeError("args", "name too long");
    return false;
  }
  *out_wide_name = std::move(wide_name);
  *out_target = std::move(target);
  return true;
}

std::string BuildEntropy(const std::string& service, const std::string& name) {
  return service + ":keychain:v1:" + name;
}

void WipeBytes(std::vector<BYTE>* bytes) {
  if (bytes != nullptr && !bytes->empty()) {
    ::SecureZeroMemory(bytes->data(), bytes->size());
  }
}

}  // namespace

void WipeString(std::string* secret) {
  if (secret != nullptr && !secret->empty()) {
    ::SecureZeroMemory(secret->data(), secret->size());
  }
}

KeychainResult Read(const std::string& name, const std::string& service) {
  std::wstring wide_name;
  std::wstring target;
  KeychainResult error;
  if (!ValidateAndBuildTarget(name, service, &wide_name, &target, &error)) {
    return error;
  }

  PCREDENTIALW cred = nullptr;
  if (::CredReadW(target.c_str(), CRED_TYPE_GENERIC, 0, &cred) == FALSE) {
    const DWORD err = ::GetLastError();
    if (err == ERROR_NOT_FOUND) {
      KeychainResult missing;
      missing.ok = true;
      return missing;
    }
    return MakeError(ErrorCodeForWin32(err),
                     "read " + name + ": " + FormatWin32Error(err), err);
  }

  std::vector<BYTE> raw;
  if (cred->CredentialBlob != nullptr && cred->CredentialBlobSize > 0) {
    raw.assign(cred->CredentialBlob,
               cred->CredentialBlob + cred->CredentialBlobSize);
  }
  ::CredFree(cred);

  std::string secret;
  if (raw.size() >= sizeof(kDpapiMagic) &&
      std::memcmp(raw.data(), kDpapiMagic, sizeof(kDpapiMagic)) == 0) {
    const size_t cipher_size = raw.size() - sizeof(kDpapiMagic);
    if (cipher_size > static_cast<size_t>(std::numeric_limits<DWORD>::max())) {
      WipeBytes(&raw);
      return MakeError("keychain", "read " + name + ": invalid credential size");
    }
    BYTE empty_byte = 0;
    DATA_BLOB in_blob = {};
    in_blob.cbData = static_cast<DWORD>(cipher_size);
    in_blob.pbData = cipher_size > 0 ? raw.data() + sizeof(kDpapiMagic) : &empty_byte;

    std::string entropy = BuildEntropy(service, name);
    DATA_BLOB entropy_blob = {};
    entropy_blob.cbData = static_cast<DWORD>(entropy.size());
    entropy_blob.pbData =
        reinterpret_cast<BYTE*>(const_cast<char*>(entropy.data()));

    DATA_BLOB out_blob = {};
    const BOOL ok = ::CryptUnprotectData(
        &in_blob, nullptr, &entropy_blob, nullptr, nullptr,
        CRYPTPROTECT_UI_FORBIDDEN, &out_blob);
    WipeBytes(&raw);
    if (ok == FALSE) {
      const DWORD err = ::GetLastError();
      return MakeError(ErrorCodeForWin32(err),
                       "read " + name + ": " + FormatWin32Error(err), err);
    }
    if (out_blob.pbData != nullptr && out_blob.cbData > 0) {
      secret.assign(reinterpret_cast<const char*>(out_blob.pbData),
                    static_cast<size_t>(out_blob.cbData));
      ::SecureZeroMemory(out_blob.pbData, out_blob.cbData);
    }
    if (out_blob.pbData != nullptr) {
      ::LocalFree(out_blob.pbData);
    }
  } else {
    if (!raw.empty()) {
      secret.assign(reinterpret_cast<const char*>(raw.data()), raw.size());
      WipeBytes(&raw);
    }
  }

  if (!Utf8ToUtf16Strict(secret, nullptr)) {
    WipeString(&secret);
    return MakeError("keychain", "read " + name + ": invalid UTF-8 data");
  }

  KeychainResult result;
  result.ok = true;
  result.value = std::move(secret);
  return result;
}

KeychainResult Write(const std::string& name,
                     const std::string& value,
                     const std::string& service) {
  std::wstring wide_name;
  std::wstring target;
  KeychainResult error;
  if (!ValidateAndBuildTarget(name, service, &wide_name, &target, &error)) {
    return error;
  }

  if (value.size() > static_cast<size_t>(std::numeric_limits<DWORD>::max())) {
    return MakeError("keychain", "write " + name + ": value too large");
  }

  BYTE empty_byte = 0;
  DATA_BLOB in_blob = {};
  in_blob.cbData = static_cast<DWORD>(value.size());
  in_blob.pbData = value.empty()
                       ? &empty_byte
                       : reinterpret_cast<BYTE*>(const_cast<char*>(value.data()));

  std::string entropy = BuildEntropy(service, name);
  if (entropy.size() > static_cast<size_t>(std::numeric_limits<DWORD>::max())) {
    return MakeError("args", "name too long");
  }
  DATA_BLOB entropy_blob = {};
  entropy_blob.cbData = static_cast<DWORD>(entropy.size());
  entropy_blob.pbData =
      reinterpret_cast<BYTE*>(const_cast<char*>(entropy.data()));

  DATA_BLOB out_blob = {};
  if (::CryptProtectData(&in_blob, L"Minerva Secret", &entropy_blob, nullptr,
                         nullptr, CRYPTPROTECT_UI_FORBIDDEN,
                         &out_blob) == FALSE) {
    const DWORD err = ::GetLastError();
    return MakeError(ErrorCodeForWin32(err),
                     "write " + name + ": " + FormatWin32Error(err), err);
  }

  const size_t total_size =
      sizeof(kDpapiMagic) + static_cast<size_t>(out_blob.cbData);
  std::vector<BYTE> payload(total_size);
  std::memcpy(payload.data(), kDpapiMagic, sizeof(kDpapiMagic));
  if (out_blob.pbData != nullptr && out_blob.cbData > 0) {
    std::memcpy(payload.data() + sizeof(kDpapiMagic), out_blob.pbData,
                static_cast<size_t>(out_blob.cbData));
  }
  if (out_blob.pbData != nullptr) {
    ::LocalFree(out_blob.pbData);
  }

  if (payload.size() > CRED_MAX_CREDENTIAL_BLOB_SIZE) {
    WipeBytes(&payload);
    return MakeError(
        "keychain",
        "write " + name +
            ": secret exceeds Windows Credential Manager size limit");
  }

  std::wstring comment = L"Minerva (" + wide_name + L")";
  if (comment.size() >= CRED_MAX_STRING_LENGTH) {
    comment.resize(CRED_MAX_STRING_LENGTH - 1);
  }

  CREDENTIALW cred = {};
  cred.Type = CRED_TYPE_GENERIC;
  cred.TargetName = target.data();
  cred.Comment = comment.data();
  cred.CredentialBlobSize = static_cast<DWORD>(payload.size());
  cred.CredentialBlob = payload.data();
  cred.Persist = CRED_PERSIST_LOCAL_MACHINE;
  if (wide_name.size() < CRED_MAX_USERNAME_LENGTH) {
    cred.UserName = wide_name.data();
  }

  const BOOL ok = ::CredWriteW(&cred, 0);
  const DWORD err = ok == FALSE ? ::GetLastError() : ERROR_SUCCESS;
  WipeBytes(&payload);

  if (ok == FALSE) {
    return MakeError(ErrorCodeForWin32(err),
                     "write " + name + ": " + FormatWin32Error(err), err);
  }

  KeychainResult result;
  result.ok = true;
  return result;
}

KeychainResult Delete(const std::string& name, const std::string& service) {
  std::wstring wide_name;
  std::wstring target;
  KeychainResult error;
  if (!ValidateAndBuildTarget(name, service, &wide_name, &target, &error)) {
    return error;
  }

  if (::CredDeleteW(target.c_str(), CRED_TYPE_GENERIC, 0) == FALSE) {
    const DWORD err = ::GetLastError();
    if (err != ERROR_NOT_FOUND) {
      return MakeError(ErrorCodeForWin32(err),
                       "delete " + name + ": " + FormatWin32Error(err), err);
    }
  }

  KeychainResult result;
  result.ok = true;
  return result;
}

}  // namespace minerva_keychain
