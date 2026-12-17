//! AfterTake Link: the small HTTP/1.1 + Server-Sent Events server the iPhone app talks to over Tailscale
//! (`Sync/AfterTakeLinkServer.swift` and `Model/AppModel+Link.swift` on the Mac). The wire types are
//! [`crate::model::link`]'s; this is the Windows app's end of them, with no crate beyond the standard library
//! (the sockets are `std::net`, SHA-256 is here, the random bytes are the system's).
//!
//! | module | what it is |
//! |---|---|
//! | [`server`] | the listener, the routes, pairing, the bearer check, the event stream |
//! | [`http`] | reading a request, the response's head, byte ranges, ETags |
//! | [`store`] | the paired phones and the SHA-256 of their tokens (`%APPDATA%\AfterTake\link.json`) |
//! | [`project`] | what the phone is shown of a project: summaries, state, revision, the asset whitelist |
//! | [`ops`] | what the phone asks the app to do, op by op, with its receipts |
//! | [`transcode`] | the `.m4a` the phone plays (`?format=alac`), made once into the app's cache |
//! | [`net`] | this machine's IPv4 addresses and Tailscale IPv4 and IPv6 addresses |
//! | [`crypto`] | SHA-256, constant-time compare, the system's random bytes, the PIN |
//!
//! The contract, as on the Mac:
//!
//! - Only `GET /api/v1/info` and `POST /api/v1/pair` need no token; everything else wants
//!   `Authorization: Bearer <token>` of a paired phone, and the session it was read in still current
//!   ([`LinkServer::disconnect_all`] and every revoke end the session: open event streams close at once).
//! - Pairing takes the 6-digit PIN shown in the app while the pairing window is open (5 minutes). Wrong PINs
//!   are counted per address (5) and in all (10) over 60 s, then answered 429; after 5 in a row the PIN
//!   changes; a pairing that works changes it too. The token is 32 random bytes; only its SHA-256 is kept.
//! - A request has 10 s to arrive whole (head 32 KiB, body 2 MiB at most); 32 connections at once, 8 from
//!   one address (event streams aside); a `Host` header must name this machine, the LAN or a tailnet.
//! - `GET /api/v1/events` is the event stream: `hello` first, `changed` (with the project when it is one)
//!   when something the phone shows changed, a `: keepalive` comment every 20 s.
//! - Routes: `GET /api/v1/projects`, `GET /api/v1/projects/<slug>/state` (also `/manifest`),
//!   `GET /api/v1/projects/<slug>/assets/<asset_id>` (also `/audio/<asset_id>`; byte ranges, ETag,
//!   `?format=alac|aac`), `POST /api/v1/projects/<slug>/ops`.

pub mod crypto;
pub mod http;
pub mod net;
pub mod ops;
pub mod project;
pub mod server;
pub mod store;
pub mod transcode;

use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::time::Duration;

use crate::error::Result;
use crate::model::link::{LinkOpBatchRequest, LinkOpBatchResponse, LinkProjectState, LinkProjectSummary};

pub use server::{LinkServer, LinkStatus};
pub use store::DeviceStore;
pub use transcode::{Codec, Tool, Transcoder};

/// The port the Mac app listens on, and this one (when it is taken, any free one).
pub const DEFAULT_PORT: u16 = 48120;

/// What the server asks of the app: the projects, their state, their folder, and the phone's changes.
/// Called from the server's connection threads; none of it is called with the server's own lock held.
pub trait LinkHost: Send + Sync {
    /// The projects the phone can open (`GET /api/v1/projects`).
    fn projects(&self) -> Vec<LinkProjectSummary>;
    /// A project's state, or None when there is no such project (`GET …/state`).
    fn state(&self, slug: &str) -> Option<LinkProjectState>;
    /// The folder of a project, for its audio.
    fn project_dir(&self, slug: &str) -> Option<PathBuf>;
    /// The phone's changes to a project: None when there is no such project; an error when they could not be
    /// written (the phone sends them again).
    fn apply_ops(&self, slug: &str, request: &LinkOpBatchRequest) -> Result<Option<LinkOpBatchResponse>>;
    /// Something the app shows changed (`onClientsChanged`, `onPINChanged`, …).
    fn notice(&self, _notice: LinkNotice) {}
}

/// What changed in the server that the app shows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LinkNotice {
    /// the number of phones with an event stream open
    Clients(usize),
    /// the PIN changed (after a pairing, or after 5 wrong ones in a row)
    Pin,
    /// a phone was paired or revoked
    Devices,
    /// the pairing window opened or closed
    Pairing(bool),
    /// the server stopped
    Stopped,
}

/// How a server is set up. [`LinkOptions::new`] gives the Mac app's numbers.
#[derive(Debug, Clone)]
pub struct LinkOptions {
    /// Defaults to the first Tailscale address, or IPv4 loopback when disconnected.
    pub bind_host: IpAddr,
    /// When true (and `!allow_lan`), automatically rebind between loopback and active Tailscale tunnel IPs.
    pub auto_bind_tailscale: bool,
    /// Permit plaintext private LAN clients in addition to Tailscale and loopback.
    pub allow_lan: bool,
    /// 48120; 0 for any free one. A port taken falls back to any free one, as on the Mac.
    pub port: u16,
    pub server_name: String,
    pub app_version: String,
    /// this server's id for the phone; None: the one kept with the paired phones (made once)
    pub server_id: Option<String>,
    /// where the paired phones are kept; None keeps them in memory only
    pub token_store_path: Option<PathBuf>,
    /// where the `.m4a` copies are made
    pub cache_dir: PathBuf,
    /// what makes them (None: none, the original is served)
    pub transcoder: Option<Tool>,
    /// how long the pairing window is open from the start (None, as on the Mac: closed until opened)
    pub pairing_window: Option<Duration>,
    pub keepalive: Duration,
    pub framing_deadline: Duration,
    pub coalesce: Duration,
}

impl LinkOptions {
    pub fn new(cache_dir: &Path) -> LinkOptions {
        LinkOptions {
            bind_host: server::default_bind_host(),
            auto_bind_tailscale: false,
            allow_lan: false,
            port: DEFAULT_PORT,
            server_name: default_server_name(),
            app_version: env!("CARGO_PKG_VERSION").to_string(),
            server_id: None,
            token_store_path: None,
            cache_dir: cache_dir.to_path_buf(),
            transcoder: None,
            pairing_window: None,
            keepalive: Duration::from_secs(20),
            framing_deadline: Duration::from_secs(10),
            coalesce: Duration::from_millis(250),
        }
    }
}

/// "AfterTake <computer name>" (the Mac app says "AfterTake Mac").
pub fn default_server_name() -> String {
    let name = std::env::var("COMPUTERNAME").or_else(|_| std::env::var("HOSTNAME")).unwrap_or_default();
    let name: String = name.trim().chars().take(48).collect();
    if name.is_empty() {
        "AfterTake PC".to_string()
    } else {
        format!("AfterTake {name}")
    }
}
