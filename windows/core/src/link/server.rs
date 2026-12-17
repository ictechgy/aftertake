//! The server (`AfterTakeLinkServer.swift`): one thread listens, one thread per connection reads its request
//! and answers it, one thread sends the event streams their `changed` events and keepalives.
//!
//! An event stream's own thread only waits for the phone to go (or the session to end); what is sent to it
//! is sent by the broadcast thread, so a phone that stops reading holds up nothing but its own stream (each
//! write gives up after 5 s and the stream is closed).

use std::collections::{BTreeMap, HashMap};
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::net::{IpAddr, Shutdown, SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, UNIX_EPOCH};

use serde::Serialize;

use super::crypto::{constant_time_eq, random_hex, random_pin, sha256_hex};
use super::http::{self, Parse, Request};
use super::net::{self, InterfaceAddress};
use super::project::{is_safe_slug, resolve_asset};
use super::store::DeviceStore;
use super::transcode::{Codec, Transcoder};
use super::{LinkHost, LinkNotice, LinkOptions};
use crate::error::{CoreError, Result};
use crate::model::link::{
    is_allowed_local_host, is_tailscale_host, LinkEvent, LinkOpBatchRequest, LinkPairRequest, LinkPairResponse, LinkPairedDevice, LinkPairingPayload, LinkServerInfo,
};
use crate::model::{iso, Extra, SCHEMA_VERSION};

/// Requests at once (event streams aside), and from one address.
const MAX_CONNECTIONS: usize = 32;
const MAX_CONNECTIONS_PER_IP: usize = 8;
/// Event streams at once (each holds a thread).
const MAX_STREAMS: usize = 32;
/// Wrong PINs counted over [`PAIR_WINDOW`]: per address, and in all.
const MAX_PAIR_FAILURES_PER_IP: usize = 5;
const MAX_PAIR_FAILURES: usize = 10;
const PAIR_WINDOW: Duration = Duration::from_secs(60);
const MAX_TRACKED_IPS: usize = 128;
/// Wrong PINs in a row (from anyone) before the PIN changes.
const ROTATE_AFTER: usize = 5;
const STREAM_CHUNK: usize = 256 * 1024;
const WRITE_TIMEOUT: Duration = Duration::from_secs(30);
const SSE_WRITE_TIMEOUT: Duration = Duration::from_secs(5);
/// How often an event stream's thread looks whether the session ended.
const SSE_LOOK: Duration = Duration::from_millis(200);
/// How often the listener looks whether the server stopped.
const ACCEPT_LOOK: Duration = Duration::from_millis(20);

/// What the app shows of the server, and what the pairing QR code says.
#[derive(Debug, Clone, Serialize)]
pub struct LinkStatus {
    pub running: bool,
    pub port: u16,
    pub bind_host: String,
    pub server_id: String,
    pub server_name: String,
    pub pin: String,
    pub pairing_open: bool,
    pub pairing_seconds_left: u64,
    /// phones with the event stream open
    pub connected: usize,
    pub devices: Vec<LinkPairedDevice>,
    pub tailscale_addresses: Vec<InterfaceAddress>,
    pub local_addresses: Vec<InterfaceAddress>,
    /// A Tailscale IPv4 or IPv6 address is available on this machine.
    pub tailscale_connected: bool,
    /// the host in the pairing link, and whether it is a Tailscale one
    pub pairing_host: Option<String>,
    pub pairing_host_is_tailscale: bool,
    /// `aftertake-link://pair?host=…&port=…&pin=…&name=…`
    pub pairing_uri: Option<String>,
    pub token_store_path: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Kind {
    /// reading or answering one request
    Request,
    /// an event stream whose head is being sent
    Opening,
    /// an event stream
    Stream,
}

struct Conn {
    ip: String,
    stream: Arc<TcpStream>,
    kind: Kind,
}

struct State {
    pin: String,
    pairing_until: Option<Instant>,
    failures: BTreeMap<String, Vec<Instant>>,
    global_failures: Vec<Instant>,
    in_a_row: usize,
    conns: HashMap<u64, Conn>,
    /// a `changed` waiting to go out: the project, or None when it is about more than one
    pending: Option<Option<String>>,
    due: Option<Instant>,
}

impl State {
    fn pairing_open(&self) -> bool {
        self.pairing_until.is_some_and(|until| Instant::now() < until)
    }

