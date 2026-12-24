//! arti-bitchat: Minimal FFI wrapper around arti-client for BitChat
//!
//! Provides a C-compatible interface for embedding Arti (Rust Tor) in iOS/macOS apps.
//! Exposes a SOCKS5 proxy on localhost that Swift code can route traffic through.

use std::collections::VecDeque;
use std::ffi::{c_char, c_int, CStr};
use std::net::SocketAddr;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU16, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use arti_client::{HasKind, TorClient};
use once_cell::sync::OnceCell;
use tokio::net::TcpListener;
use tokio::runtime::Runtime;
use tokio::sync::oneshot;
use tokio::task::{AbortHandle, JoinSet};
use tor_rtcompat::PreferredRuntime;

mod socks;

const STOP_WAIT_TIMEOUT: Duration = Duration::from_secs(2);
const RUNTIME_SHUTDOWN_TIMEOUT: Duration = Duration::from_millis(500);
const LOCAL_RESOURCE_TIMEOUT: Duration = Duration::from_secs(5);
const BOOTSTRAP_POLL_INTERVAL: Duration = Duration::from_millis(250);
const ACCEPT_ERROR_BACKOFF: Duration = Duration::from_millis(50);
const MAX_CONCURRENT_SOCKS_TASKS: usize = 128;
/// Clients that have not sent the SOCKS password yet. Any local process can
/// open these, so they do not count toward `MAX_CONCURRENT_SOCKS_TASKS`, and a
/// new one replaces the oldest when the limit is reached.
const MAX_PENDING_HANDSHAKES: usize = 64;
const STOPPING_SUMMARY: &str = "Stopping (awaiting runtime teardown)...";

/// Synchronization barrier signaling that a spawned Arti run has fully unwound
/// (dropping its `TorClient` and `TcpListener`) before `arti_stop()` returns.
struct RunCompletion {
    done: Mutex<bool>,
    condvar: Condvar,
}

impl RunCompletion {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            done: Mutex::new(false),
            condvar: Condvar::new(),
        })
    }

    fn mark_done(&self) {
        if let Ok(mut done) = self.done.lock() {
            *done = true;
            self.condvar.notify_all();
        }
    }

    fn wait_timeout(&self, timeout: Duration) -> bool {
        let Ok(guard) = self.done.lock() else {
            return false;
        };
        if *guard {
            return true;
        }
        let Ok((done, _)) = self
            .condvar
            .wait_timeout_while(guard, timeout, |completed| !*completed)
        else {
            return false;
        };
        *done
    }
}

struct RunCompletionGuard(Arc<RunCompletion>);

impl Drop for RunCompletionGuard {
    fn drop(&mut self) {
        self.0.mark_done();
    }
}

/// Global state for the Arti instance
struct ArtiState {
    /// Per-run Tokio runtime. Shut down on `arti_stop()` (or before the next
    /// `arti_start()` after an early exit) so background tasks spawned by
    /// `arti-client` (`CircMgr`, `DirMgr`, `GuardMgr`, `HsClientConnector`) are
    /// torn down and release `state/state/state.lock`, `cache/dir.lock`, and
    /// open file descriptors immediately.
    runtime: Option<Runtime>,
    /// Completion barrier for a per-run Tokio runtime currently being dropped
    /// on a background reaper thread after exceeding `RUNTIME_SHUTDOWN_TIMEOUT`.
    pending_reap: Option<Arc<RunCompletion>>,
    /// Shutdown signal sender
    shutdown_tx: Option<oneshot::Sender<()>>,
    /// Completion barrier for the currently running Arti task
    completion: Option<Arc<RunCompletion>>,
    /// TorClient handle for status queries
    client: Option<Arc<TorClient<PreferredRuntime>>>,
}

static ARTI_STATE: OnceCell<Mutex<ArtiState>> = OnceCell::new();
/// Serializes `arti_start()` and `arti_stop()` lifecycle transitions so a
/// concurrent stop (e.g. panic wipe) cannot lose a stop signal during startup,
/// return `-1` before an active stop finishes releasing locks/FDs, or race a
/// stale-runtime shutdown against a fresh `arti_start()`.
/// Lock order is strictly `LIFECYCLE_LOCK -> ARTI_STATE`; spawned Tokio tasks,
/// reaper threads, and status queries never acquire `LIFECYCLE_LOCK`.
static LIFECYCLE_LOCK: Mutex<()> = Mutex::new(());
static BOOTSTRAP_PROGRESS: AtomicI32 = AtomicI32::new(0);
static BOUND_SOCKS_PORT: AtomicU16 = AtomicU16::new(0);
static IS_RUNNING: AtomicBool = AtomicBool::new(false);
static IS_REAPING: AtomicBool = AtomicBool::new(false);
static DESIRED_DORMANT: AtomicBool = AtomicBool::new(false);
static RUN_GENERATION: AtomicU64 = AtomicU64::new(0);
static BOOTSTRAP_SUMMARY: Mutex<String> = Mutex::new(String::new());

/// Initialize the global state container if needed.
fn get_state() -> &'static Mutex<ArtiState> {
    ARTI_STATE.get_or_init(|| {
        Mutex::new(ArtiState {
            runtime: None,
            pending_reap: None,
            shutdown_tx: None,
            completion: None,
            client: None,
        })
    })
}

struct ReaperGuard(Arc<RunCompletion>);

impl Drop for ReaperGuard {
    fn drop(&mut self) {
        if let Some(state) = ARTI_STATE.get() {
            let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
            if guard
                .pending_reap
                .as_ref()
                .is_some_and(|pending| Arc::ptr_eq(pending, &self.0))
            {
                guard.pending_reap = None;
                IS_REAPING.store(false, Ordering::SeqCst);
            }
        }
        if !IS_RUNNING.load(Ordering::SeqCst) {
            BOUND_SOCKS_PORT.store(0, Ordering::SeqCst);
            clear_stopping_summary();
        }
        self.0.mark_done();
    }
}

/// Drops a per-run Tokio runtime on a dedicated reaper thread so it is never
/// leaked via `Runtime::shutdown_timeout`, while bounding the caller's wait
/// to `RUNTIME_SHUTDOWN_TIMEOUT`. While the drop is still in flight,
/// `IS_REAPING` stays true so `arti_is_running()` reports `2` (stopping) and
/// `arti_start()` rejects restarts until every worker/blocking thread has
/// actually exited and released locks and file descriptors.
fn reap_runtime(runtime: Runtime) -> bool {
    let reap_done = RunCompletion::new();
    let state = get_state();
    {
        let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
        guard.pending_reap = Some(reap_done.clone());
        IS_REAPING.store(true, Ordering::SeqCst);
    }

    let rt_slot = Arc::new(Mutex::new(Some(runtime)));
    let rt_for_thread = rt_slot.clone();
    let reap_done_for_thread = reap_done.clone();
    match std::thread::Builder::new()
        .name("arti-reaper".to_string())
        .spawn(move || {
            let _guard = ReaperGuard(reap_done_for_thread);
            let rt = rt_for_thread
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .take();
            drop(rt);
        }) {
        Ok(_) => reap_done.wait_timeout(RUNTIME_SHUTDOWN_TIMEOUT),
        Err(_) => {
            // Arm `ReaperGuard` before dropping `runtime` synchronously on this
            // thread so `pending_reap` and `IS_REAPING` always clear even if
            // `drop(rt)` unwinds in test builds.
            let _guard = ReaperGuard(reap_done);
            let rt = rt_slot.lock().unwrap_or_else(|e| e.into_inner()).take();
            drop(rt);
            true
        }
    }
}

/// Start Arti with a SOCKS5 proxy.
///
/// # Arguments
/// * `data_dir` - Path to data directory for Tor state (C string)
/// * `socks_port` - Port for SOCKS5 proxy (e.g., 39050, or 0 for an ephemeral loopback port)
///
/// # Returns
/// * 0 on success
/// * -1 if already running
/// * -2 if data_dir is invalid
/// * -3 if runtime initialization failed
/// * -4 if bootstrap failed
#[no_mangle]
pub extern "C" fn arti_start(data_dir: *const c_char, socks_port: u16) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        let data_path = match parse_data_dir(data_dir) {
            Some(path) => path,
            None => return -2,
        };
        start_arti_impl(data_path, socks_port, None)
    }))
    .unwrap_or(-1)
}

