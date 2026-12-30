#ifndef ARTI_H
#define ARTI_H

#include <stdint.h>
#include <stdbool.h>

/**
 * Start Arti with a SOCKS5 proxy.
 *
 * # Arguments
 * * `data_dir` - Path to data directory for Tor state (C string)
 * * `socks_port` - Port for SOCKS5 proxy (e.g., 39050, or 0 for an ephemeral loopback port)
 *
 * # Returns
 * * 0 on success
 * * -1 if already running
 * * -2 if data_dir is invalid
 * * -3 if runtime initialization failed
 * * -4 if bootstrap failed
 */
int arti_start(const char *data_dir, uint16_t socks_port);

/**
 * Start Arti with an authenticated SOCKS5 proxy.
 *
 * Requires RFC 1929 username/password authentication on every SOCKS5
 * connection and rejects unauthenticated (`AUTH_NONE`) clients. Callers
 * pass passwords of the form `<auth_secret>` or `<auth_secret>:<nonce>` to
 * combine per-process authentication with per-context circuit isolation.
 *
 * # Arguments
 * * `data_dir` - Path to data directory for Tor state (C string)
 * * `socks_port` - Requested port for SOCKS5 proxy (0 for an ephemeral loopback port)
 * * `auth_secret` - Non-empty per-run SOCKS5 authentication secret (1..=255 bytes, C string)
 *
 * # Returns
 * * 0 on success
 * * -1 if already running
 * * -2 if data_dir or auth_secret is invalid
 * * -3 if runtime initialization failed
 */
int arti_start_authenticated(const char *data_dir, uint16_t socks_port, const char *auth_secret);

/**
 * Stop Arti gracefully.
 *
 * Signals the active Arti task to shut down, waits (bounded by
 * `STOP_WAIT_TIMEOUT`) for it to abort active SOCKS tasks and unwind, and
 * shuts down the per-run Tokio runtime (bounded by `RUNTIME_SHUTDOWN_TIMEOUT`)
 * so `arti-client` background tasks release `state/state/state.lock`,
 * `cache/dir.lock`, and open FDs.
 *
 * # Returns
 * * 0 when fully stopped and all runtime threads/locks/FDs have exited
 * * 1 when shutdown was initiated (or is already in progress) and background
 *     runtime reaping is still unwinding (`arti_is_running() == 2`)
 * * -1 if not running and no runtime reap is in flight
 */
int arti_stop(void);

/**
 * Check if Arti is currently running or still reaping a prior runtime.
 *
 * # Returns
 * * 1 if actively running
 * * 2 if stopping (background runtime reaper still unwinding)
 * * 0 if stopped
 */
int arti_is_running(void);

/**
 * Get the current bootstrap progress (0-100).
 */
int arti_bootstrap_progress(void);

/**
 * Get the currently bound loopback SOCKS5 port.
 *
 * # Returns
 * * Bound port in `1..=65535` once the SOCKS5 listener is bound
 * * 0 if not yet bound or stopped
 */
int arti_bound_port(void);

/**
 * Get the current bootstrap summary string.
 *
 * # Arguments
 * * `buf` - Buffer to write the summary into
 * * `len` - Length of the buffer
 *
 * # Returns
 * * Number of bytes written (not including null terminator)
 * * -1 if buffer is null or too small
 */
int arti_bootstrap_summary(char *buf, int len);

/**
 * Signal Arti to go dormant (reduce resource usage).
 *
 * Records dormancy intent even if called before `TorClient` finishes
 * initialization/bootstrap so dormancy is applied as soon as the client is
 * ready.
 *
 * # Returns
 * * 0 on success
 * * -1 if not running
 */
int arti_go_dormant(void);

/**
 * Signal Arti to wake from dormant mode.
 *
 * # Returns
 * * 0 on success
 * * -1 if not running
 */
int arti_wake(void);

#endif  /* ARTI_H */
