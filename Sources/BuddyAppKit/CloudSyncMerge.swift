//
//  CloudSyncMerge.swift
//  BuddyAppKit
//

import Foundation

/// A snapshot of the accounts that can round-trip through a shared cloud key.
/// Resolve identities once per sync operation, in account order. The first
/// account owns a shared identity. Keep later claimants and drafts local.
public nonisolated struct AccountSyncIdentityIndex<ID: Hashable & Sendable>: Sendable {
    public let syncIDsByAccountID: [ID: String]
    public let accountIDsBySyncID: [String: ID]
    public let localOnlyAccountIDs: Set<ID>

    public init<Account>(accounts: [Account], id: (Account) -> ID, syncID: (Account) -> String) {
        var forward: [ID: String] = [:]
        var reverse: [String: ID] = [:]
        var localOnly: Set<ID> = []
        for account in accounts {
            let key = id(account)
            guard forward[key] == nil, !localOnly.contains(key) else { continue }
            let identity = syncID(account)
            guard !identity.isEmpty, reverse[identity] == nil else {
                localOnly.insert(key)
                continue
            }
            forward[key] = identity
            reverse[identity] = key
        }
        syncIDsByAccountID = forward
        accountIDsBySyncID = reverse
        localOnlyAccountIDs = localOnly
    }

    /// Project only accounts that own a cloud identity.
    public func toCloud<Value>(_ local: [ID: Value]) -> [String: Value] {
        var cloud: [String: Value] = [:]
        for (key, value) in local {
            guard let identity = syncIDsByAccountID[key] else { continue }
            cloud[identity] = value
        }
        return cloud
    }
}

public nonisolated enum CloudSyncMerge {
    /// Merges a cloud "last activity" blob (sync id -> item id -> date) into the local
    /// per-`UUID` one, keeping the MOST RECENT timestamp per item so an action taken on
    /// any device wins everywhere. Unlike the array merges this is a last-writer-by-
    /// recency union: monotonic, so no recorded timestamp is ever lost, and an older
    /// cloud copy never resurrects a superseded value.
    public static func mergeTimestamps(
        cloud: [String: [String: Date]],
        into local: [UUID: [String: Date]],
        uuidForSyncID: (String) -> UUID?,
    ) -> [UUID: [String: Date]] {
        var merged = local
        for (identity, cloudDates) in cloud {
            guard let uuid = uuidForSyncID(identity) else { continue }

            var dates = merged[uuid] ?? [:]
            for (itemID, date) in cloudDates where date > (dates[itemID] ?? .distantPast) {
                dates[itemID] = date
            }
            merged[uuid] = dates
        }
        return merged
    }
}
