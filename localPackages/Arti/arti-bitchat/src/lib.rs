//! arti-bitchat: Minimal FFI wrapper around arti-client for BitChat
//!
//! Provides a C-compatible interface for embedding Arti (Rust Tor) in iOS/macOS apps.
//! Exposes a SOCKS5 proxy on localhost that Swift code can route traffic through.

use std::ffi::{c_char, c_int, CStr};
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use arti_client::{HasKind, TorClient};
use once_cell::sync::OnceCell;
use tokio::net::{TcpListener, TcpStream};
use tokio::runtime::Runtime;
use tokio::sync::{oneshot, watch};
use tokio::task::JoinSet;
use tor_rtcompat::PreferredRuntime;

mod socks;

const STOP_WAIT_TIMEOUT: Duration = Duration::from_secs(2);
const SOCKS_DRAIN_TIMEOUT: Duration = Duration::from_millis(500);
const RUNTIME_SHUTDOWN_TIMEOUT: Duration = Duration::from_millis(500);
const LOCAL_RESOURCE_TIMEOUT: Duration = Duration::from_secs(5);
const BOOTSTRAP_POLL_INTERVAL: Duration = Duration::from_millis(250);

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
static IS_RUNNING: AtomicBool = AtomicBool::new(false);
static IS_REAPING: AtomicBool = AtomicBool::new(false);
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
        self.0.mark_done();
    }
}

/// Spawns a background reaper thread for a `Runtime` from inside an exiting
/// task on that runtime (where synchronous `drop(runtime)` would panic).
/// Keeps `IS_REAPING` set until all worker and blocking threads have exited.
fn spawn_async_reaper(runtime: Runtime, guard: &mut ArtiState) {
    let reap_done = RunCompletion::new();
    guard.pending_reap = Some(reap_done.clone());
    IS_REAPING.store(true, Ordering::SeqCst);

    let rt_slot = Arc::new(Mutex::new(Some(runtime)));
    let rt_for_thread = rt_slot.clone();
    if std::thread::Builder::new()
        .name("arti-reaper".to_string())
        .spawn(move || {
            let _reaper_guard = ReaperGuard(reap_done);
            let rt = rt_for_thread
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .take();
            drop(rt);
        })
        .is_err()
    {
        // Thread creation failed: put `runtime` back into `guard.runtime` so it
        // is not dropped on a Tokio worker thread and will be reaped by the
        // next `arti_stop()` or `arti_start()`.
        guard.runtime = rt_slot.lock().unwrap_or_else(|e| e.into_inner()).take();
        guard.pending_reap = None;
        IS_REAPING.store(false, Ordering::SeqCst);
    }
}

/// Drops a per-run Tokio runtime on a dedicated reaper thread so it is never
/// leaked via `Runtime::shutdown_timeout`, while bounding the caller's wait
/// to `wait_timeout`. While the drop is still in flight, `IS_REAPING` stays
/// true so `arti_is_running()` reports 1 and `arti_start()` rejects restarts
/// until every worker/blocking thread has actually exited and released locks
/// and file descriptors.
fn reap_runtime(runtime: Runtime, wait_timeout: Duration) -> bool {
    let reap_done = RunCompletion::new();
    let state = get_state();
    {
        let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
        guard.pending_reap = Some(reap_done.clone());
        IS_REAPING.store(true, Ordering::SeqCst);
    }

    let reap_done_for_thread = reap_done.clone();
    match std::thread::Builder::new()
        .name("arti-reaper".to_string())
        .spawn(move || {
            let _guard = ReaperGuard(reap_done_for_thread);
            drop(runtime);
        }) {
        Ok(_) => reap_done.wait_timeout(wait_timeout),
        Err(_) => {
            // Spawning the reaper failed, so `spawn` already dropped the
            // closure (and `runtime`) synchronously on this thread. Clear the
            // reaping fence before returning.
            drop(ReaperGuard(reap_done));
            true
        }
    }
}