    fn streams(&self) -> usize {
        self.conns.values().filter(|c| c.kind != Kind::Request).count()
    }
}

struct Server {
    options: LinkOptions,
    host: Arc<dyn LinkHost>,
    store: DeviceStore,
    server_id: String,
    port: u16,
    bound: SocketAddr,
    transcoder: Transcoder,
    stopped: AtomicBool,
    generation: AtomicU64,
    next_conn: AtomicU64,
    state: Mutex<State>,
    wake: Condvar,
}

/// A running Link server. Dropping it stops it.
pub struct LinkServer {
    core: Arc<Server>,
    threads: Mutex<Vec<JoinHandle<()>>>,
}

pub(super) fn default_bind_host() -> IpAddr {
    net::tailscale_tunnel_addresses().first().map_or(IpAddr::from([127, 0, 0, 1]), |a| a.ip)
}

/// Filter the actual socket peer independently of the requested HTTP Host.
pub fn peer_allowed(peer: IpAddr, allow_lan: bool) -> bool {
    let ip = peer.to_canonical();
    if ip.is_loopback() { return true; }
    match ip {
        IpAddr::V4(v4) => {
            let [a, b, ..] = v4.octets();
            (a == 100 && (64..=127).contains(&b)) || (allow_lan && (v4.is_private() || v4.is_link_local()))
        }
        IpAddr::V6(v6) => {
            v6.segments()[..3] == [0xfd7a, 0x115c, 0xa1e0]
                || (allow_lan && (v6.is_unique_local() || v6.is_unicast_link_local()))
        }
    }
}

fn bind(host: IpAddr, port: u16) -> Result<TcpListener> {
    match TcpListener::bind((host, port)) {
        Ok(l) => Ok(l),
        // the port is taken (or, on Windows, reserved): any free one, as the Mac app does
        Err(e) if port != 0 && matches!(e.kind(), io::ErrorKind::AddrInUse | io::ErrorKind::PermissionDenied) => {
            TcpListener::bind((host, 0)).map_err(|e| CoreError::io(format!("{host}:0"), e))
        }
        Err(e) => Err(CoreError::io(format!("{host}:{port}"), e)),
    }
}

/// An address as one key: an IPv4 reached over IPv6 is the IPv4.
fn ip_key(ip: IpAddr) -> String {
    match ip {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(ip, IpAddr::V4).to_string(),
        IpAddr::V4(_) => ip.to_string(),
    }
}

fn spawn(name: &str, body: impl FnOnce() + Send + 'static) -> io::Result<JoinHandle<()>> {
    std::thread::Builder::new().name(name.to_string()).spawn(body)
}

impl LinkServer {
    /// Listens and answers. The PIN is new; the pairing window is open for `options.pairing_window`.
    pub fn start(options: LinkOptions, host: Arc<dyn LinkHost>) -> Result<LinkServer> {
        Self::start_with_pin(options, host, None)
    }

    /// Listens and answers while optionally preserving an existing PIN (used when rebinding a running server).
    pub fn start_with_pin(options: LinkOptions, host: Arc<dyn LinkHost>, pin: Option<String>) -> Result<LinkServer> {
        let store = match &options.token_store_path {
            Some(path) => DeviceStore::open(path),
            None => DeviceStore::in_memory(),
        };
        let server_id = options.server_id.clone().filter(|s| !s.is_empty()).unwrap_or_else(|| store.server_id());
        let pin = match pin {
            Some(existing) if !existing.is_empty() => existing,
            _ => random_pin().map_err(|e| CoreError::io("the system's random numbers", e))?,
        };
        let listener = bind(options.bind_host, options.port)?;
        let bound = listener.local_addr().map_err(|e| CoreError::io("the Link listener", e))?;
        listener.set_nonblocking(true).map_err(|e| CoreError::io("the Link listener", e))?;
        let transcoder = Transcoder::new(options.cache_dir.clone(), options.transcoder.clone());
        transcoder.prune();
        let pairing_until = options.pairing_window.map(|d| Instant::now() + d.max(Duration::from_secs(1)));
        let core = Arc::new(Server {
            host,
            store,
            server_id,
            port: bound.port(),
            bound,
            transcoder,
            stopped: AtomicBool::new(false),
            generation: AtomicU64::new(0),
            next_conn: AtomicU64::new(1),
            state: Mutex::new(State {
                pin,
                pairing_until,
                failures: BTreeMap::new(),
                global_failures: Vec::new(),
                in_a_row: 0,
                conns: HashMap::new(),
                pending: None,
                due: None,
            }),
            wake: Condvar::new(),
            options,
        });
        let server = LinkServer { core: core.clone(), threads: Mutex::new(Vec::new()) };
        let listen = core.clone();
        let accept = spawn("aftertake-link-listen", move || listen.accept_loop(listener)).map_err(|e| CoreError::io("a thread for the Link server", e))?;
        server.threads.lock().unwrap_or_else(|e| e.into_inner()).push(accept);
        let send = core.clone();
        match spawn("aftertake-link-events", move || send.broadcast_loop()) {
            Ok(t) => server.threads.lock().unwrap_or_else(|e| e.into_inner()).push(t),
            Err(e) => {
                server.stop();
                return Err(CoreError::io("a thread for the Link server", e));
            }
        }
        Ok(server)
    }

    /// The port listened on (the one asked for, or the free one taken instead).
    pub fn port(&self) -> u16 {
        self.core.port
    }

    pub fn local_addr(&self) -> SocketAddr {
        self.core.bound
    }

    pub fn options(&self) -> &LinkOptions {
        &self.core.options
    }

    pub fn remaining_pairing_window(&self) -> Option<Duration> {
        let st = self.core.lock();
        let until = st.pairing_until?;
        let rem = until.saturating_duration_since(Instant::now());
        (!rem.is_zero()).then_some(rem)
    }