/// Start Arti with an authenticated SOCKS5 proxy.
///
/// Requires RFC 1929 username/password authentication on every SOCKS5
/// connection and rejects unauthenticated (`AUTH_NONE`) clients. Callers
/// pass passwords of the form `<auth_secret>` or `<auth_secret>:<nonce>` to
/// combine per-process authentication with per-context circuit isolation.
///
/// # Arguments
/// * `data_dir` - Path to data directory for Tor state (C string)
/// * `socks_port` - Requested port for SOCKS5 proxy (0 for an ephemeral loopback port)
/// * `auth_secret` - Non-empty per-run SOCKS5 authentication secret (1..=255 bytes, C string)
///
/// # Returns
/// * 0 on success
/// * -1 if already running
/// * -2 if data_dir or auth_secret is invalid
/// * -3 if runtime initialization failed
#[no_mangle]
pub extern "C" fn arti_start_authenticated(
    data_dir: *const c_char,
    socks_port: u16,
    auth_secret: *const c_char,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        let data_path = match parse_data_dir(data_dir) {
            Some(path) => path,
            None => return -2,
        };
        let secret = match parse_auth_secret(auth_secret) {
            Some(secret) => secret,
            None => return -2,
        };
        start_arti_impl(data_path, socks_port, Some(Arc::new(secret)))
    }))
    .unwrap_or(-1)
}

fn parse_data_dir(data_dir: *const c_char) -> Option<PathBuf> {
    if data_dir.is_null() {
        return None;
    }
    match unsafe { CStr::from_ptr(data_dir) }.to_str() {
        Ok(s) if !s.is_empty() => Some(PathBuf::from(s)),
        _ => None,
    }
}

fn parse_auth_secret(auth_secret: *const c_char) -> Option<socks::AuthSecret> {
    if auth_secret.is_null() {
        return None;
    }
    let bytes = unsafe { CStr::from_ptr(auth_secret) }.to_bytes();
    if bytes.is_empty() || bytes.len() > 255 {
        return None;
    }
    Some(socks::AuthSecret::new(bytes.to_vec()))
}

fn start_arti_impl(
    data_path: PathBuf,
    socks_port: u16,
    expected_auth_secret: Option<Arc<socks::AuthSecret>>,
) -> c_int {
    // Serialize start/stop transitions so concurrent callers cannot race
    // startup setup, active teardown, or stale-runtime reaping.
    let _lifecycle = LIFECYCLE_LOCK.lock().unwrap_or_else(|e| e.into_inner());

    // Reject restarts while a previous runtime is still unwinding on its reaper
    // thread so a new instance cannot race lingering lock files or FDs.
    if IS_REAPING.load(Ordering::SeqCst) {
        return -1;
    }

    // Atomically claim the running slot to eliminate TOCTOU races between
    // concurrent callers and prevent a late store(true) from clobbering a
    // fast task exit.
    if IS_RUNNING
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return -1;
    }

    let state = get_state();

    // Shut down any leftover runtime from a prior run that exited early before
    // creating the fresh runtime for this run (never hold the mutex across
    // runtime teardown).
    let stale_runtime = {
        let mut guard = match state.lock() {
            Ok(g) => g,
            Err(_) => {
                IS_RUNNING.store(false, Ordering::SeqCst);
                return -3;
            }
        };
        guard.runtime.take()
    };
    if let Some(old_rt) = stale_runtime {
        if !reap_runtime(old_rt) {
            // Leave IS_REAPING true so callers observe the runtime as still
            // stopping (2) until the reaper thread finishes dropping `old_rt`.
            IS_RUNNING.store(false, Ordering::SeqCst);
            set_stopping_summary_if_reaping();
            return -1;
        }
    }

    let runtime = match Runtime::new() {
        Ok(rt) => rt,
        Err(_) => {
            IS_RUNNING.store(false, Ordering::SeqCst);
            return -3;
        }
    };

    let mut guard = match state.lock() {
        Ok(g) => g,
        Err(_) => {
            drop(runtime);
            IS_RUNNING.store(false, Ordering::SeqCst);
            return -3;
        }
    };

    // Fence this run with a monotonic generation so an exiting task from an
    // earlier start cannot clear IS_RUNNING or client state for a newer run.
    let generation = RUN_GENERATION.fetch_add(1, Ordering::SeqCst) + 1;

    // Create shutdown channel and completion barrier
    let (shutdown_tx, shutdown_rx) = oneshot::channel();
    let completion = RunCompletion::new();
    guard.shutdown_tx = Some(shutdown_tx);
    guard.completion = Some(completion.clone());
    guard.client = None;

    BOOTSTRAP_PROGRESS.store(0, Ordering::SeqCst);
    BOUND_SOCKS_PORT.store(0, Ordering::SeqCst);
    DESIRED_DORMANT.store(false, Ordering::SeqCst);
    update_summary("Starting...");

    // Spawn the main Arti task on this run's dedicated runtime.
    runtime.spawn(async move {
        // Declared first so Drop fires last, after `run_arti` unwinds, active
        // SOCKS tasks abort/drain, and `TorClient` / `TcpListener` are dropped.
        let _completion_guard = RunCompletionGuard(completion);

        match run_arti(
            data_path,
            socks_port,
            expected_auth_secret,
            shutdown_rx,
            generation,
        )
        .await
        {
            Ok(_) => {
                tracing::info!("Arti shutdown cleanly");
            }
            Err(e) => {
                tracing::error!("Arti error: {}", e);
                if RUN_GENERATION.load(Ordering::SeqCst) == generation {
                    update_summary(&e);
                }
            }
        }

        if RUN_GENERATION.load(Ordering::SeqCst) == generation {
            if let Some(state) = ARTI_STATE.get() {
                if let Ok(mut guard) = state.lock() {
                    if RUN_GENERATION.load(Ordering::SeqCst) == generation {
                        guard.client = None;
                        guard.shutdown_tx = None;
                        guard.completion = None;
                        BOOTSTRAP_PROGRESS.store(0, Ordering::SeqCst);
                        BOUND_SOCKS_PORT.store(0, Ordering::SeqCst);
                        DESIRED_DORMANT.store(false, Ordering::SeqCst);
                        IS_RUNNING.store(false, Ordering::SeqCst);
                    }
                }
            } else {
                BOOTSTRAP_PROGRESS.store(0, Ordering::SeqCst);
                BOUND_SOCKS_PORT.store(0, Ordering::SeqCst);
                DESIRED_DORMANT.store(false, Ordering::SeqCst);
                IS_RUNNING.store(false, Ordering::SeqCst);
            }
        }
    });
    guard.runtime = Some(runtime);

    0
}

/// Stop Arti gracefully.
///
/// Signals the active Arti task to shut down, waits (bounded by
/// `STOP_WAIT_TIMEOUT`) for it to abort active SOCKS tasks and unwind, and
/// shuts down the per-run Tokio runtime (bounded by `RUNTIME_SHUTDOWN_TIMEOUT`)
/// so `arti-client` background tasks release `state/state/state.lock`,
/// `cache/dir.lock`, and open FDs.
///
/// # Returns
/// * 0 when fully stopped and all runtime threads/locks/FDs have exited
/// * 1 when shutdown was initiated (or is already in progress) and background
///     runtime reaping is still unwinding (`arti_is_running() == 2`)
/// * -1 if not running and no runtime reap is in flight
#[no_mangle]
pub extern "C" fn arti_stop() -> c_int {
    catch_unwind(AssertUnwindSafe(arti_stop_impl)).unwrap_or(-1)
}

