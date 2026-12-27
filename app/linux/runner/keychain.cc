#include "keychain.h"

#include <libsecret/secret.h>

#include <cstdint>
#include <cstring>
#include <memory>
#include <string>

#include "keychain_store.h"

namespace {

struct CallContext {
  FlMethodCall* call = nullptr;
  GCancellable* cancellable = nullptr;
  std::string op;
  std::string name;

  CallContext(FlMethodCall* method_call,
              GCancellable* cancel,
              const char* operation,
              const char* secret_name)
      : call(FL_METHOD_CALL(g_object_ref(method_call))),
        cancellable(G_CANCELLABLE(g_object_ref(cancel))),
        op(operation),
        name(secret_name) {}

  ~CallContext() {
    g_clear_object(&cancellable);
    g_clear_object(&call);
  }
};

const char* LookupStringArg(FlValue* map, const char* key) {
  if (map == nullptr || fl_value_get_type(map) != FL_VALUE_TYPE_MAP) {
    return nullptr;
  }
  FlValue* entry = fl_value_lookup_string(map, key);
  if (entry == nullptr || fl_value_get_type(entry) != FL_VALUE_TYPE_STRING) {
    return nullptr;
  }
  return fl_value_get_string(entry);
}

void RespondError(FlMethodCall* call,
                  const char* code,
                  const std::string& message,
                  bool has_details,
                  int64_t details) {
  g_autoptr(FlValue) detail_val =
      has_details ? fl_value_new_int(details) : nullptr;
  g_autoptr(FlMethodResponse) response = FL_METHOD_RESPONSE(
      fl_method_error_response_new(code, message.c_str(), detail_val));
  fl_method_call_respond(call, response, nullptr);
}

void RespondSuccess(FlMethodCall* call, FlValue* result) {
  g_autoptr(FlMethodResponse) response =
      FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  fl_method_call_respond(call, response, nullptr);
}

void RespondGError(const CallContext& ctx, const GError* error) {
  RespondError(ctx.call, MinervaKeychainErrorCode(error),
               MinervaKeychainFormatError(ctx.op.c_str(), ctx.name.c_str(),
                                          error),
               true, static_cast<int64_t>(error->code));
}

void OnLookupDone(GObject* source_object,
                  GAsyncResult* result,
                  gpointer user_data) {
  std::unique_ptr<CallContext> ctx(static_cast<CallContext*>(user_data));
  g_autoptr(GError) error = nullptr;
  gchar* password = secret_password_lookup_finish(result, &error);

  if (g_cancellable_is_cancelled(ctx->cancellable)) {
    if (password != nullptr) {
      secret_password_free(password);
    }
    return;
  }

  if (error != nullptr) {
    if (password != nullptr) {
      secret_password_free(password);
    }
    RespondGError(*ctx, error);
    return;
  }

  if (password == nullptr) {
    RespondSuccess(ctx->call, nullptr);
    return;
  }

  if (!g_utf8_validate(password, -1, nullptr)) {
    secret_password_free(password);
    RespondError(ctx->call, "keychain",
                 std::string("read ") + ctx->name + ": invalid UTF-8 data",
                 false, 0);
    return;
  }

  g_autoptr(FlValue) value = fl_value_new_string(password);
  secret_password_free(password);
  RespondSuccess(ctx->call, value);
}

void OnStoreDone(GObject* source_object,
                 GAsyncResult* result,
                 gpointer user_data) {
  std::unique_ptr<CallContext> ctx(static_cast<CallContext*>(user_data));
  g_autoptr(GError) error = nullptr;
  const gboolean stored = secret_password_store_finish(result, &error);

  if (g_cancellable_is_cancelled(ctx->cancellable)) {
    return;
  }

  if (error != nullptr) {
    RespondGError(*ctx, error);
    return;
  }

  if (!stored) {
    RespondError(ctx->call, "keychain",
                 std::string("write ") + ctx->name + ": failed to store secret",
                 false, 0);
    return;
  }

  RespondSuccess(ctx->call, nullptr);
}

void OnClearDone(GObject* source_object,
                 GAsyncResult* result,
                 gpointer user_data) {
  std::unique_ptr<CallContext> ctx(static_cast<CallContext*>(user_data));
  g_autoptr(GError) error = nullptr;
  // secret_password_clear_finish returns FALSE with error == nullptr when no
  // item matched; treat that as success.
  (void)secret_password_clear_finish(result, &error);

  if (g_cancellable_is_cancelled(ctx->cancellable)) {
    return;
  }

  if (error != nullptr) {
    RespondGError(*ctx, error);
    return;
  }

  RespondSuccess(ctx->call, nullptr);
}

}  // namespace

MinervaKeychain::MinervaKeychain(FlBinaryMessenger* messenger)
    : cancellable_(g_cancellable_new()) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  channel_ = fl_method_channel_new(messenger, "minerva/keychain",
                                   FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel_, HandleMethodCall, this,
                                            nullptr);
}

MinervaKeychain::~MinervaKeychain() {
  if (cancellable_ != nullptr) {
    g_cancellable_cancel(cancellable_);
    g_clear_object(&cancellable_);
  }
  if (channel_ != nullptr) {
    fl_method_channel_set_method_call_handler(channel_, nullptr, nullptr,
                                              nullptr);
    g_clear_object(&channel_);
  }
}

void MinervaKeychain::HandleMethodCall(FlMethodChannel* channel,
                                       FlMethodCall* method_call,
                                       gpointer user_data) {
  auto* self = static_cast<MinervaKeychain*>(user_data);
  const gchar* method = fl_method_call_get_name(method_call);

  if (std::strcmp(method, "read") != 0 && std::strcmp(method, "write") != 0 &&
      std::strcmp(method, "delete") != 0) {
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
    fl_method_call_respond(method_call, response, nullptr);
    return;
  }

  FlValue* args = fl_method_call_get_args(method_call);
  const char* name = LookupStringArg(args, "name");
  if (name == nullptr || name[0] == '\0') {
    RespondError(method_call, "args", "name missing", false, 0);
    return;
  }

  g_autoptr(GHashTable) attrs = MinervaKeychainAttributes(name);

  if (std::strcmp(method, "read") == 0) {
    auto* ctx = new CallContext(method_call, self->cancellable_, "read", name);
    secret_password_lookupv(MinervaKeychainSchema(), attrs, self->cancellable_,
                            OnLookupDone, ctx);
    return;
  }

  if (std::strcmp(method, "write") == 0) {
    const char* value = LookupStringArg(args, "value");
    if (value == nullptr) {
      RespondError(method_call, "args", "value missing", false, 0);
      return;
    }
    const std::string label = MinervaKeychainLabel(name);
    auto* ctx = new CallContext(method_call, self->cancellable_, "write", name);
    secret_password_storev(MinervaKeychainSchema(), attrs,
                           SECRET_COLLECTION_DEFAULT, label.c_str(), value,
                           self->cancellable_, OnStoreDone, ctx);
    return;
  }

  auto* ctx = new CallContext(method_call, self->cancellable_, "delete", name);
  secret_password_clearv(MinervaKeychainSchema(), attrs, self->cancellable_,
                         OnClearDone, ctx);
}
