//
//  CloudSyncStore.swift
//  BuddyAppKit
//
//  A thin, best-effort mirror of small per-account collections into iCloud's
//  key-value store, lifted from the coderpad iCloud-sync foundation. A no-op whenever
//  iCloud is unavailable, so call sites stay oblivious to iCloud and a build without
//  the ubiquity entitlement (e.g. an unprovisioned Developer ID build) is unaffected.
//
//  Design notes:
//  - The host app's local store (UserDefaults/Keychain) stays the source of truth.
//    This only pushes a copy up and pulls external changes down, so when iCloud is
//    unavailable every method is a no-op and behaviour is exactly as before.
//  - iCloud's key-value store needs the profile-gated `ubiquity-kvstore-identifier`
//    entitlement. On a build that can't carry it, `isAvailable` is false and none of
//    this runs.
//  - Credentials must NEVER pass through here; keep secrets in the Keychain (which
//    has its own opt-in iCloud Keychain sync) and mirror only non-secret state.
//

import Foundation
import os
import Security

/// A thin, best-effort mirror of small per-account collections into iCloud's
/// key-value store. A no-op whenever iCloud is unavailable.
@MainActor
public final class CloudSyncStore {
    public static let shared = CloudSyncStore()

    /// Posted after an external iCloud change has arrived, with the changed cloud key
    /// in `userInfo["key"]`, so the owning store can re-pull and merge.
    public static let didChangeExternally = Notification.Name("CloudSyncStore.didChangeExternally")

    /// Held so observation stays active until ``stop()`` explicitly tears it down.
    private var observerTask: Task<Void, Never>?
    private var identityObserverTask: Task<Void, Never>?
    private var observationState = CloudSyncObservationState()
    private var configuredUbiquityEntitlement = false
    private let logger = Logger(subsystem: "BuddyAppKit", category: "CloudSyncStore")

    private init() {}

    /// The largest `Data` value accepted by mirror operations or returned by
    /// ``data(forKey:)``. Values above this cap are rejected and logged.
    let maximumDataBytes = 1_000_000

    // Accessing .default on an unprovisioned build triggers a system diagnostic.
    private var store: NSUbiquitousKeyValueStore? {
        isAvailable ? .default : nil
    }

    /// Whether the app actually carries the `ubiquity-kvstore-identifier` entitlement.
    /// Checked once via the code signature: being signed into iCloud is NOT enough
    /// (`ubiquityIdentityToken` is non-nil whenever iCloud is on, entitlement or not), so
    /// this is the gate that keeps KVS untouched on an unprovisioned build.
    private static let detectedUbiquityEntitlement: Bool? = {
        #if os(macOS)
            guard let task = SecTaskCreateFromSelf(nil) else { return false }

            let key = "com.apple.developer.ubiquity-kvstore-identifier" as CFString
            return SecTaskCopyValueForEntitlement(task, key, nil) != nil
        #else
            // iOS/iPadOS has no public equivalent of the macOS SecTask check. The host
            // must explicitly confirm its provisioned capability before KVS is touched.
            return nil
        #endif
    }()

    private var hasUbiquityEntitlement: Bool {
        CloudSyncEntitlementGate.allowsStore(
            runtimeDetected: Self.detectedUbiquityEntitlement,
            hostConfigured: configuredUbiquityEntitlement
        )
    }

    /// True only when iCloud is genuinely usable: the app is provisioned with the KVS
    /// entitlement AND the user is signed into iCloud. Correctly false on an
    /// unprovisioned build, so the KVS is never initialized there.
    public var isAvailable: Bool {
        hasUbiquityEntitlement && FileManager.default.ubiquityIdentityToken != nil
    }

    /// Confirms that the host target carries the iCloud key-value-store entitlement.
    /// iOS/iPadOS apps must call this with `true` before ``start()`` because those
    /// platforms expose no public runtime entitlement inspection API. macOS continues
    /// to use its code-signature check, so configuration cannot override a missing
    /// entitlement there. Calling this after ``start()`` also retries activation.
    public func configureUbiquityKeyValueStore(entitled: Bool) {
        configuredUbiquityEntitlement = entitled
        if let generation = observationState.currentGeneration {
            activateIfAvailable(generation: generation)
        }
    }