/// Start Arti with a SOCKS5 proxy.
///
/// # Arguments
/// * `data_dir` - Path to data directory for Tor state (C string)
/// * `socks_port` - Port for SOCKS5 proxy (e.g., 39050)
///
/// # Returns
/// * 0 on success
/// * -1 if already running
/// * -2 if data_dir is invalid
/// * -3 if runtime initialization failed
/// * -4 if bootstrap failed
#[no_mangle]
pub extern "C" fn arti_start(data_dir: *const c_char, socks_port: u16) -> c_int {
    // Parse data directory before claiming IS_RUNNING so invalid calls never
    // perturb lifecycle state.
    if data_dir.is_null() {
        return -2;
    }
    let data_path = match unsafe { CStr::from_ptr(data_dir) }.to_str() {
        Ok(s) if !s.is_empty() => PathBuf::from(s),
        _ => return -2,
    };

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
        if !reap_runtime(old_rt, RUNTIME_SHUTDOWN_TIMEOUT) {
            // Leave IS_REAPING true so callers observe the runtime as still
            // stopping until the reaper thread finishes dropping `old_rt`.
            IS_RUNNING.store(false, Ordering::SeqCst);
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

    let socks_addr: SocketAddr = format!("127.0.0.1:{}", socks_port)
        .parse()
        .expect("valid addr");

    BOOTSTRAP_PROGRESS.store(0, Ordering::SeqCst);
    update_summary("Starting...");

    // Spawn the main Arti task on this run's dedicated runtime.
    let data_path_clone = data_path;
    runtime.spawn(async move {
        // Declared first so Drop fires last, after `run_arti` unwinds, active
        // SOCKS tasks drain, and `TorClient` / `TcpListener` are dropped.
        let _completion_guard = RunCompletionGuard(completion);

        match run_arti(data_path_clone, socks_addr, shutdown_rx, generation).await {
            Ok(_) => {
                tracing::info!("Arti shutdown cleanly");
            }
            Err(e) => {
                tracing::error!("Arti error: {}", e);
                update_summary_if_current(generation, &e);
            }
        }

        if RUN_GENERATION.load(Ordering::SeqCst) == generation {
            let mut guard = get_state().lock().unwrap_or_else(|e| e.into_inner());
            if RUN_GENERATION.load(Ordering::SeqCst) == generation {
                guard.client = None;
                guard.shutdown_tx = None;
                guard.completion = None;
                BOOTSTRAP_PROGRESS.store(0, Ordering::SeqCst);
                if let Some(rt) = guard.runtime.take() {
                    spawn_async_reaper(rt, &mut guard);
                }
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
/// `STOP_WAIT_TIMEOUT`) for it to cancel/drain active SOCKS tasks and unwind,
/// and shuts down the per-run Tokio runtime so all `arti-client` background
/// tasks release `state/state/state.lock`, `cache/dir.lock`, and open FDs
/// before `IS_RUNNING` clears.
///
/// # Returns
/// * 0 on success
/// * -1 if not running
#[no_mangle]
pub extern "C" fn arti_stop() -> c_int {
    let _lifecycle = LIFECYCLE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let state = match ARTI_STATE.get() {
        Some(s) => s,
        None => return -1,
    };

    let (was_running, shutdown_tx, completion, runtime, pending_reap) = {
        let mut guard = match state.lock() {
            Ok(g) => g,
            Err(_) => return -1,
        };

        if let Some(tx) = guard.shutdown_tx.take() {
            let completion = guard.completion.take();
            let runtime = guard.runtime.take();

            // Advance generation before signaling shutdown so the exiting task
            // cannot race with a subsequent restart.
            RUN_GENERATION.fetch_add(1, Ordering::SeqCst);

            // Drop our Arc<TorClient> handle before waiting for the task to unwind.
            guard.client = None;

            (true, Some(tx), completion, runtime, None)
        } else {
            // Task already exited early (or was already stopped). Reap any
            // leftover per-run Tokio runtime or wait on an active reaper while
            // holding LIFECYCLE_LOCK so callers such as panic wipe never
            // observe lingering state/cache locks or open FDs.
            let stale_runtime = guard.runtime.take();
            let pending_reap = guard.pending_reap.clone();
            (false, None, None, stale_runtime, pending_reap)
        }
    };

    if !was_running {
        if let Some(pending) = pending_reap {
            let _ = pending.wait_timeout(RUNTIME_SHUTDOWN_TIMEOUT);
        }
        if let Some(old_rt) = runtime {
            let _ = reap_runtime(old_rt, RUNTIME_SHUTDOWN_TIMEOUT);
        }
        return -1;
    }

    if let Some(tx) = shutdown_tx {
        let _ = tx.send(());
    }

    if let Some(completion) = completion {
        let _ = completion.wait_timeout(STOP_WAIT_TIMEOUT);
    }

    BOOTSTRAP_PROGRESS.store(0, Ordering::SeqCst);
    update_summary("");

    if let Some(runtime) = runtime {
        let _ = reap_runtime(runtime, RUNTIME_SHUTDOWN_TIMEOUT);
    }

    IS_RUNNING.store(false, Ordering::SeqCst);

    0
}

/// Check if Arti is currently running or still reaping a prior runtime.
///
/// # Returns
/// * 1 if running or stopping
/// * 0 if stopped
#[no_mangle]
pub extern "C" fn arti_is_running() -> c_int {
    if IS_RUNNING.load(Ordering::SeqCst) || IS_REAPING.load(Ordering::SeqCst) {
        1
    } else {
        0
    }
}

/// Get the current bootstrap progress (0-100).
#[no_mangle]
pub extern "C" fn arti_bootstrap_progress() -> c_int {
    BOOTSTRAP_PROGRESS.load(Ordering::SeqCst)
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
    if buf.is_null() || len <= 0 {
        return -1;
    }

    let summary = match BOOTSTRAP_SUMMARY.lock() {
        Ok(s) => s.clone(),
        Err(e) => e.into_inner().clone(),
    };

    let bytes = summary.as_bytes();
    let mut copy_len = std::cmp::min(bytes.len(), (len - 1) as usize);
    while copy_len > 0 && !summary.is_char_boundary(copy_len) {
        copy_len -= 1;
    }

    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), buf as *mut u8, copy_len);
        *buf.add(copy_len) = 0; // null terminator
    }

    copy_len as c_int
}

/// Signal Arti to go dormant (reduce resource usage).
///
/// # Returns
/// * 0 on success
/// * -1 if not running
#[no_mangle]
pub extern "C" fn arti_go_dormant() -> c_int {
    if !IS_RUNNING.load(Ordering::SeqCst) {
        return -1;
    }
    let state = get_state();
    let guard = state.lock().unwrap_or_else(|e| e.into_inner());
    let Some(client) = &guard.client else {
        return -1;
    };
    let generation = RUN_GENERATION.load(Ordering::SeqCst);
    client.set_dormant(arti_client::DormantMode::Soft);
    drop(guard);
    update_summary_if_current(generation, "Dormant");
    0
}

/// Signal Arti to wake from dormant mode.
///
/// # Returns
/// * 0 on success
/// * -1 if not running
#[no_mangle]
pub extern "C" fn arti_wake() -> c_int {
    if !IS_RUNNING.load(Ordering::SeqCst) {
        return -1;
    }
    let state = get_state();
    let guard = state.lock().unwrap_or_else(|e| e.into_inner());
    let Some(client) = &guard.client else {
        return -1;
    };
    let generation = RUN_GENERATION.load(Ordering::SeqCst);
    client.set_dormant(arti_client::DormantMode::Normal);
    drop(guard);
    update_summary_if_current(generation, "Active");
    0
}

fn update_summary(s: &str) {
    let mut guard = BOOTSTRAP_SUMMARY.lock().unwrap_or_else(|e| e.into_inner());
    guard.clear();
    guard.push_str(s);
}

fn update_summary_if_current(generation: u64, s: &str) {
    let mut guard = BOOTSTRAP_SUMMARY.lock().unwrap_or_else(|e| e.into_inner());
    if RUN_GENERATION.load(Ordering::SeqCst) == generation {
        guard.clear();
        guard.push_str(s);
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

/// Main async entry point for Arti
async fn run_arti(
    data_dir: PathBuf,
    socks_addr: SocketAddr,
    mut shutdown_rx: oneshot::Receiver<()>,
    generation: u64,
) -> Result<(), String> {
    // Ensure data directory exists
    std::fs::create_dir_all(&data_dir).map_err(|e| format!("Error [StorageIO]: {}", e))?;

    if RUN_GENERATION.load(Ordering::SeqCst) != generation {
        return Ok(());
    }
    update_summary_if_current(generation, "Configuring...");

    // Build Arti configuration with custom directories and onion-service routing enabled
    let config = build_tor_config(&data_dir).map_err(|e| format!("Error [Config]: {}", e))?;

    if RUN_GENERATION.load(Ordering::SeqCst) != generation {
        return Ok(());
    }
    update_summary_if_current(generation, "Initializing...");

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

    // Store client reference for status queries only if this run is still active
    {
        let mut guard = get_state().lock().unwrap_or_else(|e| e.into_inner());
        if RUN_GENERATION.load(Ordering::SeqCst) != generation {
            return Ok(());
        }
        guard.client = Some(client.clone());
    }

    if RUN_GENERATION.load(Ordering::SeqCst) != generation {
        return Ok(());
    }
    update_summary_if_current(generation, "Bootstrapping...");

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
                    update_summary_if_current(generation, &format_bootstrap_status(&status));
                }
                _ = &mut shutdown_rx => {
                    tracing::info!("Shutdown signal received during bootstrap");
                    return Ok(());
                }
            }
        }
    }

    // Bind SOCKS listener while still observing shutdown
    let listener = tokio::select! {
        res = TcpListener::bind(socks_addr) => res.map_err(|e| format!("Error [SocksBind]: {}", e))?,
        _ = &mut shutdown_rx => {
            tracing::info!("Shutdown signal received before SOCKS bind");
            return Ok(());
        }
    };

    if RUN_GENERATION.load(Ordering::SeqCst) != generation {
        return Ok(());
    }

    // Mark bootstrap complete after SOCKS listener is bound
    BOOTSTRAP_PROGRESS.store(100, Ordering::SeqCst);
    update_summary_if_current(generation, "Ready");
    let isolation = Arc::new(socks::IsolationRegistry::new());
    tracing::info!("SOCKS5 proxy listening on {}", socks_addr);

    // Accept connections until shutdown, then cancel and drain active SOCKS
    // tasks before `RunCompletionGuard` releases `arti_stop()`.
    serve_socks_loop(listener, shutdown_rx, move |stream, peer_addr, task_shutdown| {
        let client = client.clone();
        let isolation = isolation.clone();
        async move {
            if let Err(e) =
                socks::handle_socks_connection(stream, peer_addr, client, isolation, task_shutdown)
                    .await
            {
                tracing::debug!("SOCKS connection error from {}: {}", peer_addr, e);
            }
        }
    })
    .await;

    update_summary_if_current(generation, "Shutting down...");
    Ok(())
}

async fn serve_socks_loop<F, Fut>(
    listener: TcpListener,
    mut shutdown_rx: oneshot::Receiver<()>,
    mut spawn_handler: F,
) where
    F: FnMut(TcpStream, SocketAddr, watch::Receiver<bool>) -> Fut,
    Fut: std::future::Future<Output = ()> + Send + 'static,
{
    let (socks_shutdown_tx, socks_shutdown_rx) = watch::channel(false);
    let mut socks_tasks = JoinSet::new();

    loop {
        tokio::select! {
            accept_result = listener.accept() => {
                match accept_result {
                    Ok((stream, peer_addr)) => {
                        let task_shutdown = socks_shutdown_rx.clone();
                        socks_tasks.spawn(spawn_handler(stream, peer_addr, task_shutdown));
                    }
                    Err(e) => {
                        tracing::warn!("Accept error: {}", e);
                    }
                }
            }
            Some(join_res) = socks_tasks.join_next(), if !socks_tasks.is_empty() => {
                if let Err(e) = join_res {
                    if e.is_panic() {
                        tracing::error!("SOCKS task panicked: {}", e);
                    }
                }
            }
            _ = &mut shutdown_rx => {
                tracing::info!("Shutdown signal received");
                break;
            }
        }
    }

    // Stop accepting immediately and drop the spawner closure (releasing
    // `run_arti`'s `Arc<TorClient>`) before cancelling & draining SOCKS tasks.
    drop(listener);
    drop(spawn_handler);
    let _ = socks_shutdown_tx.send(true);
    drain_socks_tasks(&mut socks_tasks, SOCKS_DRAIN_TIMEOUT).await;
}

async fn drain_socks_tasks(socks_tasks: &mut JoinSet<()>, timeout: Duration) {
    if socks_tasks.is_empty() {
        return;
    }
    let deadline = tokio::time::sleep(timeout);
    tokio::pin!(deadline);

    while !socks_tasks.is_empty() {
        tokio::select! {
            res = socks_tasks.join_next() => {
                if res.is_none() {
                    break;
                }
            }
            _ = &mut deadline => {
                tracing::warn!(
                    "Timed out waiting for {} SOCKS task(s) to drain; aborting",
                    socks_tasks.len()
                );
                socks_tasks.abort_all();
                while socks_tasks.join_next().await.is_some() {}
                break;
            }
        }
    }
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

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn arti_start_records_error_summary_when_data_dir_is_a_regular_file() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        let file_path = std::env::temp_dir().join("arti-bitchat-not-a-dir-test");
        std::fs::write(&file_path, b"block-dir-creation").unwrap();
        let c_path = CString::new(file_path.to_string_lossy().as_ref()).unwrap();

        assert_eq!(arti_start(c_path.as_ptr(), 0), 0);

        // Wait briefly for the spawned task to fail create_dir_all, reap its
        // per-run Tokio runtime, and clear IS_RUNNING / IS_REAPING.
        for _ in 0..50 {
            if arti_is_running() == 0 {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(arti_is_running(), 0);
        assert!(
            get_state().lock().unwrap().runtime.is_none(),
            "early exit must reap its per-run Tokio runtime without waiting for arti_stop()"
        );

        let mut buf = vec![0u8; 256];
        let written = arti_bootstrap_summary(buf.as_mut_ptr() as *mut c_char, buf.len() as c_int);
        assert!(written > 0, "expected error summary, got written={written}");
        let summary = std::str::from_utf8(&buf[..written as usize]).unwrap();
        assert!(
            summary.starts_with("Error [StorageIO]:"),
            "unexpected summary: {summary}"
        );

        // Calling arti_stop() after an early exit returns -1 cleanly.
        assert_eq!(arti_stop(), -1);
        assert!(get_state().lock().unwrap().runtime.is_none());

        let _ = std::fs::remove_file(&file_path);
    }

    #[test]
    fn arti_bootstrap_summary_truncates_on_utf8_boundary_and_fences_generations() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        let active_gen = RUN_GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
        // "Error: " (7 ASCII bytes) followed by 3-byte '—' (0xE2 0x80 0x94) × 4.
        update_summary_if_current(active_gen, "Error: ————");

        // Stale generation write must be ignored under the summary lock.
        update_summary_if_current(active_gen - 1, "Error [StorageIO]: stale");

        // Buffer size 10 allows at most 9 bytes ("Error: " = 7 + 2 bytes of '—'),
        // so truncation must back down to byte 7 ("Error: ") rather than splitting '—'.
        let mut buf = vec![0u8; 10];
        let written = arti_bootstrap_summary(buf.as_mut_ptr() as *mut c_char, buf.len() as c_int);
        assert_eq!(written, 7);
        assert_eq!(buf[written as usize], 0);
        let decoded = std::str::from_utf8(&buf[..written as usize]).expect("valid UTF-8");
        assert_eq!(decoded, "Error: ");

        update_summary("");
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

    #[test]
    fn serve_socks_loop_cancels_active_connection_and_releases_tor_client_lock_before_completion() {
        let dir = std::env::temp_dir().join(format!(
            "arti-bitchat-socks-drain-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let state_lock = dir.join("state").join("state").join("state.lock");
        let cache_lock = dir.join("cache").join("dir.lock");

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
            let task_entered = Arc::new(tokio::sync::Notify::new());

            let completion_task = completion.clone();
            let task_entered_clone = task_entered.clone();
            tokio::spawn(async move {
                let _guard = RunCompletionGuard(completion_task);
                serve_socks_loop(listener, shutdown_rx, move |stream, peer_addr, task_shutdown| {
                    let client = client.clone();
                    let isolation = isolation.clone();
                    let entered = task_entered_clone.clone();
                    async move {
                        entered.notify_one();
                        let _ = socks::handle_socks_connection(
                            stream,
                            peer_addr,
                            client,
                            isolation,
                            task_shutdown,
                        )
                        .await;
                    }
                })
                .await;
            });

            // Open a SOCKS5 TCP connection that stalls mid-handshake, keeping
            // `handle_socks_connection` parked with an `Arc<TorClient>` clone.
            let mut tcp_client = TcpStream::connect(addr).await.unwrap();
            tokio::io::AsyncWriteExt::write_all(&mut tcp_client, &[0x05])
                .await
                .unwrap();
            task_entered.notified().await;

            assert!(weak_client.upgrade().is_some());
            assert!(
                !try_exclusive_flock(&state_lock),
                "active SOCKS task must keep FsStateMgr state.lock held"
            );
            assert!(
                !try_exclusive_flock(&cache_lock),
                "active SOCKS task must keep DirMgr dir.lock held"
            );

            // Shut down the SOCKS loop: `RunCompletion` must not resolve until the
            // active SOCKS task is cancelled, drained, and drops its `Arc<TorClient>`.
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

        // Shutting down the per-run runtime tears down Arti's background tasks
        // and immediately releases both exclusive lock files.
        runtime.shutdown_timeout(RUNTIME_SHUTDOWN_TIMEOUT);
        assert!(weak_client.upgrade().is_none());
        assert!(
            try_exclusive_flock(&state_lock),
            "FsStateMgr state.lock must be released after runtime shutdown"
        );
        assert!(
            try_exclusive_flock(&cache_lock),
            "DirMgr dir.lock must be released after runtime shutdown"
        );

        // Immediate restart on a fresh per-run runtime must succeed AND acquire
        // read-write ownership of both locks (rather than falling back to
        // read-only DirMgr/FsStateMgr mode).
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
        restart_rt.shutdown_timeout(RUNTIME_SHUTDOWN_TIMEOUT);

        drop(tcp_client);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn arti_stop_releases_state_and_cache_locks_for_immediate_restart() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        let dir = std::env::temp_dir().join(format!(
            "arti-bitchat-ffi-lock-release-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let c_path = CString::new(dir.to_str().unwrap()).unwrap();
        let state_lock = dir.join("state").join("state").join("state.lock");
        let cache_lock = dir.join("cache").join("dir.lock");

        let wait_for_client_initialized = || {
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
        };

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
        let dir = std::env::temp_dir().join(format!(
            "arti-bitchat-concurrent-stop-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let c_path = CString::new(dir.to_str().unwrap()).unwrap();
        let state_lock = dir.join("state").join("state").join("state.lock");
        let cache_lock = dir.join("cache").join("dir.lock");

        assert_eq!(arti_start(c_path.as_ptr(), 0), 0);
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while std::time::Instant::now() < deadline {
            let initialized = ARTI_STATE
                .get()
                .and_then(|s| s.lock().ok())
                .map(|g| g.client.is_some())
                .unwrap_or(false);
            if initialized {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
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

    #[tokio::test]
    async fn drain_socks_tasks_aborts_unresponsive_tasks_within_deadline() {
        let mut set = JoinSet::new();
        let resource = Arc::new(());
        let weak_resource = Arc::downgrade(&resource);
        let started = Arc::new(tokio::sync::Notify::new());
        let started_task = started.clone();

        set.spawn(async move {
            let _held = resource;
            started_task.notify_one();
            std::future::pending::<()>().await;
        });

        started.notified().await;
        assert!(weak_resource.upgrade().is_some());

        drain_socks_tasks(&mut set, Duration::from_millis(50)).await;
        assert!(set.is_empty());
        assert!(weak_resource.upgrade().is_none());
    }

    #[test]
    fn arti_stop_keeps_timed_out_runtime_fenced_until_reaper_finishes() {
        let _guard = FFI_TEST_LOCK.lock().unwrap();
        let dir = std::env::temp_dir().join(format!(
            "arti-bitchat-reaper-fence-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let c_path = CString::new(dir.to_str().unwrap()).unwrap();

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

        // `arti_stop()` returns after the bounded wait, but must keep the
        // runtime fenced (`arti_is_running() == 1` and `arti_start() == -1`)
        // until the blocking task exits and the reaper finishes dropping it.
        assert_eq!(arti_stop(), 0);
        assert_eq!(arti_is_running(), 1);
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
        assert!(
            weak_resource.upgrade().is_none(),
            "reaper must drop all runtime blocking tasks before clearing fence"
        );

        // Once the reaper completes, an immediate restart must succeed cleanly.
        assert_eq!(arti_start(c_path.as_ptr(), 0), 0);
        assert_eq!(arti_stop(), 0);
        assert_eq!(arti_is_running(), 0);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