fn arti_stop_impl() -> c_int {
    let _lifecycle = LIFECYCLE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let state = match ARTI_STATE.get() {
        Some(s) => s,
        None => return -1,
    };

    let (active_stop, stale_runtime, pending_reap) = {
        let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());

        if let Some(tx) = guard.shutdown_tx.take() {
            let completion = guard.completion.take();
            let runtime = guard.runtime.take();

            // Advance generation before signaling shutdown so the exiting task
            // cannot race with a subsequent restart.
            RUN_GENERATION.fetch_add(1, Ordering::SeqCst);
            DESIRED_DORMANT.store(false, Ordering::SeqCst);

            // Drop our Arc<TorClient> handle before waiting for the task to unwind.
            guard.client = None;

            (Some((tx, completion, runtime)), None, None)
        } else {
            // Task already exited early (or was already stopped). Reap any
            // leftover per-run Tokio runtime or wait on an active reaper while
            // holding LIFECYCLE_LOCK so callers such as panic wipe never
            // observe `-1` while state/cache locks or open FDs remain live.
            let stale_runtime = guard.runtime.take();
            let pending_reap = guard.pending_reap.clone();
            (None, stale_runtime, pending_reap)
        }
    };

    let Some((shutdown_tx, completion, runtime)) = active_stop else {
        let mut reaped = true;
        if let Some(pending) = pending_reap {
            if !pending.wait_timeout(RUNTIME_SHUTDOWN_TIMEOUT) {
                reaped = false;
            }
        }
        if let Some(old_rt) = stale_runtime {
            if !reap_runtime(old_rt) {
                reaped = false;
            }
        }
        BOUND_SOCKS_PORT.store(0, Ordering::SeqCst);
        DESIRED_DORMANT.store(false, Ordering::SeqCst);
        if !reaped && IS_REAPING.load(Ordering::SeqCst) {
            set_stopping_summary_if_reaping();
            return 1;
        }
        return -1;
    };

    let _ = shutdown_tx.send(());

    if let Some(completion) = completion {
        let _ = completion.wait_timeout(STOP_WAIT_TIMEOUT);
    }

    BOOTSTRAP_PROGRESS.store(0, Ordering::SeqCst);
    BOUND_SOCKS_PORT.store(0, Ordering::SeqCst);
    DESIRED_DORMANT.store(false, Ordering::SeqCst);
    update_summary("");

    let reaped = match runtime {
        Some(rt) => reap_runtime(rt),
        None => true,
    };

    IS_RUNNING.store(false, Ordering::SeqCst);
    if !reaped && IS_REAPING.load(Ordering::SeqCst) {
        set_stopping_summary_if_reaping();
        return 1;
    }

    0
}

/// Check if Arti is currently running or still reaping a prior runtime.
///
/// # Returns
/// * 1 if actively running
/// * 2 if stopping (background runtime reaper still unwinding)
/// * 0 if stopped
#[no_mangle]
pub extern "C" fn arti_is_running() -> c_int {
    catch_unwind(|| {
        if IS_RUNNING.load(Ordering::SeqCst) {
            1
        } else if IS_REAPING.load(Ordering::SeqCst) {
            2
        } else {
            0
        }
    })
    .unwrap_or(0)
}

/// Get the current bootstrap progress (0-100).
#[no_mangle]
pub extern "C" fn arti_bootstrap_progress() -> c_int {
    catch_unwind(|| BOOTSTRAP_PROGRESS.load(Ordering::SeqCst)).unwrap_or(0)
}

/// Get the currently bound loopback SOCKS5 port.
///
/// # Returns
/// * Bound port in `1..=65535` once the SOCKS5 listener is bound
/// * 0 if not yet bound or stopped
#[no_mangle]
pub extern "C" fn arti_bound_port() -> c_int {
    catch_unwind(|| BOUND_SOCKS_PORT.load(Ordering::SeqCst) as c_int).unwrap_or(0)
}

fn truncate_utf8_len(s: &str, max_bytes: usize) -> usize {
    if s.len() <= max_bytes {
        return s.len();
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    end
}

/// Get the current bootstrap summary string.
///
/// # Arguments
/// * `buf` - Buffer to write the summary into
/// * `len` - Length of the buffer
///
/// # Returns
/// * Number of bytes written (not including null terminator)
/// * -1 if buffer is null or too small
#[no_mangle]
pub extern "C" fn arti_bootstrap_summary(buf: *mut c_char, len: c_int) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        if buf.is_null() || len <= 0 {
            return -1;
        }

        let summary = match BOOTSTRAP_SUMMARY.lock() {
            Ok(s) => s.clone(),
            Err(_) => return -1,
        };

        let copy_len = truncate_utf8_len(&summary, (len - 1) as usize);
        let bytes = summary.as_bytes();

        unsafe {
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), buf as *mut u8, copy_len);
            *buf.add(copy_len) = 0; // null terminator
        }

        copy_len as c_int
    }))
    .unwrap_or(-1)
}

/// Signal Arti to go dormant (reduce resource usage).
///
/// Records dormancy intent even if called before `TorClient` finishes
/// initialization/bootstrap so dormancy is applied as soon as the client is
/// ready.
///
/// # Returns
/// * 0 on success
/// * -1 if not running
#[no_mangle]
pub extern "C" fn arti_go_dormant() -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        if !IS_RUNNING.load(Ordering::SeqCst) {
            return -1;
        }
        if let Some(state) = ARTI_STATE.get() {
            if let Ok(guard) = state.lock() {
                if !IS_RUNNING.load(Ordering::SeqCst) {
                    return -1;
                }
                DESIRED_DORMANT.store(true, Ordering::SeqCst);
                if let Some(client) = &guard.client {
                    client.set_dormant(arti_client::DormantMode::Soft);
                }
            }
        }
        update_summary("Dormant");
        0
    }))
    .unwrap_or(-1)
}

/// Signal Arti to wake from dormant mode.
///
/// # Returns
/// * 0 on success
/// * -1 if not running
#[no_mangle]
pub extern "C" fn arti_wake() -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        if !IS_RUNNING.load(Ordering::SeqCst) {
            return -1;
        }
        if let Some(state) = ARTI_STATE.get() {
            if let Ok(guard) = state.lock() {
                if !IS_RUNNING.load(Ordering::SeqCst) {
                    return -1;
                }
                DESIRED_DORMANT.store(false, Ordering::SeqCst);
                if let Some(client) = &guard.client {
                    client.set_dormant(arti_client::DormantMode::Normal);
                }
            }
        }
        update_summary("Active");
        0
    }))
    .unwrap_or(-1)
}

fn update_summary(s: &str) {
    if let Ok(mut guard) = BOOTSTRAP_SUMMARY.lock() {
        guard.clear();
        guard.push_str(s);
    }
}

fn update_summary_unless_dormant(s: &str) {
    if let Ok(mut guard) = BOOTSTRAP_SUMMARY.lock() {
        if !DESIRED_DORMANT.load(Ordering::SeqCst) {
            guard.clear();
            guard.push_str(s);
        }
    }
}

fn set_stopping_summary_if_reaping() {
    let state = get_state();
    let guard = state.lock().unwrap_or_else(|e| e.into_inner());
    if guard.pending_reap.is_some() && !IS_RUNNING.load(Ordering::SeqCst) {
        update_summary(STOPPING_SUMMARY);
    }
}

fn clear_stopping_summary() {
    if let Ok(mut guard) = BOOTSTRAP_SUMMARY.lock() {
        if guard.as_str() == STOPPING_SUMMARY {
            guard.clear();
        }
    }
}

fn bootstrap_percent(frac: f32) -> i32 {
    if !frac.is_finite() {
        return 0;
    }
    // Keep 100 reserved exclusively for after the SOCKS5 listener is bound.
    (frac.clamp(0.0, 1.0) * 99.0).round() as i32
}

fn format_bootstrap_status(status: &arti_client::status::BootstrapStatus) -> String {
    if let Some(blockage) = status.blocked() {
        format!("Blocked: {}", blockage)
    } else {
        status.to_string()
    }
}

fn format_arti_error(err: &arti_client::Error) -> String {
    format!("Error [{:?}]: {}", err.kind(), err)
}

