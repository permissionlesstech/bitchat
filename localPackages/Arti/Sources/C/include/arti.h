#ifndef ARTI_H
#define ARTI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Start Arti with a SOCKS5 proxy.
 *
 * @param data_dir Path to data directory for Tor state (C string)
 * @param socks_port Port for SOCKS5 proxy (e.g., 39050)
 * @return 0 on success, negative on error:
 *         -1: already running or prior runtime is still reaping (arti_is_running() == 2)
 *         -2: invalid data_dir
 *         -3: runtime initialization failed
 *         -4: bootstrap failed
 */
int32_t arti_start(const char *data_dir, uint16_t socks_port);

/**
 * Start Arti with an authenticated SOCKS5 proxy.
 *
 * @param data_dir Path to data directory for Tor state (C string)
 * @param socks_port Requested port for SOCKS5 proxy (0 for ephemeral loopback port)
 * @param auth_secret Non-empty per-run RFC 1929 SOCKS5 password prefix/secret (C string)
 * @return 0 on success, negative on error:
 *         -1: already running
 *         -2: invalid data_dir or auth_secret
 *         -3: runtime initialization failed
 */
int32_t arti_start_authenticated(const char *data_dir, uint16_t socks_port, const char *auth_secret);

/**
 * Stop Arti gracefully.
 *
 * @return 0 when fully stopped and all runtime threads/locks/FDs have exited,
 *         1 when shutdown was initiated (or is already in progress) and
 *           background runtime reaping is still unwinding (arti_is_running() == 2),
 *        -1 if not running and no runtime reap is in flight
 */
int32_t arti_stop(void);

/**
 * Check if Arti is currently running or still reaping a prior runtime.
 *
 * @return 1 if actively running,
 *         2 if stopping (background runtime reaper still unwinding),
 *         0 if stopped
 */
int32_t arti_is_running(void);

/**
 * Get the current bootstrap progress (0-100).
 *
 * @return Progress percentage
 */
int32_t arti_bootstrap_progress(void);

/**
 * Get the current bootstrap summary string.
 *
 * @param buf Buffer to write the summary into
 * @param len Length of the buffer
 * @return Number of bytes written (excluding null terminator), -1 if buf is null or len <= 0
 */
int32_t arti_bootstrap_summary(char *buf, int32_t len);

/**
 * Get the currently bound loopback SOCKS5 port.
 *
 * @return Bound port (1-65535), or 0 if not bound
 */
int32_t arti_bound_port(void);

/**
 * Signal Arti to go dormant (reduce resource usage).
 *
 * @return 0 on success, -1 if not running
 */
int32_t arti_go_dormant(void);

/**
 * Signal Arti to wake from dormant mode.
 *
 * @return 0 on success, -1 if not running
 */
int32_t arti_wake(void);

#ifdef __cplusplus
}
#endif

#endif /* ARTI_H */
