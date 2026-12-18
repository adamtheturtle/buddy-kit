//
//  CloudSyncMergeTests.swift
//  BuddyAppKitTests
//
//  Ported from the coderpad iCloud-sync suite: the pure merge helpers that move
//  per-account collections between their local (UUID-keyed) and cloud (sync-id-keyed)
//  forms. The Account-specific `syncID` derivation stays in the app; only the
//  domain-neutral merge algebra moved here.
//

import BuddyAppKit
import Foundation
import Testing

@Suite("Cloud sync merge")
struct CloudSyncMergeTests {
    @Test func `only first owners round trip and unmatched data stays local`() {
        let keys = ["one", "two", "draft", "other", "one"]
        let index = AccountSyncIdentityIndex(accounts: keys, id: { $0 }) { key in
            switch key {
            case "draft": ""
            case "other": "second"
            default: "shared"
            }
        }
        #expect(index.accountIDsBySyncID == ["shared": "one", "second": "other"])
        #expect(index.syncIDsByAccountID == ["one": "shared", "other": "second"])
        #expect(index.localOnlyAccountIDs == ["draft", "two"])
        #expect(index.toCloud(["one": 1, "two": 2, "draft": 3, "other": 4, "removed": 5]) == [
            "shared": 1, "second": 4,
        ])
    }

    @Test
    func `timestamp merge keeps the most recent open per item across devices`() {
        let local = UUID()
        let identity = "host|jane@acme.com"
        let earlier = Date(timeIntervalSince1970: 1000)
        let later = Date(timeIntervalSince1970: 2000)

        let merged = CloudSyncMerge.mergeTimestamps(
            cloud: [identity: ["pad-1": later, "pad-2": earlier, "pad-3": later]],
            into: [local: ["pad-1": earlier, "pad-2": later]],
        ) { $0 == identity ? local : nil }

        // pad-1 advances to the newer cloud time, pad-2 keeps the newer local time, and
        // the cloud-only pad-3 is adopted — never an older time winning.
        #expect(merged[local] == ["pad-1": later, "pad-2": later, "pad-3": later])
    }

    @Test
    func `timestamp merge adopts cloud history for an empty account and ignores unknown ones`() {
        let local = UUID()
        let identity = "host|jane@acme.com"
        let opened = Date(timeIntervalSince1970: 5000)

        let adopted = CloudSyncMerge.mergeTimestamps(
            cloud: [identity: ["pad-9": opened]],
            into: [:],
        ) { $0 == identity ? local : nil }
        #expect(adopted[local] == ["pad-9": opened])

        let unchanged = CloudSyncMerge.mergeTimestamps(
            cloud: ["host|other@acme.com": ["pad-7": opened]],
            into: [local: ["pad-1": opened]],
        ) { _ in nil }
        #expect(unchanged == [local: ["pad-1": opened]])
    }
}
