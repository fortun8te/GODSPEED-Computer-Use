import CoreServices
import XCTest
@testable import OpenComputerUseKit

final class AppDiscoveryTests: XCTestCase {
    /// list_apps asks Spotlight only for bundles used in the window and reads the values from the query. It must list
    /// what a scan of every application bundle, read item by item, lists.
    func testRecentAppsMatchAFullSpotlightScan() throws {
        let cutoff = AppDiscovery.recentUsageCutoff()
        let listed = try XCTUnwrap(AppDiscovery.SpotlightAppIndex.queryRecentApps(cutoffDate: cutoff)).map {
            "\($0.bundleIdentifier) \($0.lastUsed.map { "\($0)" } ?? "-") \($0.uses ?? -1)"
        }
        XCTAssertEqual(listed, fullScan(cutoff: cutoff))
    }

    func testStalledSpotlightRefreshIsBoundedAndShared() {
        let cache = AppDiscovery.SpotlightAppIndex.Cache()
        let gate = DispatchSemaphore(value: 0)
        let now = Date()
        let start = ProcessInfo.processInfo.systemUptime
        let first = cache.recent(cutoff: now, budget: .milliseconds(15)) {
            _ = gate.wait(timeout: .now() + 3)
            return [SpotlightAppRecord(name: "Fixture", bundleIdentifier: "test.fixture", lastUsed: now, uses: 3)]
        }
        XCTAssertTrue(first.isEmpty)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1)
        let unexpected: @Sendable () -> [SpotlightAppRecord]? = {
            XCTFail("A pending or warm lookup must share the first refresh")
            return nil
        }
        XCTAssertTrue(cache.recent(cutoff: now, budget: .milliseconds(0), load: unexpected).isEmpty)
        gate.signal()
        let warm = cache.recent(cutoff: now, budget: .seconds(2), load: unexpected)
        XCTAssertEqual(warm.map(\.bundleIdentifier), ["test.fixture"])
        XCTAssertTrue(cache.recent(cutoff: now.addingTimeInterval(1), load: unexpected).isEmpty)
    }

    private func fullScan(cutoff: Date) -> [String] {
        let ranking = "kMDItemLastUsedDate_Ranking" as CFString, uses = "kMDItemUseCount" as CFString
        let text = #"kMDItemContentType == "com.apple.application-bundle" && kMDItemFSName == "*.app""#
        guard let query = MDQueryCreate(kCFAllocatorDefault, text as CFString, nil, [ranking, uses] as CFArray) else { return [] }
        let scopes = ["/Applications", "/System/Applications", "/System/Library/CoreServices",
                      NSString(string: "~/Applications").expandingTildeInPath].filter { FileManager.default.fileExists(atPath: $0) }
        MDQuerySetSearchScope(query, scopes as CFArray, 0)
        MDQuerySetSortOptionFlagsForAttribute(query, ranking, kMDQueryReverseSortOrderFlag.rawValue)
        MDQuerySetSortOptionFlagsForAttribute(query, uses, kMDQueryReverseSortOrderFlag.rawValue)
        guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        var seen: Set<String> = []
        return (0..<MDQueryGetResultCount(query)).compactMap { index in
            let item = unsafeBitCast(MDQueryGetResultAtIndex(query, index)!, to: MDItem.self)
            guard let id = MDItemCopyAttribute(item, kMDItemCFBundleIdentifier) as? String, !id.isEmpty,
                  seen.insert(id.lowercased()).inserted,
                  let path = MDItemCopyAttribute(item, kMDItemPath) as? String else { return nil }
            let bundle = Bundle(url: URL(fileURLWithPath: path))
            guard bundle?.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true,
                  bundle?.object(forInfoDictionaryKey: "LSUIElement") as? Bool != true,
                  let lastUsed = MDItemCopyAttribute(item, ranking) as? Date ?? MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date,
                  lastUsed >= cutoff else { return nil }
            return "\(id) \(lastUsed) \((MDItemCopyAttribute(item, uses) as? NSNumber)?.intValue ?? -1)"
        }
    }
}
