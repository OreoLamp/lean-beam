/*
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
*/

/* Test-only filesystem fixtures Lean's runtime does not provide: real symbolic links, FIFOs and
POSIX mode bits. Linked into the `BeamTest` library only; nothing shipped calls these. */

#include <lean/lean.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#if !defined(_WIN32)
#include <signal.h>
#include <sys/types.h>
#include <unistd.h>
#endif

static int valid_path(b_lean_obj_arg path) {
  return strlen(lean_string_cstr(path)) == lean_string_size(path) - 1;
}

static lean_obj_res path_error(int error, b_lean_obj_arg path) {
  return lean_io_result_mk_error(lean_decode_io_error(error, path));
}

#if defined(_WIN32)
#include <windef.h>
#include <winbase.h>
#include <errhandlingapi.h>
#include <fileapi.h>
#include <handleapi.h>
#include <stringapiset.h>
#include <winnls.h>

#ifndef SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE
#define SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE 0x2
#endif

static WCHAR *wide_path(b_lean_obj_arg path) {
  const char *utf8 = lean_string_cstr(path);
  int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, NULL, 0);
  if (!size) return NULL;
  WCHAR *wide = malloc((size_t)size * sizeof(WCHAR));
  if (wide && !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, wide, size)) {
    free(wide);
    return NULL;
  }
  return wide;
}

static lean_obj_res windows_error(DWORD error, const char *what) {
  return lean_io_result_mk_error(lean_mk_io_error_other_error(error, lean_mk_string(what)));
}
#endif

/* A real symbolic link naming `target` verbatim. `directory` selects a Windows directory link;
POSIX links have no kind. Windows never substitutes a junction. */
LEAN_EXPORT lean_obj_res lean_beam_test_symlink(
    b_lean_obj_arg target, b_lean_obj_arg link, uint8_t directory, lean_obj_arg world) {
  (void)world;
  if (!valid_path(target)) return path_error(EINVAL, target);
  if (!valid_path(link)) return path_error(EINVAL, link);
#if defined(_WIN32)
  WCHAR *wide_target = wide_path(target), *wide_link = wide_path(link);
  DWORD flags = SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE |
    (directory ? SYMBOLIC_LINK_FLAG_DIRECTORY : 0);
  BOOL made = wide_target && wide_link && CreateSymbolicLinkW(wide_link, wide_target, flags);
  DWORD error = made ? ERROR_SUCCESS : GetLastError();
  free(wide_target);
  free(wide_link);
  if (!made) return windows_error(error, "cannot create a symbolic link (Windows needs Developer Mode)");
#else
  (void)directory;
  if (symlink(lean_string_cstr(target), lean_string_cstr(link)) != 0) return path_error(errno, link);
#endif
  return lean_io_result_mk_ok(lean_box(0));
}

/* Open an existing file with exactly this access and sharing, and return its handle. Windows only. */
LEAN_EXPORT lean_obj_res lean_beam_test_hold_file(
    b_lean_obj_arg path, uint32_t access, uint32_t sharing, lean_obj_arg world) {
  (void)world;
  if (!valid_path(path)) return path_error(EINVAL, path);
#if defined(_WIN32)
  WCHAR *wide = wide_path(path);
  HANDLE handle = wide
    ? CreateFileW(wide, access, sharing, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL)
    : INVALID_HANDLE_VALUE;
  DWORD error = handle == INVALID_HANDLE_VALUE ? GetLastError() : ERROR_SUCCESS;
  free(wide);
  if (error != ERROR_SUCCESS) return windows_error(error, "cannot hold the fixture file open");
  return lean_io_result_mk_ok(lean_box_usize((size_t)handle));
#else
  (void)access;
  (void)sharing;
  return path_error(ENOSYS, path);
#endif
}

