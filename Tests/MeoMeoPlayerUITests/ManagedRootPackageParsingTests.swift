import XCTest
@testable import OrbitApp

final class ManagedRootPackageParsingTests: XCTestCase {
    func testPackageManagerRowsKeepSharedUIDScopeAndDeduplicatePackages() {
        let rows = AppModel.parseManagedRootPackages("""
        package:com.android.vending uid:10114
        package:com.google.android.gms uid:10120
        package:com.google.android.gsf uid:10120
        package:com.google.android.gms uid:10120
        package:com.android.settings uid:1000
        """)

        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows.first(where: { $0.packageName == "com.android.vending" })?.uid, 10114)
        XCTAssertEqual(Set(rows.filter { $0.uid == 10120 }.map(\.packageName)),
                       ["com.google.android.gms", "com.google.android.gsf"])
        XCTAssertFalse(rows.first(where: { $0.packageName == "com.android.settings" })?.isGrantable ?? true)
    }

    func testConflictingUIDSnapshotsCannotBecomeGrantTargets() {
        let rows = AppModel.parseManagedRootPackages("""
        package:dev.meomeoplayer.probe uid:10101
        package:dev.meomeoplayer.probe uid:10102
        package:dev.meomeoplayer.stable uid:10103
        """)

        XCTAssertFalse(rows.contains(where: { $0.packageName == "dev.meomeoplayer.probe" }))
        XCTAssertEqual(rows.first(where: { $0.packageName == "dev.meomeoplayer.stable" })?.uid, 10103)
    }

    func testMissingMalformedAndOutOfRangeUIDsAreNeverGrantable() {
        let rows = AppModel.parseManagedRootPackages("""
        package:dev.example.missing
        package:dev.example.negative uid:-1
        package:dev.example.overflow uid:2147483648
        package:dev.example.conflict uid:10101 uid:10102
        package:dev.example.malformed uid:10101x
        package:dev.example.system uid:0
        """)

        XCTAssertEqual(rows.count, 6)
        XCTAssertTrue(rows.allSatisfy { !$0.isGrantable && $0.uid == nil })
    }

    func testInvalidPackageNamesAndUnrelatedOutputCannotBecomeGrantTargets() {
        let rows = AppModel.parseManagedRootPackages("""
        error: device offline
        package:dev.example;other uid:10101
        package:dev..example uid:10101
        package:0dev.example uid:10101
        package:dev.example.good_name uid:10102
        """)

        XCTAssertEqual(rows.map(\.packageName), ["dev.example.good_name"])
        XCTAssertTrue(rows[0].isGrantable)
    }
}
