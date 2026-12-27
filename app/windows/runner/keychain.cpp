#include "keychain.h"

#include <flutter/standard_method_codec.h>

#include <string>
#include <variant>

#include "keychain_store.h"

namespace {

const std::string* LookupStringArg(const flutter::EncodableMap* args,
                                   const char* key) {
  if (args == nullptr) {
    return nullptr;
  }
  const auto it = args->find(flutter::EncodableValue(std::string(key)));
  if (it == args->end()) {
    return nullptr;
  }
  return std::get_if<std::string>(&it->second);
}

void RespondError(
    const minerva_keychain::KeychainResult& res,
    flutter::MethodResult<flutter::EncodableValue>* result) {
  if (res.os_error != 0) {
    result->Error(res.error_code, res.error_message,
                  flutter::EncodableValue(res.os_error));
    return;
  }
  result->Error(res.error_code, res.error_message);
}

}  // namespace

Keychain::Keychain(flutter::BinaryMessenger* messenger)
    : channel_(std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger,
          "minerva/keychain",
          &flutter::StandardMethodCodec::GetInstance())) {
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });
}

Keychain::~Keychain() {
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
  }
}

void Keychain::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  if (method != "read" && method != "write" && method != "delete") {
    result->NotImplemented();
    return;
  }

  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
  const std::string* name = LookupStringArg(args, "name");
  if (name == nullptr || name->empty()) {
    result->Error("args", "name missing");
    return;
  }

  if (method == "read") {
    minerva_keychain::KeychainResult res = minerva_keychain::Read(*name);
    if (!res.ok) {
      RespondError(res, result.get());
      return;
    }
    if (res.value.has_value()) {
      result->Success(flutter::EncodableValue(*res.value));
      minerva_keychain::WipeString(&(*res.value));
      return;
    }
    result->Success();
    return;
  }

  if (method == "write") {
    const std::string* value = LookupStringArg(args, "value");
    if (value == nullptr) {
      result->Error("args", "value missing");
      return;
    }
    const minerva_keychain::KeychainResult res =
        minerva_keychain::Write(*name, *value);
    if (!res.ok) {
      RespondError(res, result.get());
      return;
    }
    result->Success();
    return;
  }

  const minerva_keychain::KeychainResult res = minerva_keychain::Delete(*name);
  if (!res.ok) {
    RespondError(res, result.get());
    return;
  }
  result->Success();
}