/// Bind the loopback SOCKS5 listener. When `requested_port == 0`, or when
/// binding `127.0.0.1:<requested_port>` fails with `AddrInUse` (e.g. a local
/// port squatter), bind an OS-assigned ephemeral loopback port (`127.0.0.1:0`).
async fn bind_socks_listener(requested_port: u16) -> std::io::Result<(TcpListener, SocketAddr)> {
    let requested_addr = SocketAddr::from(([127, 0, 0, 1], requested_port));
    let listener = match TcpListener::bind(requested_addr).await {
        Ok(listener) => listener,
        Err(err) if requested_port != 0 && err.kind() == std::io::ErrorKind::AddrInUse => {
            tracing::warn!(
                "SOCKS5 port {} already in use; falling back to ephemeral loopback port",
                requested_port
            );
            TcpListener::bind(SocketAddr::from(([127, 0, 0, 1], 0))).await?
        }
        Err(err) => return Err(err),
    };
    let bound_addr = listener.local_addr()?;
    Ok((listener, bound_addr))
}

/// Main async entry point for Arti
async fn run_arti(
    data_dir: PathBuf,
    requested_socks_port: u16,
    expected_auth_secret: Option<Arc<socks::AuthSecret>>,
    mut shutdown_rx: oneshot::Receiver<()>,
    generation: u64,
) -> Result<(), String> {
    // Ensure data directory exists
    std::fs::create_dir_all(&data_dir).map_err(|e| format!("Error [StorageIO]: {}", e))?;

    if RUN_GENERATION.load(Ordering::SeqCst) != generation {
        return Ok(());
    }
    update_summary_unless_dormant("Configuring...");

    // Build Arti configuration with custom directories and onion-service routing enabled
    let config = build_tor_config(&data_dir).map_err(|e| format!("Error [Config]: {}", e))?;

    if RUN_GENERATION.load(Ordering::SeqCst) != generation {
        return Ok(());
    }
    update_summary_unless_dormant("Initializing...");

    // Create the unbootstrapped client with a bounded local-resource timeout so
    // stale state lockfiles cannot hang startup indefinitely, while still
    // honoring arti_stop() immediately.
    let builder = TorClient::builder()
        .config(config)
        .local_resource_timeout(LOCAL_RESOURCE_TIMEOUT);
    let client = tokio::select! {
        res = builder.create_unbootstrapped_async() => res.map_err(|e| format_arti_error(&e))?,
        _ = &mut shutdown_rx => {
            tracing::info!("Shutdown signal received during client init");
            return Ok(());
        }
    };
    let client = Arc::new(client);

    // Store client reference for status queries only if this run is still active.
    // If `arti_go_dormant()` was invoked while client init was in flight, apply
    // soft dormancy immediately under the same state lock so there is no TOCTOU gap.
    if let Some(state) = ARTI_STATE.get() {
        if let Ok(mut guard) = state.lock() {
            if RUN_GENERATION.load(Ordering::SeqCst) != generation {
                return Ok(());
            }
            guard.client = Some(client.clone());
            if DESIRED_DORMANT.load(Ordering::SeqCst) {
                client.set_dormant(arti_client::DormantMode::Soft);
            }
        }
    }

    if RUN_GENERATION.load(Ordering::SeqCst) != generation {
        return Ok(());
    }
    update_summary_unless_dormant("Bootstrapping...");

    // Bootstrap while streaming real incremental progress/status and honoring
    // arti_stop() immediately. Scope `bootstrap_fut` so its borrow of `client`
    // ends as soon as bootstrap finishes.
    {
        let bootstrap_fut = client.bootstrap();
        tokio::pin!(bootstrap_fut);
        let mut status_interval = tokio::time::interval(BOOTSTRAP_POLL_INTERVAL);
        status_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

        loop {
            tokio::select! {
                res = &mut bootstrap_fut => {
                    res.map_err(|e| format_arti_error(&e))?;
                    break;
                }
                _ = status_interval.tick() => {
                    if RUN_GENERATION.load(Ordering::SeqCst) != generation {
                        return Ok(());
                    }
                    let status = client.bootstrap_status();
                    BOOTSTRAP_PROGRESS.store(bootstrap_percent(status.as_frac()), Ordering::SeqCst);
                    update_summary_unless_dormant(&format_bootstrap_status(&status));
                }
                _ = &mut shutdown_rx => {
                    tracing::info!("Shutdown signal received during bootstrap");
                    return Ok(());
                }
            }
        }
    }

    // Re-apply pending dormancy if requested before or during bootstrap.
    if let Some(state) = ARTI_STATE.get() {
        if let Ok(_guard) = state.lock() {
            if RUN_GENERATION.load(Ordering::SeqCst) != generation {
                return Ok(());
            }
            if DESIRED_DORMANT.load(Ordering::SeqCst) {
                client.set_dormant(arti_client::DormantMode::Soft);
            }
        }
    }

    // Bind SOCKS listener while still observing shutdown
    let (listener, bound_addr) = tokio::select! {
        res = bind_socks_listener(requested_socks_port) => {
            res.map_err(|e| format!("Error [SocksBind]: {}", e))?
        }
        _ = &mut shutdown_rx => {
            tracing::info!("Shutdown signal received before SOCKS bind");
            return Ok(());
        }
    };

    if RUN_GENERATION.load(Ordering::SeqCst) != generation {
        return Ok(());
    }

    // Publish the bound port BEFORE marking progress 100% so any observer that
    // sees readiness also observes the live non-zero `arti_bound_port()`.
    BOUND_SOCKS_PORT.store(bound_addr.port(), Ordering::SeqCst);
    BOOTSTRAP_PROGRESS.store(100, Ordering::SeqCst);
    update_summary_unless_dormant("Ready");
    let isolation = Arc::new(socks::IsolationRegistry::new());
    tracing::info!("SOCKS5 proxy listening on {}", bound_addr);

    // Accept connections until shutdown, then abort and drain active SOCKS
    // tasks before `RunCompletionGuard` releases `arti_stop()`.
    serve_socks_connections(
        listener,
        client,
        isolation,
        expected_auth_secret,
        shutdown_rx,
    )
    .await;

    if RUN_GENERATION.load(Ordering::SeqCst) == generation {
        BOUND_SOCKS_PORT.store(0, Ordering::SeqCst);
        update_summary("Shutting down...");
    }
    Ok(())
}

async fn serve_socks_connections(
    listener: TcpListener,
    client: Arc<TorClient<PreferredRuntime>>,
    isolation: Arc<socks::IsolationRegistry>,
    expected_auth_secret: Option<Arc<socks::AuthSecret>>,
    mut shutdown_rx: oneshot::Receiver<()>,
) {
    let mut handshakes = JoinSet::new();
    let mut pending_handshakes: VecDeque<AbortHandle> = VecDeque::new();
    let mut socks_tasks = JoinSet::new();

    loop {
        let has_free_slot = socks_tasks.len() < MAX_CONCURRENT_SOCKS_TASKS;
        tokio::select! {
            // Finished and replaced handshakes stay in the set until they are
            // joined, so cap the set too, or fast reconnects could grow it.
            accept_result = listener.accept(),
                if has_free_slot && handshakes.len() < 2 * MAX_PENDING_HANDSHAKES => {
                match accept_result {
                    Ok((stream, peer_addr)) => {
                        pending_handshakes.retain(|handshake| !handshake.is_finished());
                        if pending_handshakes.len() >= MAX_PENDING_HANDSHAKES {
                            if let Some(oldest) = pending_handshakes.pop_front() {
                                oldest.abort();
                            }
                        }
                        pending_handshakes.push_back(handshakes.spawn(
                            socks::authenticate_socks_client(
                                stream,
                                peer_addr,
                                expected_auth_secret.clone(),
                            ),
                        ));
                    }
                    Err(_) => {
                        // Back off briefly on transient accept errors (such as
                        // EMFILE/ENFILE) so the loop cannot spin CPU while still
                        // honoring shutdown immediately.
                        tokio::select! {
                            _ = tokio::time::sleep(ACCEPT_ERROR_BACKOFF) => {}
                            _ = &mut shutdown_rx => break,
                        }
                    }
                }
            }
            Some(handshake) = handshakes.join_next(), if has_free_slot => {
                match handshake {
                    Ok(Ok(socks_client)) => {
                        let task_client = client.clone();
                        let task_isolation = isolation.clone();
                        socks_tasks.spawn(async move {
                            if let Err(e) =
                                socks::relay_socks_client(socks_client, task_client, task_isolation)
                                    .await
                            {
                                tracing::debug!("SOCKS relay error: {}", e);
                            }
                        });
                    }
                    Ok(Err(e)) => tracing::debug!("SOCKS handshake error: {}", e),
                    Err(_) => {} // Replaced by a newer handshake.
                }
            }
            Some(_) = socks_tasks.join_next(), if !socks_tasks.is_empty() => {}
            _ = &mut shutdown_rx => {
                break;
            }
        }
    }

    // Stop accepting immediately, drop our own `Arc<TorClient>`, and abort all
    // active SOCKS tasks at their current `.await` point.
    drop(listener);
    drop(client);
    drop(isolation);
    drop(expected_auth_secret);
    handshakes.abort_all();
    while handshakes.join_next().await.is_some() {}
    socks_tasks.abort_all();
    while socks_tasks.join_next().await.is_some() {}
}

