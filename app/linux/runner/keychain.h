#ifndef FLUTTER_KEYCHAIN_H_
#define FLUTTER_KEYCHAIN_H_

#include <flutter_linux/flutter_linux.h>
#include <gio/gio.h>

// Method channel `minerva/keychain` backed by libsecret / Secret Service
// (matching macos/Runner/Keychain.swift).
class MinervaKeychain {
 public:
  explicit MinervaKeychain(FlBinaryMessenger* messenger);
  ~MinervaKeychain();

  MinervaKeychain(const MinervaKeychain&) = delete;
  MinervaKeychain& operator=(const MinervaKeychain&) = delete;

 private:
  static void HandleMethodCall(FlMethodChannel* channel,
                               FlMethodCall* method_call,
                               gpointer user_data);

  FlMethodChannel* channel_ = nullptr;
  GCancellable* cancellable_ = nullptr;
};

#endif  // FLUTTER_KEYCHAIN_H_
