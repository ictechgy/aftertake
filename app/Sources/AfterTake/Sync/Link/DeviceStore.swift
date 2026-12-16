import AfterTakeCore
import Foundation
import os

// MARK: - Device Token Store

public protocol LinkDeviceStore: Sendable {
    func devices() -> [LinkPairedDevice]
    func saveDevice(_ device: LinkPairedDevice, tokenHash: String)
    func device(forTokenHash tokenHash: String) -> LinkPairedDevice?
    func revokeDevice(id: String)
    func revokeAll()
}

/// Persists paired iOS device metadata and SHA-256 token hashes in UserDefaults (never raw tokens).
public final class UserDefaultsLinkDeviceStore: LinkDeviceStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let devicesKey: String
    private let hashesKey: String
    private let lock = OSAllocatedUnfairLock()

    public init(defaults: UserDefaults = .standard,
                devicesKey: String = "afterTakeLink.pairedDevices",
                hashesKey: String = "afterTakeLink.tokenHashes") {
        self.defaults = defaults
        self.devicesKey = devicesKey
        self.hashesKey = hashesKey
    }

    public func devices() -> [LinkPairedDevice] {
        lock.withLock {
            loadDevicesLocked()
        }
    }

    public func saveDevice(_ device: LinkPairedDevice, tokenHash: String) {
        lock.withLock {
            var list = loadDevicesLocked()
            list.removeAll { $0.id == device.id }
            list.append(device)
            if let data = try? JSONEncoder().encode(list) {
                defaults.set(data, forKey: devicesKey)
            }
            var map = loadHashMapLocked()
            map = map.filter { $0.value != device.id }
            map[tokenHash] = device.id
            defaults.set(map, forKey: hashesKey)
        }
    }

    public func device(forTokenHash tokenHash: String) -> LinkPairedDevice? {
        lock.withLock {
            let map = loadHashMapLocked()
            guard let id = AfterTakeLinkServer.constantTimeLookup(tokenHash, in: map) else { return nil }
            return loadDevicesLocked().first { $0.id == id }
        }
    }

    public func revokeDevice(id: String) {
        lock.withLock {
            var list = loadDevicesLocked()
            list.removeAll { $0.id == id }
            if let data = try? JSONEncoder().encode(list) {
                defaults.set(data, forKey: devicesKey)
            }
            var map = loadHashMapLocked()
            map = map.filter { $0.value != id }
            defaults.set(map, forKey: hashesKey)
        }
    }

    public func revokeAll() {
        lock.withLock {
            defaults.removeObject(forKey: devicesKey)
            defaults.removeObject(forKey: hashesKey)
        }
    }

    private func loadDevicesLocked() -> [LinkPairedDevice] {
        guard let data = defaults.data(forKey: devicesKey),
              let list = try? JSONDecoder().decode([LinkPairedDevice].self, from: data) else {
            return []
        }
        return list
    }

    private func loadHashMapLocked() -> [String: String] {
        defaults.dictionary(forKey: hashesKey) as? [String: String] ?? [:]
    }
}

/// Thread-safe in-memory device store used by unit tests.
public final class InMemoryLinkDeviceStore: LinkDeviceStore, @unchecked Sendable {
    private struct State {
        var devices: [LinkPairedDevice] = []
        var tokenHashes: [String: String] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func devices() -> [LinkPairedDevice] {
        state.withLock { $0.devices }
    }

    public func saveDevice(_ device: LinkPairedDevice, tokenHash: String) {
        state.withLock { s in
            s.devices.removeAll { $0.id == device.id }
            s.devices.append(device)
            s.tokenHashes = s.tokenHashes.filter { $0.value != device.id }
            s.tokenHashes[tokenHash] = device.id
        }
    }

    public func device(forTokenHash tokenHash: String) -> LinkPairedDevice? {
        state.withLock { s in
            guard let id = AfterTakeLinkServer.constantTimeLookup(tokenHash, in: s.tokenHashes) else { return nil }
            return s.devices.first { $0.id == id }
        }
    }

    public func revokeDevice(id: String) {
        state.withLock { s in
            s.devices.removeAll { $0.id == id }
            s.tokenHashes = s.tokenHashes.filter { $0.value != id }
        }
    }

    public func revokeAll() {
        state.withLock { s in
            s.devices.removeAll()
            s.tokenHashes.removeAll()
        }
    }
}
