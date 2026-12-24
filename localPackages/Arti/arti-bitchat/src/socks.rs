//! SOCKS5 protocol handler for Arti
//!
//! Implements a minimal SOCKS5 server that forwards connections through Tor.

use std::collections::HashMap;
use std::io;
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::Duration;

use arti_client::{IntoTorAddr, IsolationToken, StreamPrefs, TorAddr, TorClient};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio::net::TcpStream;
use tor_rtcompat::PreferredRuntime;

// SOCKS5 constants
const SOCKS5_VERSION: u8 = 0x05;
const SOCKS5_AUTH_NONE: u8 = 0x00;
const SOCKS5_AUTH_USERPASS: u8 = 0x02;
const SOCKS5_USERPASS_VERSION: u8 = 0x01;
const SOCKS5_CMD_CONNECT: u8 = 0x01;
const SOCKS5_ATYP_IPV4: u8 = 0x01;
const SOCKS5_ATYP_DOMAIN: u8 = 0x03;
const SOCKS5_ATYP_IPV6: u8 = 0x04;
const SOCKS5_REP_SUCCESS: u8 = 0x00;
const SOCKS5_REP_FAILURE: u8 = 0x01;
const SOCKS5_REP_CONN_REFUSED: u8 = 0x05;
const SOCKS5_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(15);
const SOCKS5_STREAM_IDLE_TIMEOUT: Duration = Duration::from_secs(300);
const MAX_ISOLATION_TOKENS: usize = 256;

/// Per-run SOCKS5 RFC 1929 authentication secret. Zeroized on drop.
pub struct AuthSecret(Vec<u8>);

impl AuthSecret {
    pub fn new(bytes: Vec<u8>) -> Self {
        Self(bytes)
    }

    pub fn as_bytes(&self) -> &[u8] {
        &self.0
    }
}

impl Drop for AuthSecret {
    fn drop(&mut self) {
        for byte in &mut self.0 {
            // SAFETY: `byte` is a valid mutable reference to an element inside `self.0`.
            unsafe {
                std::ptr::write_volatile(byte, 0);
            }
        }
        std::sync::atomic::compiler_fence(Ordering::SeqCst);
    }
}

/// Constant-time equality over byte slices of equal length.
fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff: u8 = 0;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    std::hint::black_box(diff) == 0
}

/// Verifies in constant time (with respect to secret bytes) that `passwd`
/// either equals `expected_secret` or begins with `<expected_secret>:`.
fn verify_auth_secret(passwd: &[u8], expected_secret: &[u8]) -> bool {
    if expected_secret.is_empty() || passwd.len() < expected_secret.len() {
        return false;
    }
    let prefix_matches = ct_eq(&passwd[..expected_secret.len()], expected_secret);
    let delimiter_ok =
        passwd.len() == expected_secret.len() || passwd[expected_secret.len()] == b':';
    prefix_matches & delimiter_ok
}

struct IsolationRegistryState {
    next_seq: u64,
    entries: HashMap<(Vec<u8>, Vec<u8>), (IsolationToken, u64)>,
}

/// Maps SOCKS5 RFC 1929 `(username, password)` credentials to Arti circuit
/// `IsolationToken`s with bounded LRU eviction so active contexts keep their
/// circuit isolation tokens even when ephemeral contexts churn.
pub struct IsolationRegistry {
    state: Mutex<IsolationRegistryState>,
    capacity: usize,
}

impl Default for IsolationRegistry {
    fn default() -> Self {
        Self::new()
    }
}

impl IsolationRegistry {
    pub fn new() -> Self {
        Self::with_capacity(MAX_ISOLATION_TOKENS)
    }

    fn with_capacity(capacity: usize) -> Self {
        Self {
            state: Mutex::new(IsolationRegistryState {
                next_seq: 0,
                entries: HashMap::new(),
            }),
            capacity: capacity.max(1),
        }
    }

