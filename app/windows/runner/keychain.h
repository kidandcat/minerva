#ifndef RUNNER_KEYCHAIN_H_
#define RUNNER_KEYCHAIN_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <memory>

// Method channel `minerva/keychain` backed by Windows Credential Manager with
// DPAPI-sealed payloads (matching macos/Runner/Keychain.swift).
class Keychain {
 public:
  explicit Keychain(flutter::BinaryMessenger* messenger);
  ~Keychain();

  Keychain(const Keychain&) = delete;
  Keychain& operator=(const Keychain&) = delete;

 private:
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_KEYCHAIN_H_
