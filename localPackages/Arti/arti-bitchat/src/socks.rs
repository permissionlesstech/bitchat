//! SOCKS5 protocol handler for Arti
//!
//! Implements a minimal SOCKS5 server that forwards connections through Tor.

use std::collections::HashMap;
use std::future::Future;
use std::io;
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use arti_client::{IntoTorAddr, IsolationToken, StreamPrefs, TorAddr, TorClient};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::watch;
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
const MAX_ISOLATION_TOKENS: usize = 256;

/// Maps SOCKS5 RFC 1929 `(username, password)` credentials to Arti circuit
/// `IsolationToken`s so callers can isolate Tor circuits per context (e.g. DM
/// vs geohash vs Blossom vs directory) via standard `CFNetwork` SOCKS auth.
#[derive(Default)]
pub struct IsolationRegistry {
    tokens: Mutex<HashMap<(Vec<u8>, Vec<u8>), IsolationToken>>,
}

impl IsolationRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    fn token_for(&self, key: (Vec<u8>, Vec<u8>)) -> IsolationToken {
        let Ok(mut map) = self.tokens.lock() else {
            return IsolationToken::new();
        };
        if let Some(existing) = map.get(&key) {
            return *existing;
        }
        if map.len() >= MAX_ISOLATION_TOKENS {
            map.clear();
        }
        let token = IsolationToken::new();
        map.insert(key, token);
        token
    }
}

#[derive(Debug)]
struct ParsedSocksRequest {
    tor_addr: TorAddr,
    isolation_key: Option<(Vec<u8>, Vec<u8>)>,
}

/// Handle a single SOCKS5 connection, cancelling promptly when `shutdown` signals.
pub async fn handle_socks_connection(
    mut stream: TcpStream,
    peer_addr: SocketAddr,
    client: Arc<TorClient<PreferredRuntime>>,
    isolation: Arc<IsolationRegistry>,
    shutdown: watch::Receiver<bool>,
) -> io::Result<()> {
    // Disable Nagle on the local loopback socket to avoid delayed-ACK stalls on
    // small SOCKS5 handshake replies and WebSocket control/event frames.
    let _ = stream.set_nodelay(true);

    run_socks_session(
        &mut stream,
        peer_addr,
        &isolation,
        shutdown,
        move |tor_addr, token| async move {
            if let Some(token) = token {
                let mut prefs = StreamPrefs::new();
                prefs.set_isolation(token);
                client
                    .connect_with_prefs(tor_addr, &prefs)
                    .await
                    .map_err(|e| e.to_string())
            } else {
                client.connect(tor_addr).await.map_err(|e| e.to_string())
            }
        },
    )
    .await
}

async fn wait_for_shutdown(shutdown: &mut watch::Receiver<bool>) {
    let _ = shutdown.wait_for(|shutting_down| *shutting_down).await;
}

async fn run_socks_session<S, C, Fut, T>(
    stream: &mut S,
    peer_addr: SocketAddr,
    isolation: &IsolationRegistry,
    mut shutdown: watch::Receiver<bool>,
    connect_fn: C,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin,
    T: AsyncRead + AsyncWrite + Unpin,
    C: FnOnce(TorAddr, Option<IsolationToken>) -> Fut,
    Fut: Future<Output = Result<T, String>>,
{
    tokio::select! {
        biased;
        _ = wait_for_shutdown(&mut shutdown) => {
            tracing::debug!("SOCKS connection from {} cancelled by shutdown", peer_addr);
            Ok(())
        }
        res = run_socks_session_inner(stream, peer_addr, isolation, connect_fn) => res,
    }
}

async fn run_socks_session_inner<S, C, Fut, T>(
    stream: &mut S,
    peer_addr: SocketAddr,
    isolation: &IsolationRegistry,
    connect_fn: C,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin,
    T: AsyncRead + AsyncWrite + Unpin,
    C: FnOnce(TorAddr, Option<IsolationToken>) -> Fut,
    Fut: Future<Output = Result<T, String>>,
{
    // Bound the local SOCKS5 greeting + request handshake so a stalled client
    // cannot leak tasks or file descriptors indefinitely.
    let parsed = tokio::time::timeout(
        SOCKS5_HANDSHAKE_TIMEOUT,
        read_socks5_request(stream, peer_addr),
    )
    .await
    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "SOCKS5 handshake timed out"))??;

    let token = parsed.isolation_key.map(|key| isolation.token_for(key));
    let mut tor_stream = match connect_fn(parsed.tor_addr, token).await {
        Ok(s) => s,
        Err(e) => {
            tracing::debug!("Tor connect failed: {}", e);
            send_reply(stream, SOCKS5_REP_CONN_REFUSED).await?;
            return Err(io::Error::new(io::ErrorKind::ConnectionRefused, e));
        }
    };

    // Send success reply
    // Reply: VER | REP | RSV | ATYP | BND.ADDR | BND.PORT
    // We use 0.0.0.0:0 as the bound address since we're proxying
    send_reply(stream, SOCKS5_REP_SUCCESS).await?;

    // Full-duplex bidirectional copy that preserves TCP half-close semantics
    // (client EOF propagates shutdown to Tor without truncating the response).
    if let Err(e) = proxy_bidirectional(stream, &mut tor_stream).await {
        tracing::debug!("SOCKS bidirectional copy error for {}: {}", peer_addr, e);
    }

    Ok(())
}

