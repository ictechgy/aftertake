//! AfterTake Link's commands: the server started (Tailscale or loopback unless the LAN was asked for) and
//! stopped, its status, the PIN and the pairing window, and the paired phones revoked.

use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use serde_json::{json, Value};

use crate::error::Result;
use crate::files::Host;
use crate::ffi::core::link_host::{link_print, status_value, CoreLinkHost};
use crate::ffi::core::{invalid, seconds, Core};
use crate::link::{self, DeviceStore, LinkOptions, LinkServer, Tool};

/// `StartLink`'s fields, as the command has them.
pub(super) struct StartLink {
    pub(super) bind_host: Option<String>,
    pub(super) allow_lan: Option<bool>,
    pub(super) port: Option<u16>,
    pub(super) token_store_path: Option<String>,
    pub(super) cache_dir: Option<String>,
    pub(super) server_name: Option<String>,
    pub(super) pairing_seconds: Option<f64>,
    pub(super) keepalive_seconds: Option<f64>,
    pub(super) transcoder: Option<String>,
}

impl Core {
    pub(super) fn start_link(&self, request: StartLink) -> Result<Value> {
        let StartLink { bind_host, allow_lan, port, token_store_path, cache_dir, server_name, pairing_seconds, keepalive_seconds, transcoder } = request;
        if let Some(server) = self.link_server() {
            return Ok(status_value(&server.status()));
        }
        let host = Host::current();
        let mut options = LinkOptions::new(&cache_dir.map(PathBuf::from).unwrap_or_else(|| host.user_cache_dir().join("mobile-alac")));
        options.allow_lan = allow_lan.unwrap_or(false);
        if let Some(h) = bind_host {
            options.bind_host = h.trim().parse::<IpAddr>().map_err(|_| invalid(format!("bind_host {h:?} is not an IP address")))?;
        } else if options.allow_lan {
            options.bind_host = IpAddr::from([0, 0, 0, 0]);
        }
        options.port = port.unwrap_or(link::DEFAULT_PORT);
        let store = token_store_path.map(PathBuf::from).unwrap_or_else(|| host.settings_dir().join("link.json"));
        options.token_store_path = Some(store.clone());
        if let Some(name) = server_name.map(|n| n.trim().chars().take(64).collect::<String>()).filter(|n| !n.is_empty()) {
            options.server_name = name;
        }
        let window = seconds("pairing_seconds", pairing_seconds, 300.0)?;
        options.pairing_window = (!window.is_zero()).then_some(window);
        let keepalive = seconds("keepalive_seconds", keepalive_seconds, 20.0)?;
        options.keepalive = keepalive.max(Duration::from_millis(50));
        options.transcoder = match transcoder {
            Some(p) => Some(Tool::at(Path::new(&p))),
            None => Tool::find(),
        };
        let link_host = CoreLinkHost {
            project_access: self.project_access.clone(),
            inner: self.inner.clone(),
            shared: self.shared.clone(),
            projects_dir: Some(self.config.projects_dir.as_ref().map(PathBuf::from).unwrap_or_else(|| host.projects_dir())),
            master: self.link_master.clone(),
        };
        let server = Arc::new(LinkServer::start(options, Arc::new(link_host))?);
        *self.link_store.lock().unwrap_or_else(|e| e.into_inner()) = Some(store);
        *self.link.lock().unwrap_or_else(|e| e.into_inner()) = Some(server.clone());
        // what the phone is shown of the open project is news from here on
        if let Some(s) = self.lock().session.as_mut() {
            s.link_print = link_print(&s.app);
            s.link_revision = Some(s.app.link_revision);
        }
        self.shared.push(json!({"type": "link_changed", "what": "started", "port": server.port()}));
        Ok(status_value(&server.status()))
    }

    pub(super) fn stop_link(&self) -> Result<Value> {
        let server = self.link.lock().unwrap_or_else(|e| e.into_inner()).take();
        let was_running = server.is_some();
        if let Some(server) = server {
            server.stop();
        }
        Ok(json!({"stopped": was_running}))
    }

    pub(super) fn get_link_status(&self) -> Result<Value> {
        Ok(match self.link_server() {
            Some(server) => status_value(&server.status()),
            None => self.stopped_link_status(),
        })
    }

    pub(super) fn rotate_link_pin(&self, pairing_seconds: Option<f64>) -> Result<Value> {
        let server = self.link_server().ok_or_else(|| invalid("the Link server is not running: StartLink first"))?;
        let pin = server.regenerate_pin()?;
        let window = seconds("pairing_seconds", pairing_seconds, 300.0)?;
        if window.is_zero() {
            server.close_pairing();
        } else {
            server.open_pairing(window);
        }
        let mut v = status_value(&server.status());
        v["pin"] = json!(pin);
        Ok(v)
    }

    pub(super) fn open_link_pairing(&self, s: Option<f64>) -> Result<Value> {
        let server = self.link_server().ok_or_else(|| invalid("the Link server is not running: StartLink first"))?;
        let window = seconds("seconds", s, 300.0)?;
        server.open_pairing(window.max(Duration::from_secs(1)));
        Ok(status_value(&server.status()))
    }

    pub(super) fn close_link_pairing(&self) -> Result<Value> {
        let server = self.link_server().ok_or_else(|| invalid("the Link server is not running: StartLink first"))?;
        server.close_pairing();
        Ok(status_value(&server.status()))
    }

    pub(super) fn revoke_link_devices(&self, device_id: Option<String>) -> Result<Value> {
        let id = device_id.map(|d| d.trim().to_string()).filter(|d| !d.is_empty());
        match self.link_server() {
            Some(server) => {
                match &id {
                    Some(id) => server.revoke_device(id)?,
                    None => server.revoke_all()?,
                }
                Ok(status_value(&server.status()))
            }
            None => {
                let store = DeviceStore::open(&self.link_store_path());
                match &id {
                    Some(id) => store.revoke_device(id)?,
                    None => store.revoke_all()?,
                }
                self.shared.push(json!({"type": "link_changed", "what": "devices"}));
                Ok(self.stopped_link_status())
            }
        }
    }

    fn link_store_path(&self) -> PathBuf {
        self.link_store.lock().unwrap_or_else(|e| e.into_inner()).clone().unwrap_or_else(|| Host::current().settings_dir().join("link.json"))
    }

    fn stopped_link_status(&self) -> Value {
        let path = self.link_store_path();
        let devices = if path.is_file() { DeviceStore::open(&path).devices() } else { Vec::new() };
        let tailscale = link::net::tailscale_tunnel_addresses();
        json!({
            "running": false,
            "port": null,
            "pin": null,
            "pairing_open": false,
            "pairing_seconds_left": 0,
            "connected": 0,
            "devices": devices,
            "tailscale_connected": !tailscale.is_empty(),
            "tailscale_addresses": tailscale,
            "local_addresses": link::net::local_ipv4_addresses(),
            "pairing_host": null,
            "pairing_host_is_tailscale": false,
            "pairing_uri": null,
            "token_store_path": path.to_string_lossy(),
        })
    }
}
