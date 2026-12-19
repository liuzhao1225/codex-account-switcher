#ifndef SWITCHER_PLATFORM_H
#define SWITCHER_PLATFORM_H
#include <stddef.h>
#include <stdint.h>
// Platform primitives only; account policy is implemented in Swift.
uint32_t switcher_restrict_path(const char *utf8_path, int directory);
uint32_t switcher_atomic_write(const char *utf8_path, const void *bytes, size_t count, int durable);
uint32_t switcher_check_path(const char *utf8_path);
// Remove a directory tree using extended-length Windows paths, rejecting reparse points.
uint32_t switcher_remove_directory(const char *utf8_path);
// Install folders of the current user's packages in a Store package family, one per line.
// Folders that do not fit in `capacity` are left out.
uint32_t switcher_package_roots(const char *utf8_family, char *utf8_buffer, size_t capacity);
// Windows Credential Manager primitives for Antigravity CLI compatibility (zalando/go-keyring).
uint32_t switcher_cred_read(const char *utf8_target, uint8_t **out_bytes, size_t *out_len);
uint32_t switcher_cred_write(const char *utf8_target, const char *utf8_user, const void *bytes, size_t count);
uint32_t switcher_cred_delete(const char *utf8_target);
void switcher_free_bytes(void *ptr);
#endif