fn build_tor_config(
    data_dir: &std::path::Path,
) -> Result<arti_client::TorClientConfig, arti_client::config::ConfigBuildError> {
    use arti_client::config::TorClientConfigBuilder;

    let cache_dir = data_dir.join("cache");
    let state_dir = data_dir.join("state");

    let mut builder = TorClientConfigBuilder::from_directories(state_dir, cache_dir);
    builder.address_filter().allow_onion_addrs(true);
    builder.build()
}

#[cfg(test)]
mod tests {
    use super::*;
    use arti_client::IntoTorAddr;
    use std::ffi::CString;
    #[cfg(unix)]
    use tokio::net::TcpStream;

    fn make_temp_arti_dir(label: &str) -> (PathBuf, CString, PathBuf, PathBuf) {
        let dir = std::env::temp_dir().join(format!(
            "arti-bitchat-{}-{}-{}",
            label,
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let c_path = CString::new(dir.to_str().unwrap()).unwrap();
        let state_lock = dir.join("state").join("state").join("state.lock");
        let cache_lock = dir.join("cache").join("dir.lock");
        (dir, c_path, state_lock, cache_lock)
    }

    #[cfg(unix)]
    fn wait_for_client_initialized() -> bool {
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while std::time::Instant::now() < deadline {
            let initialized = ARTI_STATE
                .get()
                .and_then(|s| s.lock().ok())
                .map(|g| g.client.is_some())
                .unwrap_or(false);
            if initialized {
                return true;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        false
    }

    #[test]
    fn tor_config_enables_onion_addresses() {
        let dir = std::env::temp_dir().join("arti-bitchat-onion-config-test");
        let config = build_tor_config(&dir).expect("TorClientConfig should build");
        let debug = format!("{config:?}");
        assert!(
            debug.contains("allow_onion_addrs: true"),
            "onion addresses must be allowed for custom .onion Nostr relays; got: {debug}"
        );
    }

    #[test]
    fn onion_v3_relay_address_parses_as_tor_addr() {
        // Synthetic valid-syntax v3 onion hostname (56 base32 chars).
        let addr = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.onion:443";
        assert!(addr.into_tor_addr().is_ok());
    }

    static FFI_TEST_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn arti_start_rejects_null_and_empty_data_dir_without_setting_running() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        assert_eq!(arti_start(std::ptr::null(), 39050), -2);
        let empty = CString::new("").unwrap();
        assert_eq!(arti_start(empty.as_ptr(), 39050), -2);
        assert_eq!(arti_is_running(), 0);
        assert_eq!(arti_stop(), -1);
    }

    #[test]
    fn arti_start_atomic_cas_and_stop_interrupts_bootstrap() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        let dir = std::env::temp_dir().join("arti-bitchat-lifecycle-test");
        let c_dir = CString::new(dir.to_string_lossy().as_ref()).unwrap();

        assert_eq!(arti_start(c_dir.as_ptr(), 0), 0);
        assert_eq!(arti_is_running(), 1);
        // Second concurrent start must be rejected atomically.
        assert_eq!(arti_start(c_dir.as_ptr(), 0), -1);

        // Stop must interrupt in-flight bootstrap cleanly and reset state.
        assert_eq!(arti_stop(), 0);
        assert_eq!(arti_is_running(), 0);
        assert_eq!(arti_stop(), -1);

        // Immediate restart after stop must succeed without racing the prior task.
        assert_eq!(arti_start(c_dir.as_ptr(), 0), 0);
        assert_eq!(arti_is_running(), 1);
        assert_eq!(arti_stop(), 0);
        assert_eq!(arti_is_running(), 0);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn arti_start_records_error_summary_when_data_dir_is_a_regular_file() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        let file_path = std::env::temp_dir().join("arti-bitchat-not-a-dir-test");
        std::fs::write(&file_path, b"block-dir-creation").unwrap();
        let c_path = CString::new(file_path.to_string_lossy().as_ref()).unwrap();

        assert_eq!(arti_start(c_path.as_ptr(), 0), 0);

        // Wait briefly for the spawned task to fail create_dir_all and clear IS_RUNNING.
        for _ in 0..50 {
            if arti_is_running() == 0 {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(arti_is_running(), 0);

        let mut buf = vec![0u8; 256];
        let written = arti_bootstrap_summary(buf.as_mut_ptr() as *mut c_char, buf.len() as c_int);
        assert!(written > 0, "expected error summary, got written={written}");
        let summary = std::str::from_utf8(&buf[..written as usize]).unwrap();
        assert!(
            summary.starts_with("Error [StorageIO]:"),
            "unexpected summary: {summary}"
        );

        // Calling arti_stop() after an early exit returns -1 and reaps the stale runtime.
        assert_eq!(arti_stop(), -1);
        assert!(ARTI_STATE.get().unwrap().lock().unwrap().runtime.is_none());

        let _ = std::fs::remove_file(&file_path);
    }

    #[test]
    fn bootstrap_percent_clamps_below_100_until_socks_bind() {
        assert_eq!(bootstrap_percent(0.0), 0);
        assert_eq!(bootstrap_percent(-0.5), 0);
        assert_eq!(bootstrap_percent(f32::NAN), 0);
        assert_eq!(bootstrap_percent(0.5), 50);
        assert_eq!(bootstrap_percent(1.0), 99);
        assert_eq!(bootstrap_percent(1.5), 99);
    }

    #[cfg(unix)]
    #[test]
    fn serve_socks_connections_aborts_active_connection_and_releases_locks_on_runtime_drop() {
        let (dir, _c_path, state_lock, cache_lock) = make_temp_arti_dir("socks-abort");

        let runtime = Runtime::new().unwrap();
        let (weak_client, tcp_client) = runtime.block_on(async {
            let config = build_tor_config(&dir).unwrap();
            let client = Arc::new(
                TorClient::builder()
                    .config(config)
                    .local_resource_timeout(Duration::from_millis(200))
                    .create_unbootstrapped_async()
                    .await
                    .expect("initial unbootstrapped TorClient should acquire state lock"),
            );
            let weak_client = Arc::downgrade(&client);
            let isolation = Arc::new(socks::IsolationRegistry::new());

            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            let (shutdown_tx, shutdown_rx) = oneshot::channel();
            let completion = RunCompletion::new();

            let completion_task = completion.clone();
            tokio::spawn(async move {
                let _guard = RunCompletionGuard(completion_task);
                serve_socks_connections(listener, client, isolation, None, shutdown_rx).await;
            });

            // Finish the method exchange and wait until the relay task, parked on
            // the CONNECT request, holds its own `Arc<TorClient>` clone.
            let mut tcp_client = TcpStream::connect(addr).await.unwrap();
            tokio::io::AsyncWriteExt::write_all(&mut tcp_client, &[0x05, 0x01, 0x00])
                .await
                .unwrap();
            let mut method_reply = [0u8; 2];
            tokio::io::AsyncReadExt::read_exact(&mut tcp_client, &mut method_reply)
                .await
                .unwrap();
            assert_eq!(method_reply, [0x05, 0x00]);
            tokio::time::timeout(Duration::from_secs(5), async {
                while weak_client.strong_count() < 2 {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            })
            .await
            .expect("relay task should hold a TorClient clone");
            assert!(
                !try_exclusive_flock(&state_lock),
                "active SOCKS task must keep FsStateMgr state.lock held"
            );
            assert!(
                !try_exclusive_flock(&cache_lock),
                "active SOCKS task must keep DirMgr dir.lock held"
            );

            // Shut down the SOCKS loop: `RunCompletion` must not resolve until the
            // active SOCKS task is aborted and drops its `Arc<TorClient>`.
            shutdown_tx.send(()).unwrap();
            let completed = tokio::task::spawn_blocking(move || {
                completion.wait_timeout(Duration::from_secs(2))
            })
            .await
            .unwrap();
            assert!(completed);
            assert!(
                weak_client.upgrade().is_none(),
                "Arc<TorClient> leaked past RunCompletionGuard"
            );
            (weak_client, tcp_client)
        });

        // Dropping the per-run runtime tears down Arti's background tasks and
        // immediately releases both exclusive lock files.
        drop(runtime);
        assert!(weak_client.upgrade().is_none());
        assert!(
            try_exclusive_flock(&state_lock),
            "FsStateMgr state.lock must be released after runtime drop"
        );
        assert!(
            try_exclusive_flock(&cache_lock),
            "DirMgr dir.lock must be released after runtime drop"
        );

        // Immediate restart on a fresh per-run runtime must succeed AND acquire
        // read-write ownership of both locks.
        let restart_rt = Runtime::new().unwrap();
        restart_rt.block_on(async {
            let restart_config = build_tor_config(&dir).unwrap();
            let restarted = TorClient::builder()
                .config(restart_config)
                .local_resource_timeout(Duration::from_millis(200))
                .create_unbootstrapped_async()
                .await;
            assert!(
                restarted.is_ok(),
                "restarting after teardown must succeed: {:?}",
                restarted.err()
            );
            assert!(
                !try_exclusive_flock(&state_lock),
                "restarted TorClient must acquire FsStateMgr state.lock"
            );
            assert!(
                !try_exclusive_flock(&cache_lock),
                "restarted TorClient must acquire DirMgr dir.lock"
            );
            drop(restarted);
        });
        drop(restart_rt);

        drop(tcp_client);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn arti_stop_releases_state_and_cache_locks_for_immediate_restart() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        let (dir, c_path, state_lock, cache_lock) = make_temp_arti_dir("ffi-lock-release");

        assert_eq!(arti_start(c_path.as_ptr(), 0), 0);
        assert!(
            wait_for_client_initialized(),
            "first arti_start must initialize TorClient and store it in ARTI_STATE"
        );
        assert!(
            state_lock.exists() && cache_lock.exists(),
            "first arti_start must create state.lock and dir.lock"
        );
        assert!(
            !try_exclusive_flock(&state_lock) && !try_exclusive_flock(&cache_lock),
            "first arti_start must hold exclusive state.lock and dir.lock"
        );
        assert_eq!(arti_stop(), 0);
        assert_eq!(arti_is_running(), 0);
        assert!(
            try_exclusive_flock(&state_lock),
            "arti_stop must release FsStateMgr state.lock before returning"
        );
        assert!(
            try_exclusive_flock(&cache_lock),
            "arti_stop must release DirMgr dir.lock before returning"
        );

        // Immediate restart must re-acquire both exclusive locks and release them on stop.
        assert_eq!(arti_start(c_path.as_ptr(), 0), 0);
        assert!(
            wait_for_client_initialized(),
            "restarted arti_start must initialize TorClient without lock contention"
        );
        assert!(
            !try_exclusive_flock(&state_lock) && !try_exclusive_flock(&cache_lock),
            "restarted arti_start must re-acquire read-write state.lock and dir.lock"
        );
        assert_eq!(arti_stop(), 0);
        assert_eq!(arti_is_running(), 0);
        assert!(try_exclusive_flock(&state_lock));
        assert!(try_exclusive_flock(&cache_lock));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn concurrent_arti_stop_blocks_until_active_stop_releases_locks() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        let (dir, c_path, state_lock, cache_lock) = make_temp_arti_dir("concurrent-stop");

        assert_eq!(arti_start(c_path.as_ptr(), 0), 0);
        assert!(
            wait_for_client_initialized(),
            "arti_start must initialize TorClient before concurrent stop"
        );
        assert!(
            !try_exclusive_flock(&state_lock) && !try_exclusive_flock(&cache_lock),
            "arti_start must hold both exclusive locks before concurrent stop"
        );

        let barrier = Arc::new(std::sync::Barrier::new(2));
        // Serialize the test's own `flock(LOCK_EX | LOCK_NB)` probes so the two
        // test threads do not spuriously contend with each other right after
        // `LIFECYCLE_LOCK` unlocks.
        let probe_lock = Arc::new(Mutex::new(()));
        let run_stop = |barrier: Arc<std::sync::Barrier>,
                        probe_lock: Arc<Mutex<()>>,
                        state_lock: PathBuf,
                        cache_lock: PathBuf| {
            std::thread::spawn(move || {
                barrier.wait();
                let rc = arti_stop();
                let running_after = arti_is_running();
                let _probe = probe_lock.lock().unwrap();
                let state_free = try_exclusive_flock(&state_lock);
                let cache_free = try_exclusive_flock(&cache_lock);
                (rc, running_after, state_free, cache_free)
            })
        };

        let t1 = run_stop(
            barrier.clone(),
            probe_lock.clone(),
            state_lock.clone(),
            cache_lock.clone(),
        );
        let t2 = run_stop(barrier, probe_lock, state_lock, cache_lock);

        let r1 = t1.join().unwrap();
        let r2 = t2.join().unwrap();

        let mut codes = [r1.0, r2.0];
        codes.sort();
        assert_eq!(codes, [-1, 0], "one caller wins stop (0) and the other sees stopped (-1)");
        for (rc, running_after, state_free, cache_free) in [r1, r2] {
            assert_eq!(running_after, 0, "arti_stop (rc={rc}) must not return while IS_RUNNING is still 1");
            assert!(state_free, "arti_stop (rc={rc}) must not return while state.lock is held");
            assert!(cache_free, "arti_stop (rc={rc}) must not return while dir.lock is held");
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    fn try_exclusive_flock(path: &std::path::Path) -> bool {
        use std::os::unix::io::AsRawFd;

        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(path)
            .expect("lock file should exist");
        let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        if rc == 0 {
            unsafe {
                libc::flock(file.as_raw_fd(), libc::LOCK_UN);
            }
            true
        } else {
            false
        }
    }

    #[test]
    fn arti_stop_reports_stopping_code_and_summary_until_reaper_finishes() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        let (dir, c_path, _state_lock, _cache_lock) = make_temp_arti_dir("reaper-fence");

        assert_eq!(arti_start(c_path.as_ptr(), 0), 0);

        // Park a blocking task on the active per-run Tokio runtime so
        // `reap_runtime` exceeds `RUNTIME_SHUTDOWN_TIMEOUT` and hands off drop
        // completion to the background reaper thread.
        let entered = Arc::new((Mutex::new(false), Condvar::new()));
        let release = Arc::new((Mutex::new(false), Condvar::new()));
        let resource = Arc::new(());
        let weak_resource = Arc::downgrade(&resource);
        {
            let state = ARTI_STATE.get().unwrap().lock().unwrap();
            let rt = state
                .runtime
                .as_ref()
                .expect("active runtime must be present");
            let entered_task = entered.clone();
            let release_task = release.clone();
            rt.spawn_blocking(move || {
                let _held = resource;
                {
                    let mut started = entered_task.0.lock().unwrap();
                    *started = true;
                    entered_task.1.notify_all();
                }
                let mut released = release_task.0.lock().unwrap();
                while !*released {
                    released = release_task.1.wait(released).unwrap();
                }
            });
        }

        // Wait until the blocking task is active on the runtime.
        {
            let mut started = entered.0.lock().unwrap();
            while !*started {
                started = entered.1.wait(started).unwrap();
            }
        }

        // `arti_stop()` returns `1` (still stopping, not `0`) after the bounded
        // wait, `arti_is_running()` reports `2` (stopping, distinct from `1`
        // running), `arti_bootstrap_summary` exposes `STOPPING_SUMMARY`, a
        // repeat `arti_stop()` also reports `1` (not `-1`), and `arti_start()`
        // rejects restarts with `-1` until the reaper finishes.
        assert_eq!(arti_stop(), 1);
        assert_eq!(arti_is_running(), 2);
        let mut summary_buf = vec![0u8; 128];
        let written = arti_bootstrap_summary(
            summary_buf.as_mut_ptr() as *mut c_char,
            summary_buf.len() as c_int,
        );
        assert!(written > 0);
        assert_eq!(
            std::str::from_utf8(&summary_buf[..written as usize]).unwrap(),
            STOPPING_SUMMARY
        );
        assert_eq!(arti_stop(), 1);
        assert_eq!(arti_start(c_path.as_ptr(), 0), -1);
        assert!(weak_resource.upgrade().is_some());

        // Unblock the task so the reaper thread completes `drop(runtime)`.
        {
            let mut released = release.0.lock().unwrap();
            *released = true;
            release.1.notify_all();
        }

        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while std::time::Instant::now() < deadline && arti_is_running() != 0 {
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(arti_is_running(), 0);
        let cleared = arti_bootstrap_summary(
            summary_buf.as_mut_ptr() as *mut c_char,
            summary_buf.len() as c_int,
        );
        assert_eq!(cleared, 0);
        assert!(
            weak_resource.upgrade().is_none(),
            "reaper must drop all runtime blocking tasks before clearing fence"
        );

        // Once the reaper completes, an immediate restart must succeed cleanly.
        assert_eq!(arti_start(c_path.as_ptr(), 0), 0);
        assert_eq!(arti_stop(), 0);
        assert_eq!(arti_is_running(), 0);
        assert_eq!(arti_bound_port(), 0);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn arti_bootstrap_summary_truncates_on_utf8_char_boundaries() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        // 'a' (1B) + 'é' (2B, bytes 1..3) + '…' (3B, bytes 3..6) + '😀' (4B, bytes 6..10)
        update_summary("aé…😀");

        // len=1 -> only null terminator fits (0 bytes copied).
        let mut buf1 = [0x55u8; 1];
        assert_eq!(arti_bootstrap_summary(buf1.as_mut_ptr() as *mut c_char, 1), 0);
        assert_eq!(buf1[0], 0);

        // len=3 -> max_bytes=2, cuts inside 2-byte 'é' -> backs off to "a" (1 byte).
        let mut buf3 = [0x55u8; 3];
        let w3 = arti_bootstrap_summary(buf3.as_mut_ptr() as *mut c_char, 3);
        assert_eq!(w3, 1);
        assert_eq!(buf3[1], 0);
        assert_eq!(std::str::from_utf8(&buf3[..w3 as usize]).unwrap(), "a");

        // len=6 -> max_bytes=5, cuts inside 3-byte '…' -> backs off to "aé" (3 bytes).
        let mut buf6 = [0x55u8; 6];
        let w6 = arti_bootstrap_summary(buf6.as_mut_ptr() as *mut c_char, 6);
        assert_eq!(w6, 3);
        assert_eq!(buf6[3], 0);
        assert_eq!(std::str::from_utf8(&buf6[..w6 as usize]).unwrap(), "aé");

        // len=10 -> max_bytes=9, cuts inside 4-byte '😀' -> backs off to "aé…" (6 bytes).
        let mut buf10 = [0x55u8; 10];
        let w10 = arti_bootstrap_summary(buf10.as_mut_ptr() as *mut c_char, 10);
        assert_eq!(w10, 6);
        assert_eq!(buf10[6], 0);
        assert_eq!(std::str::from_utf8(&buf10[..w10 as usize]).unwrap(), "aé…");

        // len=11 -> full string fits (10 bytes + null terminator).
        let mut buf11 = [0x55u8; 11];
        let w11 = arti_bootstrap_summary(buf11.as_mut_ptr() as *mut c_char, 11);
        assert_eq!(w11, 10);
        assert_eq!(buf11[10], 0);
        assert_eq!(std::str::from_utf8(&buf11[..w11 as usize]).unwrap(), "aé…😀");

        // Null pointer or non-positive len returns -1.
        assert_eq!(arti_bootstrap_summary(std::ptr::null_mut(), 16), -1);
        assert_eq!(arti_bootstrap_summary(buf11.as_mut_ptr() as *mut c_char, 0), -1);
        assert_eq!(arti_bootstrap_summary(buf11.as_mut_ptr() as *mut c_char, -4), -1);

        update_summary("");
    }

    #[test]
    fn arti_start_authenticated_validates_secret_and_supports_clean_lifecycle() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        let (dir, c_path, _state_lock, _cache_lock) = make_temp_arti_dir("auth-start");

        // Null, empty, and >255-byte secrets are rejected with -2 without setting IS_RUNNING.
        assert_eq!(arti_start_authenticated(c_path.as_ptr(), 0, std::ptr::null()), -2);
        let empty = CString::new("").unwrap();
        assert_eq!(arti_start_authenticated(c_path.as_ptr(), 0, empty.as_ptr()), -2);
        let too_long = CString::new(vec![b'a'; 256]).unwrap();
        assert_eq!(arti_start_authenticated(c_path.as_ptr(), 0, too_long.as_ptr()), -2);
        assert_eq!(arti_is_running(), 0);
        assert_eq!(arti_bound_port(), 0);

        let valid_secret = CString::new("0123456789abcdef0123456789abcdef").unwrap();
        assert_eq!(
            arti_start_authenticated(c_path.as_ptr(), 0, valid_secret.as_ptr()),
            0
        );
        assert_eq!(arti_is_running(), 1);
        assert_eq!(arti_stop(), 0);
        assert_eq!(arti_is_running(), 0);
        assert_eq!(arti_bound_port(), 0);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn mid_bootstrap_go_dormant_persists_until_client_init_and_clears_on_wake_and_stop() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        let (dir, c_path, _state_lock, _cache_lock) = make_temp_arti_dir("mid-boot-dormant");

        assert_eq!(arti_go_dormant(), -1);
        assert_eq!(arti_wake(), -1);
        assert!(!DESIRED_DORMANT.load(Ordering::SeqCst));

        assert_eq!(arti_start(c_path.as_ptr(), 0), 0);
        // Call `arti_go_dormant()` immediately before `guard.client` is populated.
        assert_eq!(arti_go_dormant(), 0);
        assert!(DESIRED_DORMANT.load(Ordering::SeqCst));

        #[cfg(unix)]
        assert!(
            wait_for_client_initialized(),
            "TorClient should initialize while dormant intent is tracked"
        );
        // Desired dormancy remains true after client initialization and summary stays Dormant.
        assert!(DESIRED_DORMANT.load(Ordering::SeqCst));
        let mut buf = [0u8; 64];
        let written = arti_bootstrap_summary(buf.as_mut_ptr() as *mut c_char, buf.len() as c_int);
        assert!(written > 0);
        assert_eq!(std::str::from_utf8(&buf[..written as usize]).unwrap(), "Dormant");

        assert_eq!(arti_wake(), 0);
        assert!(!DESIRED_DORMANT.load(Ordering::SeqCst));

        assert_eq!(arti_go_dormant(), 0);
        assert!(DESIRED_DORMANT.load(Ordering::SeqCst));

        assert_eq!(arti_stop(), 0);
        assert!(!DESIRED_DORMANT.load(Ordering::SeqCst));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn bind_socks_listener_supports_ephemeral_zero_and_addr_in_use_fallback() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        let rt = Runtime::new().unwrap();
        rt.block_on(async {
            // 1. Requested port 0 binds a non-zero ephemeral loopback port.
            let (ephemeral_listener, ephemeral_addr) = bind_socks_listener(0).await.unwrap();
            assert_eq!(ephemeral_addr.ip(), std::net::Ipv4Addr::LOCALHOST);
            assert!(ephemeral_addr.port() > 0);
            BOUND_SOCKS_PORT.store(ephemeral_addr.port(), Ordering::SeqCst);
            assert_eq!(arti_bound_port(), ephemeral_addr.port() as c_int);

            // 2. Requesting an occupied port falls back to a different ephemeral port instead of failing.
            let occupied_port = ephemeral_addr.port();
            let (fallback_listener, fallback_addr) =
                bind_socks_listener(occupied_port).await.unwrap();
            assert_eq!(fallback_addr.ip(), std::net::Ipv4Addr::LOCALHOST);
            assert!(fallback_addr.port() > 0);
            assert_ne!(fallback_addr.port(), occupied_port);
            BOUND_SOCKS_PORT.store(fallback_addr.port(), Ordering::SeqCst);
            assert_eq!(arti_bound_port(), fallback_addr.port() as c_int);

            drop(fallback_listener);
            drop(ephemeral_listener);
            BOUND_SOCKS_PORT.store(0, Ordering::SeqCst);
            assert_eq!(arti_bound_port(), 0);
        });
    }

    #[cfg(unix)]
    #[test]
    fn serve_socks_connections_enforces_auth_secret_over_loopback_tcp() {
        let (dir, _c_path, _state_lock, _cache_lock) = make_temp_arti_dir("socks-auth-tcp");
        let rt = Runtime::new().unwrap();
        rt.block_on(async {
            let config = build_tor_config(&dir).unwrap();
            let client = Arc::new(
                TorClient::builder()
                    .config(config)
                    .local_resource_timeout(Duration::from_millis(200))
                    .create_unbootstrapped_async()
                    .await
                    .unwrap(),
            );
            let isolation = Arc::new(socks::IsolationRegistry::new());
            let secret = Arc::new(socks::AuthSecret::new(
                b"0123456789abcdef0123456789abcdef".to_vec(),
            ));
            let (listener, addr) = bind_socks_listener(0).await.unwrap();
            let (shutdown_tx, shutdown_rx) = oneshot::channel();
            let server = tokio::spawn(async move {
                serve_socks_connections(listener, client, isolation, Some(secret), shutdown_rx)
                    .await;
            });

            // 1. Unauthenticated client offering only AUTH_NONE gets [0x05, 0xFF].
            {
                let mut conn = TcpStream::connect(addr).await.unwrap();
                tokio::io::AsyncWriteExt::write_all(&mut conn, &[0x05, 0x01, 0x00])
                    .await
                    .unwrap();
                let mut reply = [0u8; 2];
                tokio::io::AsyncReadExt::read_exact(&mut conn, &mut reply)
                    .await
                    .unwrap();
                assert_eq!(reply, [0x05, 0xFF]);
            }

            // 2. Wrong password gets [0x01, 0x01].
            {
                let mut conn = TcpStream::connect(addr).await.unwrap();
                tokio::io::AsyncWriteExt::write_all(&mut conn, &[0x05, 0x01, 0x02])
                    .await
                    .unwrap();
                let mut method = [0u8; 2];
                tokio::io::AsyncReadExt::read_exact(&mut conn, &mut method)
                    .await
                    .unwrap();
                assert_eq!(method, [0x05, 0x02]);

                let mut auth = vec![0x01, 2];
                auth.extend_from_slice(b"dm");
                auth.push(5);
                auth.extend_from_slice(b"wrong");
                tokio::io::AsyncWriteExt::write_all(&mut conn, &auth)
                    .await
                    .unwrap();
                let mut auth_reply = [0u8; 2];
                tokio::io::AsyncReadExt::read_exact(&mut conn, &mut auth_reply)
                    .await
                    .unwrap();
                assert_eq!(auth_reply, [0x01, 0x01]);
            }

            // 3. Valid `<secret>:<nonce>` gets [0x01, 0x00].
            {
                let mut conn = TcpStream::connect(addr).await.unwrap();
                tokio::io::AsyncWriteExt::write_all(&mut conn, &[0x05, 0x01, 0x02])
                    .await
                    .unwrap();
                let mut method = [0u8; 2];
                tokio::io::AsyncReadExt::read_exact(&mut conn, &mut method)
                    .await
                    .unwrap();
                assert_eq!(method, [0x05, 0x02]);

                let pass = b"0123456789abcdef0123456789abcdef:epoch-42";
                let mut auth = vec![0x01, 8];
                auth.extend_from_slice(b"nostr-dm");
                auth.push(pass.len() as u8);
                auth.extend_from_slice(pass);
                tokio::io::AsyncWriteExt::write_all(&mut conn, &auth)
                    .await
                    .unwrap();
                let mut auth_reply = [0u8; 2];
                tokio::io::AsyncReadExt::read_exact(&mut conn, &mut auth_reply)
                    .await
                    .unwrap();
                assert_eq!(auth_reply, [0x01, 0x00]);
            }

            let _ = shutdown_tx.send(());
            server.await.unwrap();
        });
        drop(rt);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn silent_clients_are_replaced_and_do_not_block_an_authenticated_client() {
        let (dir, _c_path, _state_lock, _cache_lock) = make_temp_arti_dir("socks-silent");
        let rt = Runtime::new().unwrap();
        rt.block_on(async {
            let config = build_tor_config(&dir).unwrap();
            let client = Arc::new(
                TorClient::builder()
                    .config(config)
                    .local_resource_timeout(Duration::from_millis(200))
                    .create_unbootstrapped_async()
                    .await
                    .unwrap(),
            );
            let isolation = Arc::new(socks::IsolationRegistry::new());
            let secret = Arc::new(socks::AuthSecret::new(b"secret".to_vec()));
            let (listener, addr) = bind_socks_listener(0).await.unwrap();
            let (shutdown_tx, shutdown_rx) = oneshot::channel();
            let server = tokio::spawn(serve_socks_connections(
                listener,
                client,
                isolation,
                Some(secret),
                shutdown_rx,
            ));

            // Local clients that connect and never send a byte.
            let mut silent = Vec::new();
            for _ in 0..MAX_PENDING_HANDSHAKES {
                silent.push(TcpStream::connect(addr).await.unwrap());
            }

            let mut conn = TcpStream::connect(addr).await.unwrap();
            tokio::io::AsyncWriteExt::write_all(&mut conn, &[0x05, 0x01, 0x02])
                .await
                .unwrap();
            let mut method = [0u8; 2];
            tokio::io::AsyncReadExt::read_exact(&mut conn, &mut method)
                .await
                .unwrap();
            assert_eq!(method, [0x05, 0x02]);
            tokio::io::AsyncWriteExt::write_all(&mut conn, b"\x01\x02dm\x06secret")
                .await
                .unwrap();
            let mut auth_reply = [0u8; 2];
            tokio::io::AsyncReadExt::read_exact(&mut conn, &mut auth_reply)
                .await
                .unwrap();
            assert_eq!(auth_reply, [0x01, 0x00]);

            // The oldest silent client made room, well before its handshake timeout.
            let mut byte = [0u8; 1];
            let closed = tokio::time::timeout(
                Duration::from_secs(5),
                tokio::io::AsyncReadExt::read(&mut silent[0], &mut byte),
            )
            .await
            .expect("oldest silent client should be dropped");
            assert!(matches!(closed, Ok(0) | Err(_)));

            // Newer silent clients replace each other, not the authenticated client
            // that has not sent its CONNECT request yet. Keep only one client of the
            // first batch, so the test stays far below a 256 descriptor limit.
            let mut last = silent.pop().unwrap();
            silent.clear();
            for _ in 0..MAX_PENDING_HANDSHAKES {
                silent.push(TcpStream::connect(addr).await.unwrap());
            }
            let closed = tokio::time::timeout(
                Duration::from_secs(5),
                tokio::io::AsyncReadExt::read(&mut last, &mut byte),
            )
            .await
            .expect("the first batch of silent clients should be dropped");
            assert!(matches!(closed, Ok(0) | Err(_)));
            // Port 0 is refused locally, so the reply does not need a Tor circuit.
            tokio::io::AsyncWriteExt::write_all(&mut conn, &[0x05, 0x01, 0, 0x01, 1, 2, 3, 4, 0, 0])
                .await
                .unwrap();
            let mut reply = [0u8; 10];
            tokio::io::AsyncReadExt::read_exact(&mut conn, &mut reply)
                .await
                .expect("authenticated client should survive the flood");
            assert_eq!(reply[..2], [0x05, 0x01]);

            let _ = shutdown_tx.send(());
            server.await.unwrap();
        });
        drop(rt);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
