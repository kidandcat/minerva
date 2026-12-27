#include "keychain_store.h"

#include <cstring>
#include <iostream>
#include <string>

namespace {

bool Expect(bool cond, const std::string& message) {
  if (!cond) {
    std::cerr << "FAIL: " << message << "\n";
    return false;
  }
  return true;
}

bool CheckErrorClassification(GQuark domain,
                              gint code,
                              const char* message,
                              bool expected_unavailable,
                              const char* label) {
  g_autoptr(GError) err = g_error_new_literal(domain, code, message);
  const bool actual = MinervaKeychainIsUnavailableError(err);
  const char* actual_code = MinervaKeychainErrorCode(err);
  const char* expected_code = expected_unavailable ? "unavailable" : "keychain";
  return Expect(actual == expected_unavailable &&
                    std::strcmp(actual_code, expected_code) == 0,
                std::string("error classification mismatch for ") + label);
}

}  // namespace

int main() {
  bool ok = true;

  // Schema metadata.
  const SecretSchema* schema = MinervaKeychainSchema();
  ok &= Expect(schema != nullptr, "schema must not be null");
  ok &= Expect(std::strcmp(schema->name, kMinervaKeychainService) == 0,
               "schema name matches service");
  ok &= Expect(schema->flags == SECRET_SCHEMA_NONE,
               "schema flags should be SECRET_SCHEMA_NONE");
  ok &= Expect(std::strcmp(schema->attributes[0].name, "service") == 0 &&
                   schema->attributes[0].type == SECRET_SCHEMA_ATTRIBUTE_STRING,
               "first attribute must be string 'service'");
  ok &= Expect(std::strcmp(schema->attributes[1].name, "account") == 0 &&
                   schema->attributes[1].type == SECRET_SCHEMA_ATTRIBUTE_STRING,
               "second attribute must be string 'account'");
  ok &= Expect(schema->attributes[2].name == nullptr,
               "attributes must be null-terminated");

  // Attributes and label.
  g_autoptr(GHashTable) attrs = MinervaKeychainAttributes("vault_key");
  ok &= Expect(g_hash_table_size(attrs) == 2, "attributes size should be 2");
  const char* service =
      static_cast<const char*>(g_hash_table_lookup(attrs, "service"));
  const char* account =
      static_cast<const char*>(g_hash_table_lookup(attrs, "account"));
  ok &= Expect(service != nullptr &&
                   std::strcmp(service, kMinervaKeychainService) == 0,
               "service attribute value");
  ok &= Expect(account != nullptr && std::strcmp(account, "vault_key") == 0,
               "account attribute value");
  ok &= Expect(MinervaKeychainLabel("vault_key") == "Minerva (vault_key)",
               "label format");

  // Null error.
  ok &= Expect(!MinervaKeychainIsUnavailableError(nullptr) &&
                   std::strcmp(MinervaKeychainErrorCode(nullptr), "keychain") ==
                       0,
               "null error maps to keychain");

  // Unavailable errors.
  ok &= CheckErrorClassification(G_DBUS_ERROR, G_DBUS_ERROR_SERVICE_UNKNOWN,
                                 "service unknown", true,
                                 "G_DBUS_ERROR_SERVICE_UNKNOWN");
  ok &= CheckErrorClassification(G_DBUS_ERROR, G_DBUS_ERROR_NAME_HAS_NO_OWNER,
                                 "no owner", true,
                                 "G_DBUS_ERROR_NAME_HAS_NO_OWNER");
  ok &= CheckErrorClassification(
      G_DBUS_ERROR, G_DBUS_ERROR_SPAWN_SERVICE_NOT_FOUND, "not found", true,
      "G_DBUS_ERROR_SPAWN_SERVICE_NOT_FOUND");
  ok &= CheckErrorClassification(G_DBUS_ERROR, G_DBUS_ERROR_SPAWN_EXEC_FAILED,
                                 "exec failed", true,
                                 "G_DBUS_ERROR_SPAWN_EXEC_FAILED");
  ok &= CheckErrorClassification(G_DBUS_ERROR, G_DBUS_ERROR_SPAWN_CHILD_EXITED,
                                 "child exited", true,
                                 "G_DBUS_ERROR_SPAWN_CHILD_EXITED");
  ok &=
      CheckErrorClassification(G_DBUS_ERROR, G_DBUS_ERROR_SPAWN_CHILD_SIGNALED,
                               "child signaled", true,
                               "G_DBUS_ERROR_SPAWN_CHILD_SIGNALED");
  ok &= CheckErrorClassification(G_DBUS_ERROR, G_DBUS_ERROR_SPAWN_FAILED,
                                 "spawn failed", true,
                                 "G_DBUS_ERROR_SPAWN_FAILED");
  ok &= CheckErrorClassification(G_DBUS_ERROR, G_DBUS_ERROR_NO_SERVER,
                                 "no server", true, "G_DBUS_ERROR_NO_SERVER");
  ok &= CheckErrorClassification(G_DBUS_ERROR, G_DBUS_ERROR_DISCONNECTED,
                                 "disconnected", true,
                                 "G_DBUS_ERROR_DISCONNECTED");
  ok &= CheckErrorClassification(G_IO_ERROR, G_IO_ERROR_NOT_SUPPORTED,
                                 "not supported", true,
                                 "G_IO_ERROR_NOT_SUPPORTED");
  ok &= CheckErrorClassification(G_IO_ERROR, G_IO_ERROR_NOT_FOUND, "not found",
                                 true, "G_IO_ERROR_NOT_FOUND");
  ok &= CheckErrorClassification(G_IO_ERROR, G_IO_ERROR_CONNECTION_REFUSED,
                                 "refused", true,
                                 "G_IO_ERROR_CONNECTION_REFUSED");
  ok &= CheckErrorClassification(G_IO_ERROR, G_IO_ERROR_NOT_CONNECTED,
                                 "not connected", true,
                                 "G_IO_ERROR_NOT_CONNECTED");
  ok &= CheckErrorClassification(G_SPAWN_ERROR, G_SPAWN_ERROR_NOENT,
                                 "spawn enoent", true, "G_SPAWN_ERROR_NOENT");
  ok &= CheckErrorClassification(
      G_IO_ERROR, G_IO_ERROR_FAILED,
      "The name org.freedesktop.secrets was not provided by any .service files",
      true, "message fallback org.freedesktop.secrets");
  ok &= CheckErrorClassification(
      G_IO_ERROR, G_IO_ERROR_FAILED,
      "Cannot autolaunch D-Bus without X11 $DISPLAY", true,
      "message fallback Cannot autolaunch D-Bus");
  ok &= CheckErrorClassification(
      G_IO_ERROR, G_IO_ERROR_FAILED,
      "Failed to determine DBUS_SESSION_BUS_ADDRESS", true,
      "message fallback DBUS_SESSION_BUS_ADDRESS");

  // Non-unavailable errors (must NOT fall back to files).
  ok &= CheckErrorClassification(SECRET_ERROR, SECRET_ERROR_IS_LOCKED,
                                 "keyring locked", false,
                                 "SECRET_ERROR_IS_LOCKED");
  ok &= CheckErrorClassification(G_IO_ERROR, G_IO_ERROR_CANCELLED, "cancelled",
                                 false, "G_IO_ERROR_CANCELLED");
  ok &= CheckErrorClassification(G_DBUS_ERROR, G_DBUS_ERROR_ACCESS_DENIED,
                                 "access denied", false,
                                 "G_DBUS_ERROR_ACCESS_DENIED");
  ok &= CheckErrorClassification(G_DBUS_ERROR, G_DBUS_ERROR_AUTH_FAILED,
                                 "auth failed", false,
                                 "G_DBUS_ERROR_AUTH_FAILED");

  // Error formatting.
  {
    g_autoptr(GError) err =
        g_error_new_literal(SECRET_ERROR, SECRET_ERROR_IS_LOCKED, "locked");
    ok &= Expect(MinervaKeychainFormatError("read", "vault_key", err) ==
                     "read vault_key: locked",
                 "format error string");
  }

  // Real libsecret call against a nonexistent session bus must report
  // unavailable.
  g_setenv("DBUS_SESSION_BUS_ADDRESS",
           "unix:path=/nonexistent/minerva-keychain-test-bus", TRUE);
  g_autoptr(GError) bus_error = nullptr;
  gchar* secret =
      secret_password_lookupv_sync(schema, attrs, nullptr, &bus_error);
  if (secret != nullptr) {
    secret_password_free(secret);
  }
  ok &= Expect(bus_error != nullptr,
               "libsecret lookup on missing bus must return an error");
  if (bus_error != nullptr) {
    std::cout << "libsecret error: domain=" << g_quark_to_string(bus_error->domain)
              << " code=" << bus_error->code
              << " message=" << bus_error->message << "\n";
    ok &= Expect(MinervaKeychainIsUnavailableError(bus_error) &&
                     std::strcmp(MinervaKeychainErrorCode(bus_error),
                                 "unavailable") == 0,
                 "libsecret missing-bus error must classify as unavailable");
  }

  if (!ok) {
    return 1;
  }
  std::cout << "ALL LINUX KEYCHAIN TESTS PASSED\n";
  return 0;
}