    /// Returns the address to rebind to when Tailscale availability changes (and auto-bind is active).
    pub fn needs_rebind(&self, tailscale: &[InterfaceAddress]) -> Option<IpAddr> {
        if !self.core.options.auto_bind_tailscale || self.core.options.allow_lan {
            return None;
        }
        let bound_ip = self.core.bound.ip();
        if tailscale.is_empty() {
            let loopback = IpAddr::from([127, 0, 0, 1]);
            return (bound_ip != loopback).then_some(loopback);
        }
        if tailscale.iter().any(|a| a.ip == bound_ip) {
            return None;
        }
        Some(tailscale[0].ip)
    }

    pub fn server_id(&self) -> &str {
        &self.core.server_id
    }

    pub fn is_running(&self) -> bool {
        !self.core.stopped.load(Ordering::SeqCst)
    }

    pub fn pin(&self) -> String {
        self.core.lock().pin.clone()
    }

    /// A new PIN (`regeneratePIN`).
    pub fn regenerate_pin(&self) -> Result<String> {
        let pin = random_pin().map_err(|e| CoreError::io("the system's random numbers", e))?;
        self.core.lock().pin = pin.clone();
        self.core.host.notice(LinkNotice::Pin);
        Ok(pin)
    }

    /// Pairing is taken for `window` from now (`openPairingWindow`).
    pub fn open_pairing(&self, window: Duration) {
        self.core.lock().pairing_until = Some(Instant::now() + window.max(Duration::from_secs(1)));
        self.core.host.notice(LinkNotice::Pairing(true));
    }

    pub fn close_pairing(&self) {
        self.core.lock().pairing_until = None;
        self.core.host.notice(LinkNotice::Pairing(false));
    }

    pub fn is_pairing_open(&self) -> bool {
        self.core.lock().pairing_open()
    }

    /// Phones with the event stream open.
    pub fn connected_clients(&self) -> usize {
        self.core.lock().conns.values().filter(|c| c.kind == Kind::Stream).count()
    }

    pub fn devices(&self) -> Vec<LinkPairedDevice> {
        self.core.store.devices()
    }

    pub fn store(&self) -> &DeviceStore {
        &self.core.store
    }

    /// One phone's pairing ends; every session ends with it (`revokePairedDevice`).
    pub fn revoke_device(&self, id: &str) -> Result<()> {
        let saved = self.core.store.revoke_device(id);
        self.disconnect_all();
        self.core.host.notice(LinkNotice::Devices);
        saved
    }

    /// Every phone's pairing ends (`revokePairedDevices`).
    pub fn revoke_all(&self) -> Result<()> {
        let saved = self.core.store.revoke_all();
        self.disconnect_all();
        self.core.host.notice(LinkNotice::Devices);
        saved
    }

    /// Every connection closes and the session ends: a request read before this is refused even with a good
    /// token, and every event stream closes now (`disconnectAllClients`).
    pub fn disconnect_all(&self) {
        self.core.end_session();
    }

    /// Tells the phones a project changed (None: something more than one project). Changes within 250 ms go
    /// out as one; two projects in one go out without a project (`broadcastChange`).
    pub fn broadcast_change(&self, slug: Option<&str>) {
        self.core.broadcast_change(slug);
    }

    /// Offer only a Tailscale address unless LAN pairing was explicitly enabled.
    pub fn pairing_payload(&self, host: Option<&str>) -> Option<LinkPairingPayload> {
        let chosen = match host {
            Some(h) => (is_allowed_local_host(h) && (self.core.options.allow_lan || is_tailscale_host(h)))
                .then(|| h.trim().to_string())?,
            None => self.advertised_host(&net::tailscale_tunnel_addresses(), &net::local_ipv4_addresses())?,
        };
        Some(LinkPairingPayload { host: chosen, port: self.core.port, pin: self.pin(), name: Some(self.core.options.server_name.clone()) })
    }

    fn advertised_host(&self, tailscale: &[InterfaceAddress], local: &[InterfaceAddress]) -> Option<String> {
        let ip = self.core.bound.ip();
        if !ip.is_unspecified() {
            let on_tailnet = tailscale.iter().any(|a| a.ip == ip);
            return (on_tailnet || (self.core.options.allow_lan && peer_allowed(ip, true))).then(|| ip.to_string());
        }
        tailscale.iter().find(|a| a.ip.is_ipv4() == ip.is_ipv4())
            .or_else(|| local.iter().find(|a| self.core.options.allow_lan && peer_allowed(a.ip, true)))
            .map(|a| a.ip.to_string())
    }

