/*
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
*/

/* The operations `beam-test-peer` needs that Lean's runtime does not expose: ignoring SIGTERM,
closing its own standard streams, closing a TCP connection with a reset, and taking its descendants
down with it on Windows. Linked into the peer only. */

#include <lean/lean.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#if defined(_WIN32)
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h> /* after winsock2.h; declares the Job Object APIs */
#include <io.h>
typedef SOCKET peer_socket;
#define PEER_INVALID INVALID_SOCKET
#define peer_close closesocket
static int peer_error(void) { return WSAGetLastError(); }
#else
#include <arpa/inet.h>
#include <netinet/in.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
typedef int peer_socket;
#define PEER_INVALID (-1)
#define peer_close close
static int peer_error(void) { return errno; }
#endif

static lean_obj_res fail(const char *what, int error) {
  char message[256];
  snprintf(message, sizeof(message), "beam-test-peer: %s failed (%d)", what, error);
  return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(message)));
}

static lean_obj_res ok_unit(void) { return lean_io_result_mk_ok(lean_box(0)); }

LEAN_EXPORT lean_obj_res lean_beam_peer_ignore_sigterm(lean_obj_arg world) {
  (void)world;
#if !defined(_WIN32)
  if (signal(SIGTERM, SIG_IGN) == SIG_ERR) return fail("signal(SIGTERM, SIG_IGN)", errno);
#endif
  return ok_unit();
}

/* On Windows, put the peer in a kill-on-close Job Object, which every child it starts afterwards
joins: when the peer ends, however it ends, the system closes the job's only handle and its
descendants end too. POSIX has no such need: a stand-in `exec`s instead. */
LEAN_EXPORT lean_obj_res lean_beam_peer_hold_descendants(lean_obj_arg world) {
  (void)world;
#if defined(_WIN32)
  HANDLE job = CreateJobObjectW(NULL, NULL);
  if (!job) return fail("CreateJobObjectW", (int)GetLastError());
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
  limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
  if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits)) ||
      !AssignProcessToJobObject(job, GetCurrentProcess())) {
    int error = (int)GetLastError();
    CloseHandle(job);
    return fail("holding descendants in a job", error);
  }
  /* The handle stays open for the peer's life on purpose. */
#endif
  return ok_unit();
}

/* Close file descriptors 1 and 2, so a reader sees EOF while the peer lives on. */
LEAN_EXPORT lean_obj_res lean_beam_peer_close_stdio(lean_obj_arg world) {
  (void)world;
  fflush(stdout);
  fflush(stderr);
#if defined(_WIN32)
  _close(1);
  _close(2);
#else
  close(1);
  close(2);
#endif
  return ok_unit();
}

static int startup(void) {
#if defined(_WIN32)
  WSADATA data;
  return WSAStartup(MAKEWORD(2, 2), &data);
#else
  return 0;
#endif
}

static int reset_close(peer_socket s) {
  struct linger linger = {1, 0};
  int status = setsockopt(s, SOL_SOCKET, SO_LINGER, (const char *)&linger, sizeof(linger));
  peer_close(s);
  return status;
}

/* Listen on an ephemeral 127.0.0.1 port, print it, and accept one connection within
`timeout_ms`. Returns the accepted socket for `lean_beam_peer_tcp_reset`. */
LEAN_EXPORT lean_obj_res lean_beam_peer_tcp_accept(uint32_t timeout_ms, lean_obj_arg world) {
  (void)world;
  int error = startup();
  if (error) return fail("socket startup", error);
  peer_socket server = socket(AF_INET, SOCK_STREAM, 0);
  if (server == PEER_INVALID) return fail("socket", peer_error());
  struct sockaddr_in address;
  memset(&address, 0, sizeof(address));
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  socklen_t size = sizeof(address);
  if (bind(server, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(server, 1) != 0 ||
      getsockname(server, (struct sockaddr *)&address, &size) != 0) {
    error = peer_error();
    peer_close(server);
    return fail("listen", error);
  }
  printf("%u\n", (unsigned)ntohs(address.sin_port));
  fflush(stdout);
  fd_set ready;
  FD_ZERO(&ready);
  FD_SET(server, &ready);
  struct timeval timeout = {(long)(timeout_ms / 1000), (long)(timeout_ms % 1000) * 1000};
  int selected = select((int)server + 1, &ready, NULL, NULL, &timeout);
  if (selected <= 0) {
    error = selected == 0 ? ETIMEDOUT : peer_error();
    peer_close(server);
    return fail("accept", error);
  }
  peer_socket client = accept(server, NULL, NULL);
  error = client == PEER_INVALID ? peer_error() : 0;
  peer_close(server);
  if (error) return fail("accept", error);
  return lean_io_result_mk_ok(lean_box_uint64((uint64_t)client));
}

/* Close a socket from `lean_beam_peer_tcp_accept` with a reset (`SO_LINGER` zero). */
LEAN_EXPORT lean_obj_res lean_beam_peer_tcp_reset(uint64_t client, lean_obj_arg world) {
  (void)world;
  if (reset_close((peer_socket)client) != 0) return fail("SO_LINGER", peer_error());
  return ok_unit();
}

/* Connect to 127.0.0.1:`port`, send `payload`, and close with a reset. */
LEAN_EXPORT lean_obj_res lean_beam_peer_tcp_send_reset(
    uint16_t port, b_lean_obj_arg payload, lean_obj_arg world) {
  (void)world;
  int error = startup();
  if (error) return fail("socket startup", error);
  peer_socket s = socket(AF_INET, SOCK_STREAM, 0);
  if (s == PEER_INVALID) return fail("socket", peer_error());
  struct sockaddr_in address;
  memset(&address, 0, sizeof(address));
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = htons(port);
  if (connect(s, (struct sockaddr *)&address, sizeof(address)) != 0) {
    error = peer_error();
    peer_close(s);
    return fail("connect", error);
  }
  const char *bytes = (const char *)lean_sarray_cptr(payload);
  size_t remaining = lean_sarray_size(payload);
  while (remaining > 0) {
    int sent = (int)send(s, bytes, (int)remaining, 0);
    if (sent <= 0) {
      error = peer_error();
      peer_close(s);
      return fail("send", error);
    }
    bytes += sent;
    remaining -= (size_t)sent;
  }
  if (reset_close(s) != 0) return fail("SO_LINGER", peer_error());
  return ok_unit();
}