    fn token_for(&self, key: (Vec<u8>, Vec<u8>)) -> IsolationToken {
        let Ok(mut state) = self.state.lock() else {
            return IsolationToken::new();
        };
        state.next_seq = state.next_seq.wrapping_add(1);
        let seq = state.next_seq;
        if let Some((token, last_used)) = state.entries.get_mut(&key) {
            *last_used = seq;
            return *token;
        }
        if state.entries.len() >= self.capacity {
            if let Some(lru_key) = state
                .entries
                .iter()
                .min_by_key(|(_, (_, last_used))| *last_used)
                .map(|(k, _)| k.clone())
            {
                state.entries.remove(&lru_key);
            }
        }
        let token = IsolationToken::new();
        state.entries.insert(key, (token, seq));
        token
    }
}

/// A local client that passed the SOCKS5 method and password exchange.
pub struct AuthenticatedClient {
    stream: TcpStream,
    peer_addr: SocketAddr,
    isolation_key: Option<(Vec<u8>, Vec<u8>)>,
}

/// Run the SOCKS5 method and password exchange for a new local connection.
pub async fn authenticate_socks_client(
    mut stream: TcpStream,
    peer_addr: SocketAddr,
    expected_auth_secret: Option<Arc<AuthSecret>>,
) -> io::Result<AuthenticatedClient> {
    // Disable Nagle on the local loopback socket to avoid delayed-ACK stalls on
    // small SOCKS5 handshake replies and WebSocket control/event frames.
    let _ = stream.set_nodelay(true);

    let expected_secret_bytes = expected_auth_secret.as_deref().map(AuthSecret::as_bytes);
    let isolation_key =
        handshake_step(negotiate_auth(&mut stream, expected_secret_bytes)).await?;
    Ok(AuthenticatedClient {
        stream,
        peer_addr,
        isolation_key,
    })
}

/// Bound a local SOCKS5 handshake step so a stalled client cannot leak tasks
/// or file descriptors indefinitely.
async fn handshake_step<T>(step: impl std::future::Future<Output = io::Result<T>>) -> io::Result<T> {
    tokio::time::timeout(SOCKS5_HANDSHAKE_TIMEOUT, step)
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "SOCKS5 handshake timed out"))?
}

/// Read the client's CONNECT request, then relay it through Tor until either
/// side ends.
pub async fn relay_socks_client(
    client_conn: AuthenticatedClient,
    client: Arc<TorClient<PreferredRuntime>>,
    isolation: Arc<IsolationRegistry>,
) -> io::Result<()> {
    let AuthenticatedClient {
        mut stream,
        peer_addr,
        isolation_key,
    } = client_conn;
    let tor_addr = handshake_step(read_connect_request(&mut stream, peer_addr)).await?;

    let connect_result = if let Some(key) = isolation_key {
        let mut prefs = StreamPrefs::new();
        prefs.set_isolation(isolation.token_for(key));
        client.connect_with_prefs(tor_addr, &prefs).await
    } else {
        client.connect(tor_addr).await
    };

    let mut tor_stream = match connect_result {
        Ok(s) => s,
        Err(e) => {
            tracing::debug!("Tor connect failed: {}", e);
            send_reply(&mut stream, SOCKS5_REP_CONN_REFUSED).await?;
            return Err(io::Error::new(
                io::ErrorKind::ConnectionRefused,
                e.to_string(),
            ));
        }
    };

    // Send success reply
    // Reply: VER | REP | RSV | ATYP | BND.ADDR | BND.PORT
    // We use 0.0.0.0:0 as the bound address since we're proxying
    send_reply(&mut stream, SOCKS5_REP_SUCCESS).await?;

    // Full-duplex bidirectional copy that preserves TCP half-close semantics
    // (client EOF propagates shutdown to Tor without truncating the response)
    // while closing completely idle streams after `SOCKS5_STREAM_IDLE_TIMEOUT`.
    if let Err(e) = proxy_bidirectional(&mut stream, &mut tor_stream).await {
        tracing::debug!("SOCKS bidirectional copy error for {}: {}", peer_addr, e);
    }

    Ok(())
}