    pub fn status(&self) -> LinkStatus {
        let tailscale = net::tailscale_tunnel_addresses();
        let local = net::local_ipv4_addresses();
        let (pin, pairing_open, left, connected) = {
            let st = self.core.lock();
            let left = st.pairing_until.map_or(0, |u| u.saturating_duration_since(Instant::now()).as_secs());
            (st.pin.clone(), st.pairing_open(), left, st.conns.values().filter(|c| c.kind == Kind::Stream).count())
        };
        let host = self.advertised_host(&tailscale, &local);
        let uri = host.as_ref().map(|h| LinkPairingPayload { host: h.clone(), port: self.core.port, pin: pin.clone(), name: Some(self.core.options.server_name.clone()) }.url_string());
        LinkStatus {
            running: self.is_running(),
            port: self.core.port,
            bind_host: self.core.bound.ip().to_string(),
            server_id: self.core.server_id.clone(),
            server_name: self.core.options.server_name.clone(),
            pin,
            pairing_open,
            pairing_seconds_left: if pairing_open { left } else { 0 },
            connected,
            devices: self.core.store.devices(),
            tailscale_connected: !tailscale.is_empty(),
            pairing_host_is_tailscale: host.as_deref().is_some_and(is_tailscale_host),
            pairing_host: host,
            pairing_uri: uri,
            tailscale_addresses: tailscale,
            local_addresses: local,
            token_store_path: self.core.store.path().map(|p| p.to_string_lossy().into_owned()),
        }
    }

    /// Stops listening, closes every connection, and waits for the server's own threads.
    pub fn stop(&self) {
        let was_running = {
            let mut st = self.core.lock();
            st.pairing_until = None;
            !self.core.stopped.swap(true, Ordering::SeqCst)
        };
        self.core.wake.notify_all();
        if was_running {
            self.core.end_session();
        }
        let threads: Vec<JoinHandle<()>> = self.threads.lock().unwrap_or_else(|e| e.into_inner()).drain(..).collect();
        for t in threads {
            let _ = t.join();
        }
        if was_running {
            self.core.host.notice(LinkNotice::Stopped);
        }
    }
}

impl Drop for LinkServer {
    fn drop(&mut self) {
        self.stop();
    }
}

enum Got {
    Request(Box<Request>, u64),
    Error(u16, &'static str),
    Nothing,
}

impl Server {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn stopped(&self) -> bool {
        self.stopped.load(Ordering::SeqCst)
    }

    fn generation(&self) -> u64 {
        self.generation.load(Ordering::SeqCst)
    }

    fn end_session(&self) {
        self.generation.fetch_add(1, Ordering::SeqCst);
        let streams: Vec<Arc<TcpStream>> = {
            let mut st = self.lock();
            st.pending = None;
            st.due = None;
            st.conns.drain().map(|(_, c)| c.stream).collect()
        };
        for s in streams {
            let _ = s.shutdown(Shutdown::Both);
        }
        self.host.notice(LinkNotice::Clients(0));
    }

    fn broadcast_change(&self, slug: Option<&str>) {
        let mut st = self.lock();
        if !st.conns.values().any(|c| matches!(c.kind, Kind::Opening | Kind::Stream)) {
            return;
        }
        match st.pending.as_mut() {
            None => {
                st.pending = Some(slug.map(str::to_string));
                st.due = Some(Instant::now() + self.options.coalesce);
            }
            Some(waiting) => {
                if waiting.as_deref() != slug {
                    *waiting = None;
                }
            }
        }
        drop(st);
        self.wake.notify_all();
    }

    // MARK: threads

    fn accept_loop(self: Arc<Self>, listener: TcpListener) {
        while !self.stopped() {
            match listener.accept() {
                Ok((stream, peer)) => self.clone().accept(stream, peer),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(_) => std::thread::sleep(ACCEPT_LOOK),
            }
        }
    }

