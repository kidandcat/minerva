#include "keychain_store.h"

#include <cstring>
#include <string>

const char* const kMinervaKeychainService = "com.kidandcat.minerva";

const SecretSchema* MinervaKeychainSchema() {
  static const SecretSchema kSchema = {
      "com.kidandcat.minerva",
      SECRET_SCHEMA_NONE,
      {
          {"service", SECRET_SCHEMA_ATTRIBUTE_STRING},
          {"account", SECRET_SCHEMA_ATTRIBUTE_STRING},
          {nullptr, static_cast<SecretSchemaAttributeType>(0)},
      },
  };
  return &kSchema;
}

GHashTable* MinervaKeychainAttributes(const char* name, const char* service) {
  GHashTable* attrs =
      g_hash_table_new_full(g_str_hash, g_str_equal, g_free, g_free);
  g_hash_table_insert(attrs, g_strdup("service"), g_strdup(service));
  g_hash_table_insert(attrs, g_strdup("account"), g_strdup(name));
  return attrs;
}

std::string MinervaKeychainLabel(const char* name) {
  return std::string("Minerva (") + name + ")";
}

bool MinervaKeychainIsUnavailableError(const GError* error) {
  if (error == nullptr) {
    return false;
  }

  if (error->domain == G_DBUS_ERROR) {
    if (error->code == G_DBUS_ERROR_SERVICE_UNKNOWN ||
        error->code == G_DBUS_ERROR_NAME_HAS_NO_OWNER ||
        error->code == G_DBUS_ERROR_SPAWN_SERVICE_NOT_FOUND ||
        error->code == G_DBUS_ERROR_SPAWN_EXEC_FAILED ||
        error->code == G_DBUS_ERROR_SPAWN_CHILD_EXITED ||
        error->code == G_DBUS_ERROR_SPAWN_CHILD_SIGNALED ||
        error->code == G_DBUS_ERROR_SPAWN_FAILED ||
        error->code == G_DBUS_ERROR_NO_SERVER ||
        error->code == G_DBUS_ERROR_DISCONNECTED) {
      return true;
    }
  }

  if (error->domain == G_IO_ERROR) {
    if (error->code == G_IO_ERROR_NOT_SUPPORTED ||
        error->code == G_IO_ERROR_NOT_FOUND ||
        error->code == G_IO_ERROR_CONNECTION_REFUSED ||
        error->code == G_IO_ERROR_NOT_CONNECTED) {
      return true;
    }
  }

  if (error->domain == G_SPAWN_ERROR) {
    return true;
  }

  if (error->message != nullptr) {
    const char* msg = error->message;
    if ((std::strstr(msg, "org.freedesktop.secrets") != nullptr &&
         std::strstr(msg, "not provided") != nullptr) ||
        std::strstr(msg, "Cannot autolaunch D-Bus") != nullptr ||
        std::strstr(msg, "DBUS_SESSION_BUS_ADDRESS") != nullptr) {
      return true;
    }
  }

  return false;
}

const char* MinervaKeychainErrorCode(const GError* error) {
  return MinervaKeychainIsUnavailableError(error) ? "unavailable" : "keychain";
}

std::string MinervaKeychainFormatError(const char* op,
                                       const char* name,
                                       const GError* error) {
  const char* msg =
      (error != nullptr && error->message != nullptr) ? error->message
                                                      : "unknown error";
  return std::string(op) + " " + name + ": " + msg;
}