/// Returns the credentials that select an isolated circuit, if any were sent.
async fn negotiate_auth<S>(
    stream: &mut S,
    expected_auth_secret: Option<&[u8]>,
) -> io::Result<Option<(Vec<u8>, Vec<u8>)>>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    // --- Greeting ---
    // Client sends: VER | NMETHODS | METHODS
    let mut greeting = [0u8; 2];
    stream.read_exact(&mut greeting).await?;

    if greeting[0] != SOCKS5_VERSION {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Not SOCKS5",
        ));
    }

    let nmethods = greeting[1] as usize;
    let mut methods = vec![0u8; nmethods];
    stream.read_exact(&mut methods).await?;

    // When a per-run auth secret is configured, require RFC 1929 username/password
    // auth and reject AUTH_NONE. Otherwise prefer userpass for circuit isolation
    // and fall back to no-auth for legacy callers.
    if methods.contains(&SOCKS5_AUTH_USERPASS) {
        stream.write_all(&[SOCKS5_VERSION, SOCKS5_AUTH_USERPASS]).await?;

        let mut auth_hdr = [0u8; 2];
        stream.read_exact(&mut auth_hdr).await?;
        if auth_hdr[0] != SOCKS5_USERPASS_VERSION {
            stream.write_all(&[SOCKS5_USERPASS_VERSION, 0x01]).await?;
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Invalid SOCKS5 auth version",
            ));
        }
        let ulen = auth_hdr[1] as usize;
        let mut uname = vec![0u8; ulen];
        stream.read_exact(&mut uname).await?;

        let mut plen_buf = [0u8; 1];
        stream.read_exact(&mut plen_buf).await?;
        let plen = plen_buf[0] as usize;
        let mut passwd = vec![0u8; plen];
        stream.read_exact(&mut passwd).await?;

        if let Some(secret) = expected_auth_secret {
            if !verify_auth_secret(&passwd, secret) {
                let _ = stream.write_all(&[SOCKS5_USERPASS_VERSION, 0x01]).await;
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "SOCKS5 authentication failed",
                ));
            }
        }

        stream.write_all(&[SOCKS5_USERPASS_VERSION, 0x00]).await?;
        if uname.is_empty() && passwd.is_empty() {
            Ok(None)
        } else {
            Ok(Some((uname, passwd)))
        }
    } else if expected_auth_secret.is_none() && methods.contains(&SOCKS5_AUTH_NONE) {
        stream.write_all(&[SOCKS5_VERSION, SOCKS5_AUTH_NONE]).await?;
        Ok(None)
    } else {
        // Send failure: no acceptable methods
        stream.write_all(&[SOCKS5_VERSION, 0xFF]).await?;
        Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "No acceptable auth methods",
        ))
    }
}

async fn read_connect_request<S>(stream: &mut S, peer_addr: SocketAddr) -> io::Result<TorAddr>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    // Client sends: VER | CMD | RSV | ATYP | DST.ADDR | DST.PORT
    let mut request_header = [0u8; 4];
    stream.read_exact(&mut request_header).await?;

    if request_header[0] != SOCKS5_VERSION {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Invalid SOCKS5 request version",
        ));
    }

    let cmd = request_header[1];
    let atyp = request_header[3];

    if cmd != SOCKS5_CMD_CONNECT {
        // We only support CONNECT
        send_reply(stream, SOCKS5_REP_FAILURE).await?;
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "Only CONNECT supported",
        ));
    }

    // Parse destination address directly into typed TorAddr without string formatting.
    let tor_addr_result = match atyp {
        SOCKS5_ATYP_IPV4 => {
            let mut addr = [0u8; 4];
            stream.read_exact(&mut addr).await?;
            let mut port_buf = [0u8; 2];
            stream.read_exact(&mut port_buf).await?;
            let port = u16::from_be_bytes(port_buf);
            if port == 0 {
                Err("Port 0 is not allowed".to_string())
            } else {
                (Ipv4Addr::from(addr).to_string(), port)
                    .into_tor_addr()
                    .map_err(|e| e.to_string())
            }
        }
        SOCKS5_ATYP_DOMAIN => {
            let mut len_buf = [0u8; 1];
            stream.read_exact(&mut len_buf).await?;
            let len = len_buf[0] as usize;
            let mut domain = vec![0u8; len];
            stream.read_exact(&mut domain).await?;
            let mut port_buf = [0u8; 2];
            stream.read_exact(&mut port_buf).await?;
            let port = u16::from_be_bytes(port_buf);
            build_domain_tor_addr(&domain, port)
        }
        SOCKS5_ATYP_IPV6 => {
            let mut addr = [0u8; 16];
            stream.read_exact(&mut addr).await?;
            let mut port_buf = [0u8; 2];
            stream.read_exact(&mut port_buf).await?;
            let port = u16::from_be_bytes(port_buf);
            if port == 0 {
                Err("Port 0 is not allowed".to_string())
            } else {
                (Ipv6Addr::from(addr).to_string(), port)
                    .into_tor_addr()
                    .map_err(|e| e.to_string())
            }
        }
        _ => {
            send_reply(stream, SOCKS5_REP_FAILURE).await?;
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Unsupported address type",
            ));
        }
    };

    match tor_addr_result {
        Ok(addr) => {
            tracing::debug!("SOCKS5 CONNECT from {} to {:?}", peer_addr, addr);
            Ok(addr)
        }
        Err(e) => {
            tracing::debug!("Invalid Tor address: {}", e);
            send_reply(stream, SOCKS5_REP_FAILURE).await?;
            Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!("Invalid Tor address: {}", e),
            ))
        }
    }
}