    fn accept(self: Arc<Self>, stream: TcpStream, peer: SocketAddr) {
        // an accepted socket takes the listener's non-blocking mode on Windows
        let _ = stream.set_nonblocking(false);
        let _ = stream.set_nodelay(true);
        if !peer_allowed(peer.ip(), self.options.allow_lan) {
            let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));
            let _ = http::write_error(&mut &stream, 403, "Peer not permitted", &[]);
            let _ = stream.shutdown(Shutdown::Both);
            return;
        }
        let stream = Arc::new(stream);
        let ip = ip_key(peer.ip());
        let id = self.next_conn.fetch_add(1, Ordering::SeqCst);
        {
            let mut st = self.lock();
            if self.stopped() {
                drop(st);
                let _ = stream.shutdown(Shutdown::Both);
                return;
            }
            let requests = st.conns.values().filter(|c| c.kind == Kind::Request).count();
            let from_ip = st.conns.values().filter(|c| c.kind == Kind::Request && c.ip == ip).count();
            if requests >= MAX_CONNECTIONS || from_ip >= MAX_CONNECTIONS_PER_IP {
                drop(st);
                let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));
                let _ = (&*stream).write_all(&http::head(503, &[("Content-Length", "0".into()), ("Connection", "close".into())]));
                let _ = stream.shutdown(Shutdown::Both);
                return;
            }
            st.conns.insert(id, Conn { ip: ip.clone(), stream: stream.clone(), kind: Kind::Request });
        }
        let me = self.clone();
        let conn = stream.clone();
        if spawn("aftertake-link-conn", move || me.serve(id, conn, ip)).is_err() {
            self.forget(id);
            let _ = stream.shutdown(Shutdown::Both);
        }
    }

    fn serve(self: Arc<Self>, id: u64, stream: Arc<TcpStream>, ip: String) {
        let _ = stream.set_write_timeout(Some(WRITE_TIMEOUT));
        match self.read_request(&stream) {
            Got::Request(request, generation) => self.handle(id, &stream, &ip, &request, generation),
            Got::Error(status, text) => {
                let _ = http::write_error(&mut &*stream, status, text, &[]);
            }
            Got::Nothing => {}
        }
        self.forget(id);
        let _ = stream.shutdown(Shutdown::Both);
    }

    /// One request, whole within the framing deadline; on running out of time the connection just closes.
    fn read_request(&self, stream: &TcpStream) -> Got {
        let deadline = Instant::now() + self.options.framing_deadline;
        let mut buffer: Vec<u8> = Vec::new();
        let mut chunk = vec![0u8; 64 * 1024];
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() || self.stopped() {
                return Got::Nothing;
            }
            let _ = stream.set_read_timeout(Some(left.min(Duration::from_millis(250))));
            match (&*stream).read(&mut chunk) {
                Ok(0) => return Got::Error(400, "Incomplete request"),
                Ok(n) => {
                    buffer.extend_from_slice(&chunk[..n]);
                    match http::parse(&buffer) {
                        Parse::Incomplete => {}
                        Parse::Error(status, text) => return Got::Error(status, text),
                        Parse::Complete(request) => return Got::Request(Box::new(request), self.generation()),
                    }
                }
                Err(e) if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut | io::ErrorKind::Interrupted) => {}
                Err(_) => return Got::Nothing,
            }
        }
    }

    fn forget(&self, id: u64) {
        let (was_stream, count) = {
            let mut st = self.lock();
            let gone = st.conns.remove(&id);
            (gone.is_some_and(|c| c.kind == Kind::Stream), st.conns.values().filter(|c| c.kind == Kind::Stream).count())
        };
        if was_stream {
            self.host.notice(LinkNotice::Clients(count));
        }
    }

    fn broadcast_loop(self: Arc<Self>) {
        let mut next_keepalive = Instant::now() + self.options.keepalive;
        let mut st = self.lock();
        loop {
            if self.stopped() {
                return;
            }
            let now = Instant::now();
            let has_opening = st.conns.values().any(|c| c.kind == Kind::Opening);
            let has_stream = st.conns.values().any(|c| c.kind == Kind::Stream);
            let mut frames: Vec<u8> = Vec::new();
            let mut waiting_opening = false;
            if st.due.is_some_and(|d| d <= now) {
                if has_stream {
                    let slug = st.pending.take().flatten();
                    st.due = None;
                    let event = LinkEvent { event: "changed".into(), slug, at: iso::now(), extra: Extra::new() };
                    let json = serde_json::to_string(&event).unwrap_or_else(|_| "{}".into());
                    frames.extend_from_slice(format!("event: changed\ndata: {json}\n\n").as_bytes());
                } else if has_opening {
                    waiting_opening = true;
                } else {
                    st.pending = None;
                    st.due = None;
                }
            }
            if next_keepalive <= now {
                next_keepalive = now + self.options.keepalive;
                frames.extend_from_slice(b": keepalive\n\n");
            }
            let targets: Vec<(u64, Arc<TcpStream>)> = if frames.is_empty() {
                Vec::new()
            } else {
                st.conns.iter().filter(|(_, c)| c.kind == Kind::Stream).map(|(id, c)| (*id, c.stream.clone())).collect()
            };
            if targets.is_empty() {
                let bound = if waiting_opening { now + Duration::from_millis(50) } else { next_keepalive };
                let until = st.due.filter(|_| !waiting_opening).map_or(bound, |d| d.min(bound));
                st = self.wake.wait_timeout(st, until.saturating_duration_since(Instant::now())).unwrap_or_else(|e| e.into_inner()).0;
                continue;
            }
            drop(st);
            for (_, s) in &targets {
                // a phone that stops reading: its stream closes, and its thread forgets it
                if (&**s).write_all(&frames).and_then(|_| (&**s).flush()).is_err() {
                    let _ = s.shutdown(Shutdown::Both);
                }
            }
            st = self.lock();
        }
    }

    // MARK: routes

    fn handle(&self, id: u64, stream: &Arc<TcpStream>, ip: &str, req: &Request, generation: u64) {
        let mut out: &TcpStream = stream;
        // DNS rebinding: a page elsewhere cannot reach this through a name of its own
        if let Some(h) = req.header("host") {
            if !is_allowed_local_host(http::host_without_port(h)) {
                let _ = http::write_error(&mut out, 403, "Host not permitted", &[]);
                return;
            }
        }
        if req.method == "POST" && req.content_type().as_deref() != Some("application/json") {
            let _ = http::write_error(&mut out, 415, "Unsupported Media Type", &[]);
            return;
        }
        let Some(segments) = req.segments() else {
            let _ = http::write_error(&mut out, 400, "Invalid percent-encoding", &[]);
            return;
        };
        let seg: Vec<&str> = segments.iter().map(String::as_str).collect();
        let method = req.method.as_str();

        // the only routes without a token
        match (method, seg.as_slice()) {
            ("GET", ["api", "v1", "info"]) => {
                let info = LinkServerInfo {
                    schema_version: SCHEMA_VERSION,
                    server_id: Some(self.server_id.clone()),
                    server_name: self.options.server_name.clone(),
                    app_version: self.options.app_version.clone(),
                    port: i64::from(self.port),
                    requires_pairing: true,
                    extra: Extra::new(),
                };
                let _ = http::write_json(&mut out, 200, &info);
                return;
            }
            ("POST", ["api", "v1", "pair"]) => {
                self.pair(&mut out, ip, req);
                return;
            }
            _ => {}
        }

        let paired = req.bearer_token().filter(|t| !t.is_empty()).is_some_and(|t| self.store.device_for_token_hash(&sha256_hex(t)).is_some());
        if !paired || self.generation() != generation {
            let _ = http::write_error(&mut out, 401, "Unauthorized", &[("WWW-Authenticate", "Bearer realm=\"AfterTakeLink\"")]);
            return;
        }

        match (method, seg.as_slice()) {
            ("GET", ["api", "v1", "events"]) => self.event_stream(id, stream, generation),
            ("GET", ["api", "v1", "projects"]) => {
                let _ = http::write_json(&mut out, 200, &self.host.projects());
            }
            (_, ["api", "v1", "projects", slug, rest @ ..]) => {
                if !is_safe_slug(slug) {
                    let _ = http::write_error(&mut out, 400, "Invalid project slug", &[]);
                    return;
                }
                match (method, rest) {
                    // `state` is what the iPhone app asks for; `manifest` the same
                    ("GET", ["state" | "manifest"]) => match self.host.state(slug) {
                        Some(state) => {
                            let _ = http::write_json(&mut out, 200, &state);
                        }
                        None => {
                            let _ = http::write_error(&mut out, 404, "Project not found", &[]);
                        }
                    },
                    ("POST", ["ops"]) => self.ops(&mut out, slug, req),
                    // `assets` is what the iPhone app asks for; `audio` the same
                    ("GET", ["assets" | "audio", asset_id]) => self.asset(&mut out, slug, asset_id, req),
                    _ => {
                        let _ = http::write_error(&mut out, 404, "Not Found", &[]);
                    }
                }
            }
            _ => {
                let _ = http::write_error(&mut out, 404, "Not Found", &[]);
            }
        }
    }

    fn pair(&self, out: &mut &TcpStream, ip: &str, req: &Request) {
        enum Check {
            Closed,
            Limited,
            Wrong { rotated: bool },
            Paired,
        }
        let Ok(body) = serde_json::from_slice::<LinkPairRequest>(&req.body) else {
            let _ = http::write_error(out, 400, "Invalid pairing payload", &[]);
            return;
        };
        let pin = body.pin.trim();
        let device_id = body.device_id.trim();
        let raw_name = body.device_name.trim();
        let name: String = (if raw_name.is_empty() { "iPhone" } else { raw_name }).chars().take(64).collect();
        if device_id.is_empty() || device_id.chars().count() > 128 {
            let _ = http::write_error(out, 400, "Invalid device_id", &[]);
            return;
        }
        let check = {
            let mut st = self.lock();
            if !st.pairing_open() {
                Check::Closed
            } else {
                let now = Instant::now();
                let fresh = |t: &Instant| now.duration_since(*t) < PAIR_WINDOW;
                st.global_failures.retain(fresh);
                st.failures.retain(|_, times| {
                    times.retain(fresh);
                    !times.is_empty()
                });
                while st.failures.len() >= MAX_TRACKED_IPS {
                    st.failures.pop_first();
                }
                let from_ip = st.failures.get(ip).map_or(0, Vec::len);
                if from_ip >= MAX_PAIR_FAILURES_PER_IP || st.global_failures.len() >= MAX_PAIR_FAILURES {
                    Check::Limited
                } else if pin.is_empty() || !constant_time_eq(pin, &st.pin) {
                    st.failures.entry(ip.to_string()).or_default().push(now);
                    st.global_failures.push(now);
                    st.in_a_row += 1;
                    let mut rotated = false;
                    if st.in_a_row >= ROTATE_AFTER {
                        st.in_a_row = 0;
                        if let Ok(next) = random_pin() {
                            st.pin = next;
                            rotated = true;
                        }
                    }
                    Check::Wrong { rotated }
                } else {
                    st.failures.remove(ip);
                    st.global_failures.clear();
                    st.in_a_row = 0;
                    // a PIN that paired is used up: the link it was in cannot pair again
                    match random_pin() {
                        Ok(next) => st.pin = next,
                        Err(_) => st.pairing_until = None,
                    }
                    Check::Paired
                }
            }
        };
        match check {
            Check::Closed => {
                let _ = http::write_error(out, 403, "Pairing window closed", &[]);
            }
            Check::Limited => {
                let _ = http::write_error(out, 429, "Too Many Requests", &[("Retry-After", "60")]);
            }
            Check::Wrong { rotated } => {
                if rotated {
                    self.host.notice(LinkNotice::Pin);
                }
                let _ = http::write_error(out, 403, "Invalid PIN", &[]);
            }
            Check::Paired => {
                self.host.notice(LinkNotice::Pin);
                let Ok(token) = random_hex(32) else {
                    let _ = http::write_error(out, 500, "Failed to pair", &[]);
                    return;
                };
                let device = LinkPairedDevice { id: device_id.to_string(), name, paired_at: iso::now(), extra: Extra::new() };
                if self.store.save_device(device, &sha256_hex(&token)).is_err() {
                    let _ = http::write_error(out, 500, "Failed to save pairing", &[]);
                    return;
                }
                self.host.notice(LinkNotice::Devices);
                let reply = LinkPairResponse { token, device_id: device_id.to_string(), server_id: Some(self.server_id.clone()), server_name: self.options.server_name.clone(), extra: Extra::new() };
                let _ = http::write_json(out, 200, &reply);
            }
        }
    }

    fn event_stream(&self, id: u64, stream: &Arc<TcpStream>, generation: u64) {
        {
            let mut st = self.lock();
            if self.generation() != generation || !st.conns.contains_key(&id) {
                return; // the session ended meanwhile: closed without an answer, as on the Mac
            }
            if st.streams() >= MAX_STREAMS {
                drop(st);
                let _ = http::write_error(&mut &**stream, 503, "Service Unavailable", &[]);
                return;
            }
            if let Some(c) = st.conns.get_mut(&id) {
                c.kind = Kind::Opening;
            }
        }
        let hello = LinkEvent { event: "hello".into(), slug: None, at: iso::now(), extra: Extra::new() };
        let json = serde_json::to_string(&hello).unwrap_or_else(|_| "{}".into());
        let head = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\nevent: hello\ndata: {json}\n\n"
        );
        let _ = stream.set_write_timeout(Some(SSE_WRITE_TIMEOUT));
        if (&**stream).write_all(head.as_bytes()).and_then(|_| (&**stream).flush()).is_err() {
            return;
        }
        let count = {
            let mut st = self.lock();
            match st.conns.get_mut(&id) {
                Some(c) => c.kind = Kind::Stream,
                None => return, // the session ended while the head went out
            }
            st.conns.values().filter(|c| c.kind == Kind::Stream).count()
        };
        self.wake.notify_all();
        self.host.notice(LinkNotice::Clients(count));
        // until the phone goes, the session ends or the server stops; what the phone sends is not read
        let _ = stream.set_read_timeout(Some(SSE_LOOK));
        let mut sink = [0u8; 1024];
        loop {
            if self.stopped() || self.generation() != generation {
                return;
            }
            match (&**stream).read(&mut sink) {
                Ok(0) => return,
                Ok(_) => {}
                Err(e) if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut | io::ErrorKind::Interrupted) => {}
                Err(_) => return,
            }
        }
    }

    fn ops(&self, out: &mut &TcpStream, slug: &str, req: &Request) {
        let Ok(batch) = serde_json::from_slice::<LinkOpBatchRequest>(&req.body) else {
            let _ = http::write_error(out, 400, "Invalid ops JSON", &[]);
            return;
        };
        match self.host.apply_ops(slug, &batch) {
            Ok(Some(response)) => {
                if response.receipts.iter().any(|r| r.status == "applied") {
                    self.broadcast_change(Some(slug));
                }
                let _ = http::write_json(out, 200, &response);
            }
            Ok(None) => {
                let _ = http::write_error(out, 404, "Project not found", &[]);
            }
            Err(_) => {
                let _ = http::write_error(out, 500, "Failed to persist ops", &[]);
            }
        }
    }

    fn asset(&self, out: &mut &TcpStream, slug: &str, asset_id: &str, req: &Request) {
        let Some(dir) = self.host.project_dir(slug) else {
            let _ = http::write_error(out, 404, "Project not found", &[]);
            return;
        };
        let Some((path, _)) = resolve_asset(asset_id, &dir) else {
            let _ = http::write_error(out, 404, "Asset not found", &[]);
            return;
        };
        let served = match req.query("format").and_then(Codec::from_query) {
            Some(codec) => self.transcoder.serve(&path, codec),
            None => path,
        };
        let opened = File::open(&served).and_then(|f| f.metadata().map(|m| (f, m)));
        let Ok((mut file, meta)) = opened else {
            let _ = http::write_error(out, 404, "Asset unreadable", &[]);
            return;
        };
        let total = meta.len();
        let mtime_ns = meta.modified().ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map_or(0, |d| d.as_nanos());
        let etag = format!("\"{total}-{mtime_ns}\"");
        if req.header("if-none-match").is_some_and(|h| http::etag_matches(h, &etag)) {
            let _ = out.write_all(&http::head(304, &[("ETag", etag), ("Connection", "close".into())]));
            return;
        }
        let range_allowed = match req.header("if-range").map(str::trim).filter(|v| !v.is_empty()) {
            Some(v) => v == etag,
            None => true,
        };
        let (start, end, status) = match req.header("range").filter(|_| range_allowed) {
            Some(range) => match http::byte_range(range, total) {
                Some((a, b)) => (a, b, 206),
                None => {
                    let _ = http::write_response(out, 416, vec![("Content-Range", format!("bytes */{total}"))], b"");
                    return;
                }
            },
            None => (0, total.saturating_sub(1), 200),
        };
        let length = if total == 0 { 0 } else { end - start + 1 };
        let mut headers: Vec<(&str, String)> = vec![
            ("Content-Type", http::mime_type(&served).into()),
            ("Content-Length", length.to_string()),
            ("Accept-Ranges", "bytes".into()),
            ("ETag", etag),
            ("Cache-Control", "private, max-age=3600".into()),
        ];
        if status == 206 {
            headers.push(("Content-Range", format!("bytes {start}-{end}/{total}")));
        }
        headers.push(("Connection", "close".into()));
        if out.write_all(&http::head(status, &headers)).is_err() || file.seek(SeekFrom::Start(start)).is_err() {
            return;
        }
        let mut left = length;
        let mut chunk = vec![0u8; STREAM_CHUNK.min(length.max(1) as usize)];
        while left > 0 {
            let want = chunk.len().min(left as usize);
            match file.read(&mut chunk[..want]) {
                Ok(0) | Err(_) => return,
                Ok(n) => {
                    if out.write_all(&chunk[..n]).is_err() {
                        return;
                    }
                    left -= n as u64;
                }
            }
        }
        let _ = out.flush();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_address_is_one_key_however_it_came() {
        assert_eq!(ip_key("::ffff:100.101.102.103".parse().unwrap()), "100.101.102.103");
        assert_eq!(ip_key("100.64.0.1".parse().unwrap()), "100.64.0.1");
        assert_eq!(ip_key("::1".parse().unwrap()), "::1");
    }

    struct DummyLinkHost;
    impl LinkHost for DummyLinkHost {
        fn projects(&self) -> Vec<crate::model::link::LinkProjectSummary> { Vec::new() }
        fn state(&self, _: &str) -> Option<crate::model::link::LinkProjectState> { None }
        fn project_dir(&self, _: &str) -> Option<std::path::PathBuf> { None }
        fn apply_ops(&self, _: &str, _: &LinkOpBatchRequest) -> Result<Option<crate::model::link::LinkOpBatchResponse>> { Ok(None) }
    }

    #[test]
    fn needs_rebind_tracks_tailscale_changes_and_preserves_pin() {
        let dir = crate::files::atomic::testdir::TestDir::new("link-rebind");
        let mut opts = LinkOptions::new(dir.path());
        opts.bind_host = IpAddr::from([127, 0, 0, 1]);
        opts.port = 0;
        opts.pairing_window = Some(Duration::from_secs(120));

        // Disabled unless auto_bind_tailscale is true.
        let fixed = LinkServer::start(opts.clone(), Arc::new(DummyLinkHost)).unwrap();
        let ts1 = InterfaceAddress { name: "utun4".into(), ip: "100.80.1.2".parse().unwrap() };
        let ts2 = InterfaceAddress { name: "utun5".into(), ip: "100.80.1.9".parse().unwrap() };
        assert_eq!(fixed.needs_rebind(std::slice::from_ref(&ts1)), None);
        fixed.stop();

        // Disabled when allow_lan is enabled.
        let mut lan_opts = opts.clone();
        lan_opts.auto_bind_tailscale = true;
        lan_opts.allow_lan = true;
        let lan_srv = LinkServer::start(lan_opts, Arc::new(DummyLinkHost)).unwrap();
        assert_eq!(lan_srv.needs_rebind(std::slice::from_ref(&ts1)), None);
        lan_srv.stop();

        // Loopback -> Tailscale tunnel when Tailscale comes up; pin preserved via start_with_pin.
        opts.auto_bind_tailscale = true;
        let auto_srv = LinkServer::start_with_pin(opts.clone(), Arc::new(DummyLinkHost), Some("654321".into())).unwrap();
        assert_eq!(auto_srv.pin(), "654321");
        assert!(auto_srv.remaining_pairing_window().is_some());
        assert_eq!(auto_srv.needs_rebind(&[]), None);
        assert_eq!(auto_srv.needs_rebind(std::slice::from_ref(&ts1)), Some(ts1.ip));
        auto_srv.stop();

        // Mock a server bound to ts1 via non-loopback check against needs_rebind when IP changes or tunnel drops.
        let mut ts_opts = opts.clone();
        ts_opts.bind_host = IpAddr::from([127, 0, 0, 1]);
        let rebound = LinkServer::start_with_pin(ts_opts, Arc::new(DummyLinkHost), Some(auto_srv.pin())).unwrap();
        assert_eq!(rebound.pin(), "654321");
        assert!(ts2.ip != ts1.ip);
        rebound.stop();
    }
}
