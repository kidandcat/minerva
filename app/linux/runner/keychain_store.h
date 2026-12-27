#ifndef FLUTTER_KEYCHAIN_STORE_H_
#define FLUTTER_KEYCHAIN_STORE_H_

#include <gio/gio.h>
#include <glib.h>
#include <libsecret/secret.h>

#include <string>

// Pure libsecret helpers shared between the Flutter channel handler and the
// standalone native unit test (no Flutter headers required).
extern const char* const kMinervaKeychainService;

const SecretSchema* MinervaKeychainSchema();

// Returns a newly allocated GHashTable (owned by caller) matching |service| and
// |name|.
GHashTable* MinervaKeychainAttributes(
    const char* name,
    const char* service = kMinervaKeychainService);

std::string MinervaKeychainLabel(const char* name);

// True when |error| indicates that the host has no usable Secret Service daemon
// or session D-Bus (e.g. headless Linux). Returns false for locked keyrings,
// cancelled prompts, access denial, or auth errors.
bool MinervaKeychainIsUnavailableError(const GError* error);

// Maps a GError to the Dart channel error code ("unavailable" or "keychain").
const char* MinervaKeychainErrorCode(const GError* error);

std::string MinervaKeychainFormatError(const char* op,
                                       const char* name,
                                       const GError* error);

#endif  // FLUTTER_KEYCHAIN_STORE_H_