    /// Begins observing iCloud availability and external changes. Idempotent; if the
    /// user signs in after launch, the store activates as soon as that identity-change
    /// notification arrives.
    public func start() {
        guard let generation = observationState.start() else { return }

        identityObserverTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: Notification.Name.NSUbiquityIdentityDidChange
            ) {
                guard let self,
                      !Task.isCancelled,
                      self.observationState.isCurrent(generation) else { return }
                self.activateIfAvailable(generation: generation)
            }
        }
        activateIfAvailable(generation: generation)
    }

    /// Cancels all notification work. Generation checks also discard any notification
    /// already queued on the main actor before cancellation took effect.
    public func stop() {
        observationState.stop()
        identityObserverTask?.cancel()
        identityObserverTask = nil
        observerTask?.cancel()
        observerTask = nil
    }

    private func activateIfAvailable(generation: UInt64) {
        guard observationState.canActivate(generation), let store,
              observationState.activate(generation) else { return }

        // No object filter: the default KVS is the only poster of this notification, so
        // the name alone is exact — and the async sequence's `object:` wants a Sendable,
        // which `NSUbiquitousKeyValueStore` isn't.
        observerTask = Task { @MainActor [weak self] in
            for await note in NotificationCenter.default.notifications(
                named: NSUbiquitousKeyValueStore.didChangeExternallyNotification
            ) {
                guard let self,
                      !Task.isCancelled,
                      self.observationState.isCurrent(generation) else { return }
                let keys = (note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]) ?? []
                self.broadcast(changedKeys: keys)
            }
        }
        store.synchronize()
    }

    public func data(forKey key: String) -> Data? {
        object(forKey: key) as? Data
    }

    /// Mirror a property list value, or remove the cloud copy for nil.
    public func mirror(_ value: Any?, forKey key: String) {
        guard let store else { return }
        guard accepts(value, forKey: key) else { return }
        if let value {
            store.set(value, forKey: key)
        } else {
            store.removeObject(forKey: key)
        }
    }

    public func object(forKey key: String) -> Any? {
        let value = store?.object(forKey: key)
        return accepts(value, forKey: key) ? value : nil
    }

    func accepts(_ value: Any?, forKey key: String) -> Bool {
        guard let data = value as? Data else { return true }
        guard data.count <= maximumDataBytes else {
            logger.error(
                "Rejecting oversized iCloud data for key \(key, privacy: .public): \(data.count) bytes exceeds \(self.maximumDataBytes)"
            )
            return false
        }
        return true
    }

    private func broadcast(changedKeys: [String]) {
        for key in changedKeys {
            NotificationCenter.default.post(
                name: Self.didChangeExternally, object: nil, userInfo: ["key": key]
            )
        }
    }
}

/// Tracks the generation and its one-way activation without touching iCloud.
nonisolated struct CloudSyncObservationState: Sendable {
    private enum Phase {
        case stopped
        case awaitingAvailability(UInt64)
        case activated(UInt64)
    }

    private var phase = Phase.stopped
    private var lastGeneration: UInt64 = 0

    var currentGeneration: UInt64? {
        switch phase {
        case .stopped: nil
        case let .awaitingAvailability(generation), let .activated(generation): generation
        }
    }

    mutating func start() -> UInt64? {
        guard case .stopped = phase else { return nil }
        lastGeneration &+= 1
        phase = .awaitingAvailability(lastGeneration)
        return lastGeneration
    }

    mutating func stop() {
        phase = .stopped
    }

    func isCurrent(_ candidate: UInt64) -> Bool {
        currentGeneration == candidate
    }

    func canActivate(_ candidate: UInt64) -> Bool {
        guard case let .awaitingAvailability(generation) = phase else { return false }
        return generation == candidate
    }

    mutating func activate(_ candidate: UInt64) -> Bool {
        guard canActivate(candidate) else { return false }
        phase = .activated(candidate)
        return true
    }
}

nonisolated enum CloudSyncEntitlementGate {
    static func allowsStore(runtimeDetected: Bool?, hostConfigured: Bool) -> Bool {
        runtimeDetected ?? hostConfigured
    }
}