fn build_domain_tor_addr(domain: &[u8], port: u16) -> Result<TorAddr, String> {
    if domain.is_empty() || port == 0 {
        return Err("Empty domain or port 0".to_string());
    }
    let host = std::str::from_utf8(domain).map_err(|_| "Non-UTF8 domain".to_string())?;
    if host.bytes().any(|b| b.is_ascii_control() || b.is_ascii_whitespace() || b == b':') {
        return Err("Invalid characters in domain".to_string());
    }
    (host, port).into_tor_addr().map_err(|e| e.to_string())
}

struct ActivityTracked<'a, T: ?Sized> {
    inner: &'a mut T,
    start: tokio::time::Instant,
    last_activity_ns: &'a AtomicU64,
}

impl<'a, T: ?Sized> ActivityTracked<'a, T> {
    fn record_activity(&self) {
        let elapsed = tokio::time::Instant::now()
            .saturating_duration_since(self.start)
            .as_nanos()
            .min(u64::MAX as u128) as u64;
        self.last_activity_ns.fetch_max(elapsed, Ordering::Release);
    }
}

impl<'a, T: AsyncRead + Unpin + ?Sized> AsyncRead for ActivityTracked<'a, T> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let before = buf.filled().len();
        let res = Pin::new(&mut *self.inner).poll_read(cx, buf);
        if matches!(res, Poll::Ready(Ok(()))) && buf.filled().len() > before {
            self.record_activity();
        }
        res
    }
}

impl<'a, T: AsyncWrite + Unpin + ?Sized> AsyncWrite for ActivityTracked<'a, T> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        let res = Pin::new(&mut *self.inner).poll_write(cx, buf);
        if let Poll::Ready(Ok(n)) = res {
            if n > 0 {
                self.record_activity();
            }
        }
        res
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut *self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut *self.inner).poll_shutdown(cx)
    }
}

async fn wait_for_idle(
    start: tokio::time::Instant,
    last_activity_ns: &AtomicU64,
    idle_timeout: Duration,
) {
    let mut deadline = start + idle_timeout;
    loop {
        tokio::time::sleep_until(deadline).await;
        let last_ns = last_activity_ns.load(Ordering::Acquire);
        let next_deadline = start + Duration::from_nanos(last_ns) + idle_timeout;
        if tokio::time::Instant::now() >= next_deadline {
            return;
        }
        deadline = next_deadline;
    }
}

async fn proxy_bidirectional<A, B>(a: &mut A, b: &mut B) -> io::Result<(u64, u64)>
where
    A: AsyncRead + AsyncWrite + Unpin + ?Sized,
    B: AsyncRead + AsyncWrite + Unpin + ?Sized,
{
    proxy_bidirectional_with_timeout(a, b, SOCKS5_STREAM_IDLE_TIMEOUT).await
}

