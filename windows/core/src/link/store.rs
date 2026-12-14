//! The paired phones (`LinkDeviceStore` on the Mac, which keeps them in UserDefaults): who they are, and the
//! SHA-256 of each one's token. The token itself is never kept: it goes to the phone once, at pairing, and
//! a request is let in when the hash of the token it carries is one of these.
//!
//! On Windows the store is `%APPDATA%\AfterTake\link.json` (Roaming, beside `settings.json`); a test gives
//! its own path, or none to keep it in memory. It also keeps the server's id, so the phone knows this PC
//! again after a restart. Written with temp file + rename.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

use serde::{Deserialize, Serialize};

use super::crypto::{constant_time_eq, random_uuid};
use crate::error::{CoreError, Result};
use crate::files::write_json_atomic;
use crate::model::link::LinkPairedDevice;
use crate::model::{Extra, SCHEMA_VERSION};

/// `link.json`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LinkFile {
    #[serde(default)]
    pub schema_version: i64,
    /// this server's id, made once
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_id: Option<String>,
    #[serde(default)]
    pub devices: Vec<LinkPairedDevice>,
    /// SHA-256 of a token (hex) -> the device it was given to
    #[serde(default)]
    pub token_hashes: BTreeMap<String, String>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug)]
pub struct DeviceStore {
    path: Option<PathBuf>,
    state: Mutex<LinkFile>,
}

impl DeviceStore {
    /// The store in `path` (read now; a missing file is an empty store). A file that does not read is taken
    /// as empty too: no token is let in by it, and the next pairing writes a good one in its place (it holds
    /// nothing but the server's own record of hashes, which pairing again makes anew).
    pub fn open(path: &Path) -> DeviceStore {
        let state = std::fs::read(path).ok().and_then(|b| serde_json::from_slice::<LinkFile>(&b).ok()).unwrap_or_default();
        DeviceStore { path: Some(path.to_path_buf()), state: Mutex::new(state) }
    }

    /// A store that is never written (tests).
    pub fn in_memory() -> DeviceStore {
        DeviceStore { path: None, state: Mutex::new(LinkFile::default()) }
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    fn lock(&self) -> MutexGuard<'_, LinkFile> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn save(&self, file: &mut LinkFile) -> Result<()> {
        file.schema_version = SCHEMA_VERSION;
        match &self.path {
            Some(path) => {
                if let Some(dir) = path.parent() {
                    std::fs::create_dir_all(dir).map_err(|e| CoreError::io(dir, e))?;
                }
                write_json_atomic(path, file)
            }
            None => Ok(()),
        }
    }

    /// This server's id: the one kept, else a new one (kept from now on).
    pub fn server_id(&self) -> String {
        let mut file = self.lock();
        if let Some(id) = file.server_id.clone().filter(|id| !id.is_empty()) {
            return id;
        }
        let id = random_uuid().unwrap_or_else(|_| format!("aftertake-{}", crate::files::atomic::token()));
        file.server_id = Some(id.clone());
        let _ = self.save(&mut file);
        id
    }

    pub fn devices(&self) -> Vec<LinkPairedDevice> {
        self.lock().devices.clone()
    }

    /// Keeps a paired device with the hash of its new token; a device paired again loses its old token.
    pub fn save_device(&self, device: LinkPairedDevice, token_hash: &str) -> Result<()> {
        let mut file = self.lock();
        let mut next = file.clone();
        next.devices.retain(|d| d.id != device.id);
        next.token_hashes.retain(|_, id| *id != device.id);
        next.token_hashes.insert(token_hash.to_string(), device.id.clone());
        next.devices.push(device);
        self.save(&mut next)?;
        *file = next;
        Ok(())
    }

    /// The device a token hash belongs to. Every stored hash is compared, each in constant time, whatever
    /// matched (`constantTimeLookup`).
    pub fn device_for_token_hash(&self, token_hash: &str) -> Option<LinkPairedDevice> {
        let file = self.lock();
        let mut matched: Option<&String> = None;
        for (stored, id) in &file.token_hashes {
            if constant_time_eq(token_hash, stored) {
                matched = Some(id);
            }
        }
        let id = matched?;
        file.devices.iter().find(|d| &d.id == id).cloned()
    }

    pub fn revoke_device(&self, id: &str) -> Result<()> {
        let mut file = self.lock();
        let mut next = file.clone();
        next.devices.retain(|d| d.id != id);
        next.token_hashes.retain(|_, d| d != id);
        self.save(&mut next)?;
        *file = next;
        Ok(())
    }

    pub fn revoke_all(&self) -> Result<()> {
        let mut file = self.lock();
        let mut next = file.clone();
        next.devices.clear();
        next.token_hashes.clear();
        self.save(&mut next)?;
        *file = next;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::atomic::testdir::TestDir;
    use crate::link::crypto::sha256_hex;

    fn device(id: &str) -> LinkPairedDevice {
        LinkPairedDevice { id: id.into(), name: "iPhone".into(), paired_at: "2026-12-14T10:00:00.000+09:00".into(), extra: Extra::new() }
    }

    #[test]
    fn only_token_hashes_are_kept_and_they_come_back_after_a_restart() {
        let dir = TestDir::new("link-store");
        let path = dir.path().join("AfterTake").join("link.json");
        let store = DeviceStore::open(&path);
        let id = store.server_id();
        assert_eq!(store.server_id(), id);
        let token = "f".repeat(64);
        store.save_device(device("phone-1"), &sha256_hex(&token)).unwrap();
        store.save_device(device("phone-2"), &sha256_hex("other")).unwrap();
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(!text.contains(&token), "the token itself is never written");
        assert!(text.contains(&sha256_hex(&token)));

        let again = DeviceStore::open(&path);
        assert_eq!(again.server_id(), id);
        assert_eq!(again.device_for_token_hash(&sha256_hex(&token)).map(|d| d.id), Some("phone-1".into()));
        assert!(again.device_for_token_hash(&token).is_none());
        // paired again: the old token stops working
        again.save_device(device("phone-1"), &sha256_hex("new")).unwrap();
        assert!(again.device_for_token_hash(&sha256_hex(&token)).is_none());
        assert_eq!(again.devices().len(), 2);
        again.revoke_device("phone-2").unwrap();
        assert!(again.device_for_token_hash(&sha256_hex("other")).is_none());
        again.revoke_all().unwrap();
        assert!(DeviceStore::open(&path).devices().is_empty());
        assert_eq!(DeviceStore::open(&path).server_id(), id);
        // a file that does not read lets nobody in
        std::fs::write(&path, "{not json").unwrap();
        assert!(DeviceStore::open(&path).device_for_token_hash(&sha256_hex("new")).is_none());
    }
}