async fn read_socks5_request<S>(stream: &mut S, peer_addr: SocketAddr) -> io::Result<ParsedSocksRequest>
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

    // Prefer RFC 1929 username/password when offered so callers can pass
    // per-context circuit isolation tokens; fall back to no-auth.
    let isolation_key = if methods.contains(&SOCKS5_AUTH_USERPASS) {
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

        stream.write_all(&[SOCKS5_USERPASS_VERSION, 0x00]).await?;
        if uname.is_empty() && passwd.is_empty() {
            None
        } else {
            Some((uname, passwd))
        }
    } else if methods.contains(&SOCKS5_AUTH_NONE) {
        stream.write_all(&[SOCKS5_VERSION, SOCKS5_AUTH_NONE]).await?;
        None
    } else {
        // Send failure: no acceptable methods
        stream.write_all(&[SOCKS5_VERSION, 0xFF]).await?;
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "No acceptable auth methods",
        ));
    };

    // --- Request ---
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
            Ok(ParsedSocksRequest {
                tor_addr: addr,
                isolation_key,
            })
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

async fn proxy_bidirectional<A, B>(a: &mut A, b: &mut B) -> io::Result<(u64, u64)>
where
    A: AsyncRead + AsyncWrite + Unpin + ?Sized,
    B: AsyncRead + AsyncWrite + Unpin + ?Sized,
{
    tokio::io::copy_bidirectional(a, b).await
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

    #[tokio::test]
    async fn socks5_handshake_rejects_port_zero_with_failure_reply() {
        let (mut client_end, mut server_end) = tokio::io::duplex(256);
        let peer: SocketAddr = "127.0.0.1:50000".parse().unwrap();

        let server = tokio::spawn(async move {
            read_socks5_request(&mut server_end, peer).await
        });

        client_end.write_all(&[SOCKS5_VERSION, 1, SOCKS5_AUTH_NONE]).await.unwrap();
        let mut method_reply = [0u8; 2];
        client_end.read_exact(&mut method_reply).await.unwrap();
        assert_eq!(method_reply, [SOCKS5_VERSION, SOCKS5_AUTH_NONE]);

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
            read_socks5_request(&mut server_end, peer).await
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

        let parsed = server.await.unwrap().unwrap();
        assert_eq!(parsed.isolation_key, Some((b"geo:9q8yy".to_vec(), b"s1".to_vec())));

        let registry = IsolationRegistry::new();
        let t1 = registry.token_for((b"geo:9q8yy".to_vec(), b"s1".to_vec()));
        let t2 = registry.token_for((b"geo:9q8yy".to_vec(), b"s1".to_vec()));
        let t3 = registry.token_for((b"dm".to_vec(), b"s1".to_vec()));
        assert_eq!(t1, t2);
        assert_ne!(t1, t3);
    }

    async fn perform_noauth_connect(client_end: &mut tokio::io::DuplexStream) {
        client_end
            .write_all(&[SOCKS5_VERSION, 1, SOCKS5_AUTH_NONE])
            .await
            .unwrap();
        let mut method_reply = [0u8; 2];
        client_end.read_exact(&mut method_reply).await.unwrap();
        assert_eq!(method_reply, [SOCKS5_VERSION, SOCKS5_AUTH_NONE]);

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
    }

    #[tokio::test]
    async fn socks_session_cancels_during_handshake_on_shutdown() {
        let (_client_end, mut server_end) = tokio::io::duplex(256);
        let peer: SocketAddr = "127.0.0.1:50002".parse().unwrap();
        let isolation = IsolationRegistry::new();
        let (shutdown_tx, shutdown_rx) = watch::channel(false);

        let task = tokio::spawn(async move {
            run_socks_session(&mut server_end, peer, &isolation, shutdown_rx, |_, _| async {
                Ok::<tokio::io::DuplexStream, String>(tokio::io::duplex(64).0)
            })
            .await
        });

        tokio::task::yield_now().await;
        shutdown_tx.send(true).unwrap();
        let res = tokio::time::timeout(Duration::from_secs(1), task)
            .await
            .expect("shutdown must cancel parked handshake immediately")
            .unwrap();
        assert!(res.is_ok());
    }

    #[tokio::test]
    async fn socks_session_cancels_during_connect_and_drops_captured_resource() {
        let (mut client_end, mut server_end) = tokio::io::duplex(256);
        let peer: SocketAddr = "127.0.0.1:50003".parse().unwrap();
        let isolation = IsolationRegistry::new();
        let (shutdown_tx, shutdown_rx) = watch::channel(false);

        let resource = Arc::new(());
        let weak_resource = Arc::downgrade(&resource);
        let connect_entered = Arc::new(tokio::sync::Notify::new());
        let connect_entered_task = connect_entered.clone();

        let task = tokio::spawn(async move {
            run_socks_session(
                &mut server_end,
                peer,
                &isolation,
                shutdown_rx,
                move |_, _| async move {
                    let _held = resource;
                    connect_entered_task.notify_one();
                    std::future::pending::<Result<tokio::io::DuplexStream, String>>().await
                },
            )
            .await
        });

        perform_noauth_connect(&mut client_end).await;
        connect_entered.notified().await;
        assert!(weak_resource.upgrade().is_some());

        shutdown_tx.send(true).unwrap();
        let res = tokio::time::timeout(Duration::from_secs(1), task)
            .await
            .expect("shutdown must cancel parked connect immediately")
            .unwrap();
        assert!(res.is_ok());
        assert!(weak_resource.upgrade().is_none());
    }

    #[tokio::test]
    async fn socks_session_cancels_during_proxy_bidirectional_and_closes_stream() {
        let (mut client_end, mut server_end) = tokio::io::duplex(256);
        let peer: SocketAddr = "127.0.0.1:50004".parse().unwrap();
        let isolation = IsolationRegistry::new();
        let (shutdown_tx, shutdown_rx) = watch::channel(false);

        let (proxy_remote, _remote_end) = tokio::io::duplex(256);
        let mut opt_remote = Some(proxy_remote);

        let task = tokio::spawn(async move {
            run_socks_session(&mut server_end, peer, &isolation, shutdown_rx, move |_, _| {
                let remote = opt_remote.take().unwrap();
                async move { Ok::<_, String>(remote) }
            })
            .await
        });

        perform_noauth_connect(&mut client_end).await;
        let mut reply = [0u8; 10];
        client_end.read_exact(&mut reply).await.unwrap();
        assert_eq!(reply[1], SOCKS5_REP_SUCCESS);

        shutdown_tx.send(true).unwrap();
        let res = tokio::time::timeout(Duration::from_secs(1), task)
            .await
            .expect("shutdown must cancel parked copy_bidirectional immediately")
            .unwrap();
        assert!(res.is_ok());

        // Dropping server_end closes the loopback side so the client observes EOF.
        let mut buf = [0u8; 8];
        let n = tokio::time::timeout(Duration::from_secs(1), client_end.read(&mut buf))
            .await
            .expect("client must observe EOF after shutdown")
            .unwrap();
        assert_eq!(n, 0);
    }

    #[tokio::test]
    async fn socks_session_exits_immediately_when_shutdown_already_signalled() {
        let (_client_end, mut server_end) = tokio::io::duplex(256);
        let peer: SocketAddr = "127.0.0.1:50005".parse().unwrap();
        let isolation = IsolationRegistry::new();
        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        shutdown_tx.send(true).unwrap();

        let res = tokio::time::timeout(
            Duration::from_secs(1),
            run_socks_session(&mut server_end, peer, &isolation, shutdown_rx, |_, _| async {
                panic!("connect_fn must not run when already shutting down");
                #[allow(unreachable_code)]
                Ok::<tokio::io::DuplexStream, String>(tokio::io::duplex(64).0)
            }),
        )
        .await
        .expect("already-signalled shutdown must return immediately");
        assert!(res.is_ok());
    }
}