async fn proxy_bidirectional_with_timeout<A, B>(
    a: &mut A,
    b: &mut B,
    idle_timeout: Duration,
) -> io::Result<(u64, u64)>
where
    A: AsyncRead + AsyncWrite + Unpin + ?Sized,
    B: AsyncRead + AsyncWrite + Unpin + ?Sized,
{
    let start = tokio::time::Instant::now();
    let last_activity_ns = AtomicU64::new(0);
    let mut tracked_a = ActivityTracked {
        inner: a,
        start,
        last_activity_ns: &last_activity_ns,
    };
    let mut tracked_b = ActivityTracked {
        inner: b,
        start,
        last_activity_ns: &last_activity_ns,
    };

    tokio::select! {
        biased;
        res = tokio::io::copy_bidirectional(&mut tracked_a, &mut tracked_b) => res,
        _ = wait_for_idle(start, &last_activity_ns, idle_timeout) => {
            Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "SOCKS5 stream idle timeout",
            ))
        }
    }
}

async fn send_reply<S>(stream: &mut S, rep: u8) -> io::Result<()>
where
    S: AsyncWrite + Unpin,
{
    let reply = [
        SOCKS5_VERSION,
        rep,
        0x00, // RSV
        SOCKS5_ATYP_IPV4,
        0, 0, 0, 0, // BND.ADDR
        0, 0, // BND.PORT
    ];
    stream.write_all(&reply).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn proxy_bidirectional_preserves_response_after_client_half_close() {
        let (mut client_end, mut proxy_client) = tokio::io::duplex(256);
        let (mut proxy_remote, mut remote_end) = tokio::io::duplex(256);

        let proxy = tokio::spawn(async move {
            proxy_bidirectional(&mut proxy_client, &mut proxy_remote).await
        });

        // Client sends request and half-closes its write side before server replies.
        client_end.write_all(b"GET / HTTP/1.0\r\n\r\n").await.unwrap();
        client_end.shutdown().await.unwrap();

        // Remote reads until EOF, then writes the full response.
        let mut req = Vec::new();
        remote_end.read_to_end(&mut req).await.unwrap();
        assert_eq!(req, b"GET / HTTP/1.0\r\n\r\n");

        remote_end.write_all(b"HTTP/1.0 200 OK\r\n\r\nhello").await.unwrap();
        remote_end.shutdown().await.unwrap();

        // Client must still receive the entire response after half-closing.
        let mut resp = Vec::new();
        client_end.read_to_end(&mut resp).await.unwrap();
        assert_eq!(resp, b"HTTP/1.0 200 OK\r\n\r\nhello");

        let (c_to_r, r_to_c) = proxy.await.unwrap().unwrap();
        assert_eq!(c_to_r, 18);
        assert_eq!(r_to_c, 24);
    }

    #[tokio::test]
    async fn proxy_bidirectional_idle_timeout_closes_wedged_stream() {
        let (_client_end, mut proxy_client) = tokio::io::duplex(256);
        let (_remote_end, mut proxy_remote) = tokio::io::duplex(256);

        let start = std::time::Instant::now();
        let err = proxy_bidirectional_with_timeout(
            &mut proxy_client,
            &mut proxy_remote,
            Duration::from_millis(60),
        )
        .await
        .unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::TimedOut);
        assert!(
            start.elapsed() < Duration::from_secs(2),
            "idle timeout should fire promptly"
        );
    }

    #[tokio::test]
    async fn proxy_bidirectional_active_traffic_resets_idle_deadline() {
        let (mut client_end, mut proxy_client) = tokio::io::duplex(256);
        let (mut proxy_remote, mut remote_end) = tokio::io::duplex(256);

        let proxy = tokio::spawn(async move {
            proxy_bidirectional_with_timeout(
                &mut proxy_client,
                &mut proxy_remote,
                Duration::from_millis(120),
            )
            .await
        });

        // Exchange frames every 40ms across 6 rounds (~240ms total, 2x the 120ms
        // idle timeout) in both directions: stream must stay alive and complete cleanly.
        for round in 0..6u8 {
            tokio::time::sleep(Duration::from_millis(40)).await;
            let ping = [b'p', round];
            client_end.write_all(&ping).await.unwrap();
            let mut got_ping = [0u8; 2];
            remote_end.read_exact(&mut got_ping).await.unwrap();
            assert_eq!(got_ping, ping);

            let pong = [b'q', round];
            remote_end.write_all(&pong).await.unwrap();
            let mut got_pong = [0u8; 2];
            client_end.read_exact(&mut got_pong).await.unwrap();
            assert_eq!(got_pong, pong);
        }

        client_end.shutdown().await.unwrap();
        remote_end.shutdown().await.unwrap();
        let (c_to_r, r_to_c) = proxy.await.unwrap().unwrap();
        assert_eq!(c_to_r, 12);
        assert_eq!(r_to_c, 12);
    }

    #[test]
    fn build_domain_tor_addr_validates_host_and_port() {
        assert!(build_domain_tor_addr(b"relay.damus.io", 443).is_ok());
        assert!(build_domain_tor_addr(b"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.onion", 443).is_ok());
        assert!(build_domain_tor_addr(b"", 443).is_err());
        assert!(build_domain_tor_addr(b"relay.damus.io", 0).is_err());
        assert!(build_domain_tor_addr(b"evil.com:80", 443).is_err());
        assert!(build_domain_tor_addr(b"bad host", 443).is_err());
        assert!(build_domain_tor_addr(b"\xff\xfe", 443).is_err());
    }

    #[test]
    fn verify_auth_secret_matches_exact_or_colon_prefixed_only() {
        let secret = b"0123456789abcdef0123456789abcdef";
        assert!(verify_auth_secret(secret, secret));
        assert!(verify_auth_secret(
            b"0123456789abcdef0123456789abcdef:epoch-nonce-1",
            secret
        ));
        assert!(!verify_auth_secret(
            b"0123456789abcdef0123456789abcdefX:epoch",
            secret
        ));
        assert!(!verify_auth_secret(
            b"0123456789abcdef0123456789abcde0:epoch",
            secret
        ));
        assert!(!verify_auth_secret(b"short", secret));
        assert!(!verify_auth_secret(b"", secret));
        assert!(!verify_auth_secret(secret, b""));
    }

    #[tokio::test]
    async fn socks5_handshake_rejects_port_zero_with_failure_reply() {
        let (mut client_end, mut server_end) = tokio::io::duplex(256);
        let peer: SocketAddr = "127.0.0.1:50000".parse().unwrap();

        let server = tokio::spawn(async move {
            read_connect_request(&mut server_end, peer).await
        });

        // CONNECT 127.0.0.1:0 -> must fail with SOCKS5_REP_FAILURE
        client_end
            .write_all(&[SOCKS5_VERSION, SOCKS5_CMD_CONNECT, 0, SOCKS5_ATYP_IPV4, 1, 2, 3, 4, 0, 0])
            .await
            .unwrap();
        let mut reply = [0u8; 10];
        client_end.read_exact(&mut reply).await.unwrap();
        assert_eq!(reply[1], SOCKS5_REP_FAILURE);

        let err = server.await.unwrap().unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidInput);
    }

    #[tokio::test]
    async fn socks5_userpass_extracts_isolation_key_and_registry_isolates_distinct_keys() {
        let (mut client_end, mut server_end) = tokio::io::duplex(256);
        let peer: SocketAddr = "127.0.0.1:50001".parse().unwrap();

        let server = tokio::spawn(async move {
            let key = negotiate_auth(&mut server_end, None).await?;
            read_connect_request(&mut server_end, peer).await?;
            io::Result::Ok(key)
        });

        // Offer both no-auth and RFC 1929 userpass -> server prefers userpass.
        client_end
            .write_all(&[SOCKS5_VERSION, 2, SOCKS5_AUTH_NONE, SOCKS5_AUTH_USERPASS])
            .await
            .unwrap();
        let mut method_reply = [0u8; 2];
        client_end.read_exact(&mut method_reply).await.unwrap();
        assert_eq!(method_reply, [SOCKS5_VERSION, SOCKS5_AUTH_USERPASS]);

        // Send RFC 1929 credentials: user="geo:9q8yy", pass="s1"
        let mut auth = vec![SOCKS5_USERPASS_VERSION, 9];
        auth.extend_from_slice(b"geo:9q8yy");
        auth.push(2);
        auth.extend_from_slice(b"s1");
        client_end.write_all(&auth).await.unwrap();

        let mut auth_reply = [0u8; 2];
        client_end.read_exact(&mut auth_reply).await.unwrap();
        assert_eq!(auth_reply, [SOCKS5_USERPASS_VERSION, 0x00]);

        // CONNECT relay.damus.io:443
        let host = b"relay.damus.io";
        let mut req = vec![SOCKS5_VERSION, SOCKS5_CMD_CONNECT, 0, SOCKS5_ATYP_DOMAIN, host.len() as u8];
        req.extend_from_slice(host);
        req.extend_from_slice(&443u16.to_be_bytes());
        client_end.write_all(&req).await.unwrap();

        let isolation_key = server.await.unwrap().unwrap();
        assert_eq!(isolation_key, Some((b"geo:9q8yy".to_vec(), b"s1".to_vec())));

        let registry = IsolationRegistry::new();
        let t1 = registry.token_for((b"geo:9q8yy".to_vec(), b"s1".to_vec()));
        let t2 = registry.token_for((b"geo:9q8yy".to_vec(), b"s1".to_vec()));
        let t3 = registry.token_for((b"dm".to_vec(), b"s1".to_vec()));
        assert_eq!(t1, t2);
        assert_ne!(t1, t3);
    }

    #[tokio::test]
    async fn socks5_auth_secret_rejects_no_auth_and_wrong_secret_and_accepts_valid_prefix() {
        let secret = b"deadbeefcafebabe0011223344556677";
        let peer: SocketAddr = "127.0.0.1:50002".parse().unwrap();

        // 1. AUTH_NONE only must be rejected with 0xFF.
        {
            let (mut client_end, mut server_end) = tokio::io::duplex(256);
            let server = tokio::spawn(async move {
                negotiate_auth(&mut server_end, Some(secret)).await
            });
            client_end
                .write_all(&[SOCKS5_VERSION, 1, SOCKS5_AUTH_NONE])
                .await
                .unwrap();
            let mut reply = [0u8; 2];
            client_end.read_exact(&mut reply).await.unwrap();
            assert_eq!(reply, [SOCKS5_VERSION, 0xFF]);
            let err = server.await.unwrap().unwrap_err();
            assert_eq!(err.kind(), io::ErrorKind::PermissionDenied);
        }

        // 2. Wrong RFC 1929 password must be rejected with [0x01, 0x01].
        {
            let (mut client_end, mut server_end) = tokio::io::duplex(256);
            let server = tokio::spawn(async move {
                negotiate_auth(&mut server_end, Some(secret)).await
            });
            client_end
                .write_all(&[SOCKS5_VERSION, 2, SOCKS5_AUTH_NONE, SOCKS5_AUTH_USERPASS])
                .await
                .unwrap();
            let mut method_reply = [0u8; 2];
            client_end.read_exact(&mut method_reply).await.unwrap();
            assert_eq!(method_reply, [SOCKS5_VERSION, SOCKS5_AUTH_USERPASS]);

            let user = b"nostr-dm";
            let bad_pass = b"wrongsecret:epoch1";
            let mut auth = vec![SOCKS5_USERPASS_VERSION, user.len() as u8];
            auth.extend_from_slice(user);
            auth.push(bad_pass.len() as u8);
            auth.extend_from_slice(bad_pass);
            client_end.write_all(&auth).await.unwrap();

            let mut auth_reply = [0u8; 2];
            client_end.read_exact(&mut auth_reply).await.unwrap();
            assert_eq!(auth_reply, [SOCKS5_USERPASS_VERSION, 0x01]);
            let err = server.await.unwrap().unwrap_err();
            assert_eq!(err.kind(), io::ErrorKind::PermissionDenied);
        }

        // 3. Valid `<secret>:<nonce>` succeeds and preserves distinct isolation keys.
        {
            let (mut client_end, mut server_end) = tokio::io::duplex(256);
            let server = tokio::spawn(async move {
                let key = negotiate_auth(&mut server_end, Some(secret)).await?;
                read_connect_request(&mut server_end, peer).await?;
                io::Result::Ok(key)
            });
            client_end
                .write_all(&[SOCKS5_VERSION, 2, SOCKS5_AUTH_NONE, SOCKS5_AUTH_USERPASS])
                .await
                .unwrap();
            let mut method_reply = [0u8; 2];
            client_end.read_exact(&mut method_reply).await.unwrap();
            assert_eq!(method_reply, [SOCKS5_VERSION, SOCKS5_AUTH_USERPASS]);

            let user = b"nostr-dm";
            let pass = b"deadbeefcafebabe0011223344556677:epoch-1";
            let mut auth = vec![SOCKS5_USERPASS_VERSION, user.len() as u8];
            auth.extend_from_slice(user);
            auth.push(pass.len() as u8);
            auth.extend_from_slice(pass);
            client_end.write_all(&auth).await.unwrap();

            let mut auth_reply = [0u8; 2];
            client_end.read_exact(&mut auth_reply).await.unwrap();
            assert_eq!(auth_reply, [SOCKS5_USERPASS_VERSION, 0x00]);

            let host = b"relay.damus.io";
            let mut req = vec![
                SOCKS5_VERSION,
                SOCKS5_CMD_CONNECT,
                0,
                SOCKS5_ATYP_DOMAIN,
                host.len() as u8,
            ];
            req.extend_from_slice(host);
            req.extend_from_slice(&443u16.to_be_bytes());
            client_end.write_all(&req).await.unwrap();

            let isolation_key = server.await.unwrap().unwrap();
            assert_eq!(isolation_key, Some((user.to_vec(), pass.to_vec())));

            let registry = IsolationRegistry::new();
            let dm_t1 = registry.token_for((user.to_vec(), pass.to_vec()));
            let dm_t2 = registry.token_for((user.to_vec(), pass.to_vec()));
            let dm_rot = registry.token_for((
                user.to_vec(),
                b"deadbeefcafebabe0011223344556677:epoch-1-1".to_vec(),
            ));
            let geo_t = registry.token_for((b"nostr-geo:9q8yy".to_vec(), pass.to_vec()));
            assert_eq!(dm_t1, dm_t2);
            assert_ne!(dm_t1, dm_rot);
            assert_ne!(dm_t1, geo_t);
        }
    }

    #[test]
    fn isolation_registry_lru_evicts_only_oldest_unused_entry_at_capacity() {
        let registry = IsolationRegistry::new();
        let mut initial_tokens = Vec::with_capacity(MAX_ISOLATION_TOKENS);
        for i in 0..MAX_ISOLATION_TOKENS {
            let key = (format!("ctx-{i}").into_bytes(), b"epoch".to_vec());
            initial_tokens.push(registry.token_for(key));
        }

        // Refresh ctx-0 so ctx-1 becomes the least-recently-used key.
        let refreshed_0 = registry.token_for((b"ctx-0".to_vec(), b"epoch".to_vec()));
        assert_eq!(refreshed_0, initial_tokens[0]);

        // Inserting one more key past MAX_ISOLATION_TOKENS must evict ONLY ctx-1.
        let extra = registry.token_for((b"ctx-extra".to_vec(), b"epoch".to_vec()));
        assert_ne!(extra, initial_tokens[0]);

        // ctx-0 and ctx-2..255 must still return their exact original tokens!
        assert_eq!(
            registry.token_for((b"ctx-0".to_vec(), b"epoch".to_vec())),
            initial_tokens[0]
        );
        for i in 2..MAX_ISOLATION_TOKENS {
            let key = (format!("ctx-{i}").into_bytes(), b"epoch".to_vec());
            assert_eq!(
                registry.token_for(key),
                initial_tokens[i],
                "recently used key ctx-{i} should not have been evicted"
            );
        }

        // ctx-1 was evicted, so requesting it now allocates a brand-new IsolationToken.
        let recreated_1 = registry.token_for((b"ctx-1".to_vec(), b"epoch".to_vec()));
        assert_ne!(recreated_1, initial_tokens[1]);
    }
}