/* Close a handle `lean_beam_test_hold_file` returned. Windows only. */
LEAN_EXPORT lean_obj_res lean_beam_test_release_file(size_t handle, lean_obj_arg world) {
  (void)world;
#if defined(_WIN32)
  if (!CloseHandle((HANDLE)handle)) return windows_error(GetLastError(), "cannot close the held fixture file");
  return lean_io_result_mk_ok(lean_box(0));
#else
  (void)handle;
  return lean_io_result_mk_error(lean_decode_io_error(ENOSYS, NULL));
#endif
}

/* A FIFO. POSIX only: Windows has no named pipe in the filesystem namespace. */
LEAN_EXPORT lean_obj_res lean_beam_test_fifo(b_lean_obj_arg path, lean_obj_arg world) {
  (void)world;
  if (!valid_path(path)) return path_error(EINVAL, path);
#if defined(_WIN32)
  return path_error(ENOSYS, path);
#else
  if (mkfifo(lean_string_cstr(path), 0600) != 0) return path_error(errno, path);
  return lean_io_result_mk_ok(lean_box(0));
#endif
}

/* Permission bits of `path`, following links. POSIX only: Windows has ACLs, not modes. */
LEAN_EXPORT lean_obj_res lean_beam_test_mode_bits(b_lean_obj_arg path, lean_obj_arg world) {
  (void)world;
  if (!valid_path(path)) return path_error(EINVAL, path);
#if defined(_WIN32)
  return path_error(ENOSYS, path);
#else
  struct stat status;
  if (stat(lean_string_cstr(path), &status) != 0) return path_error(errno, path);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)(status.st_mode & 07777)));
#endif
}

/* Whether a process `pid` exists (`kill(pid, 0)`); a permission refusal means it does. POSIX only. */
LEAN_EXPORT lean_obj_res lean_beam_test_process_exists(uint32_t pid, lean_obj_arg world) {
  (void)world;
#if defined(_WIN32)
  (void)pid;
  return lean_io_result_mk_error(lean_decode_io_error(ENOSYS, NULL));
#else
  if (kill((pid_t)pid, 0) == 0 || errno == EPERM) return lean_io_result_mk_ok(lean_box(1));
  if (errno == ESRCH) return lean_io_result_mk_ok(lean_box(0));
  return lean_io_result_mk_error(lean_decode_io_error(errno, NULL));
#endif
}

/* Send this process signal `number` (`SIGINT`, `SIGTERM`, ...). POSIX only. */
LEAN_EXPORT lean_obj_res lean_beam_test_raise_signal(uint32_t number, lean_obj_arg world) {
  (void)world;
#if defined(_WIN32)
  (void)number;
  return lean_io_result_mk_error(lean_decode_io_error(ENOSYS, NULL));
#else
  if (kill(getpid(), (int)number) != 0) return lean_io_result_mk_error(lean_decode_io_error(errno, NULL));
  return lean_io_result_mk_ok(lean_box(0));
#endif
}

/* The non-following identity of `path` as "dev:ino:mode:uid:gid", for snapshots that must notice
any change of identity, type, permissions or ownership. POSIX only. */
LEAN_EXPORT lean_obj_res lean_beam_test_lstat_identity(b_lean_obj_arg path, lean_obj_arg world) {
  (void)world;
  if (!valid_path(path)) return path_error(EINVAL, path);
#if defined(_WIN32)
  return path_error(ENOSYS, path);
#else
  struct stat status;
  if (lstat(lean_string_cstr(path), &status) != 0) return path_error(errno, path);
  char text[160];
  snprintf(text, sizeof(text), "%llu:%llu:%u:%u:%u", (unsigned long long)status.st_dev,
    (unsigned long long)status.st_ino, (unsigned)status.st_mode, (unsigned)status.st_uid,
    (unsigned)status.st_gid);
  return lean_io_result_mk_ok(lean_mk_string(text));
#endif
}

/* This process's effective user ID. POSIX only. */
LEAN_EXPORT lean_obj_res lean_beam_test_effective_uid(lean_obj_arg world) {
  (void)world;
#if defined(_WIN32)
  return lean_io_result_mk_error(lean_decode_io_error(ENOSYS, NULL));
#else
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)geteuid()));
#endif
}
