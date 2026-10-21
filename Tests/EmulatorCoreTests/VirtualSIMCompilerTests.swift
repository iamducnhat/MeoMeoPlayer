import Foundation
import XCTest
import EmulatorCore
import EmulatorPlatform

#if canImport(FoundationXML)
import FoundationXML
#endif

final class VirtualSIMCompilerTests: XCTestCase {
    private var fixtureRoot: URL!
    private var image: AndroidSystemImage!
    private var templateURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        fixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-virtual-sim-\(UUID().uuidString)", isDirectory: true)
        let modemDirectory = fixtureRoot
            .appendingPathComponent("image/data/misc/modem_simulator", isDirectory: true)
        try FileManager.default.createDirectory(at: modemDirectory, withIntermediateDirectories: true)
        templateURL = modemDirectory.appendingPathComponent(VirtualSIMCompiler.profileFileName)
        try writeTemplate(to: templateURL)
        image = AndroidSystemImage(
            package: "system-images;android-36;google_apis;arm64-v8a",
            apiLevel: 36,
            variant: "google_apis",
            abi: "arm64-v8a",
            directory: fixtureRoot.appendingPathComponent("image", isDirectory: true)
        )
    }

    override func tearDownWithError() throws {
        if let fixtureRoot {
            try? FileManager.default.removeItem(at: fixtureRoot)
        }
        try super.tearDownWithError()
    }

    func testNoSupportedOverrideReturnsNilWithoutCreatingOutput() throws {
        let output = fixtureRoot.appendingPathComponent("avd", isDirectory: true)
        let identity = DeviceIdentity()

        let result = try VirtualSIMCompiler.prepare(
            identity: identity,
            image: image,
            outputDirectory: output
        )

        XCTAssertNil(result)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testCompilesSimValuesAndPreservesTheReadOnlyTemplate() throws {
        let sourceBefore = try Data(contentsOf: templateURL)
        let output = fixtureRoot.appendingPathComponent("avd", isDirectory: true)
        var identity = DeviceIdentity()
        identity.iccid = "89014103211118510720"
        identity.imsi = "310260123456789"
        identity.mcc = "310"
        identity.mnc = "260"
        identity.phoneNumber = "+84912345678"

        let result = try XCTUnwrap(
            VirtualSIMCompiler.prepare(
                identity: identity,
                image: image,
                outputDirectory: output
            )
        )
        let compiled = try Data(contentsOf: result)

        // The compiler only writes the private per-AVD copy.
        XCTAssertEqual(try Data(contentsOf: templateURL), sourceBefore)
        XCTAssertNotEqual(compiled, sourceBefore)

        let document = try XMLDocument(data: compiled, options: [.nodePreserveAll])
        let ccid = try XCTUnwrap(element(named: "CCID", in: document))
        let cimi = try XCTUnwrap(element(named: "CIMI", in: document))
        XCTAssertEqual(ccid.stringValue, identity.iccid)
        XCTAssertEqual(cimi.stringValue, identity.imsi)
        XCTAssertNotNil(element(named: "PinProfile", in: document))

        let msisdnEF = try XCTUnwrap(element(named: "EF_MSISDN", in: document))
        let msisdnSIMIO = try XCTUnwrap(
            elements(named: "SIMIO", in: msisdnEF).first {
                $0.attribute(forName: "cmd")?.stringValue == "B2" &&
                $0.attribute(forName: "p1")?.stringValue == "1"
            }
        )
        let msisdnResponse = try XCTUnwrap(msisdnSIMIO.stringValue)
        XCTAssertTrue(msisdnResponse.contains("914819325476F8"))

        // A second parse/serialize pass remains a valid ICC document and the
        // non-identity profile nodes survive the round trip.
        let roundTrip = document.xmlData(options: [.nodePrettyPrint])
        let reparsed = try XMLDocument(data: roundTrip, options: [.nodePreserveAll])
        XCTAssertEqual(element(named: "CIMI", in: reparsed)?.stringValue, identity.imsi)
        XCTAssertEqual(element(named: "PINCODE", in: reparsed)?.stringValue, "1234")
    }

    func testUpdatesTheStockEFICCIDResponseAlongsideCCID() throws {
        let output = fixtureRoot.appendingPathComponent("avd", isDirectory: true)
        var identity = DeviceIdentity()
        identity.iccid = "89014103211118510720"

        let result = try XCTUnwrap(
            try VirtualSIMCompiler.prepare(identity: identity, image: image, outputDirectory: output)
        )
        let document = try XMLDocument(data: Data(contentsOf: result), options: [.nodePreserveAll])
        let iccidEF = try XCTUnwrap(element(named: "EF_ICCID", in: document))
        let b0 = try XCTUnwrap(elements(named: "SIMIO", in: iccidEF).first)
        XCTAssertTrue(b0.stringValue?.contains("98101430121181157002") == true)
    }

    func testRejectsInvalidLengthsAndMCCMNC() throws {
        let output = fixtureRoot.appendingPathComponent("avd", isDirectory: true)

        var invalidICCID = DeviceIdentity()
        invalidICCID.iccid = "123"
        XCTAssertThrowsError(
            try VirtualSIMCompiler.prepare(identity: invalidICCID, image: image, outputDirectory: output)
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("ICCID"))
        }

        var inconsistentIMSI = DeviceIdentity()
        inconsistentIMSI.imsi = "310260123456789"
        inconsistentIMSI.mcc = "452"
        inconsistentIMSI.mnc = "04"
        XCTAssertThrowsError(
            try VirtualSIMCompiler.prepare(identity: inconsistentIMSI, image: image, outputDirectory: output)
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("MCC/MNC"))
        }

        var invalidPhone = DeviceIdentity()
        invalidPhone.phoneNumber = "+84-912345678"
        XCTAssertThrowsError(
            try VirtualSIMCompiler.prepare(identity: invalidPhone, image: image, outputDirectory: output)
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("MSISDN"))
        }
    }

    func testRefusesToWriteInsideTheSystemImage() throws {
        var identity = DeviceIdentity()
        identity.iccid = "89014103211118510720"
        XCTAssertThrowsError(
            try VirtualSIMCompiler.prepare(
                identity: identity,
                image: image,
                outputDirectory: image.directory.appendingPathComponent("data/misc", isDirectory: true)
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("outside"))
        }
    }

    // MARK: - Fixture helpers

    private func writeTemplate(to url: URL) throws {
        let officialTemplate = """
        <IccProfile>
            <MF path="3F00">
                <EF name="EF_ICCID" id="2FE2" structure="transparent">
                    <SIMIO cmd="B0" p1="0" p2="0" p3="A" data="">144,0,98683081462002318379</SIMIO>
                    <CCID>89860318640220133897</CCID>
                </EF>
            </MF>
            <ADF name="USIM" path="7FFF">
                <EF name="EF_IMSI" id="6F07" structure="transparent">
                    <CIMI>310260000000000</CIMI>
                </EF>
                <EF name="EF_MSISDN" id="6F40" structure="linear fixed">
                    <SIMIO cmd="C0" p1="0" p2="0" p3="F" data="">144,0,621982054221001C0283026F408A01058B036F0605800200388800</SIMIO>
                    <SIMIO cmd="B2" p1="1" p2="4" p3="1C" data="">144,0,000000000000000000000000000007915155214365F7FFFFFFFFFFFF</SIMIO>
                </EF>
            </ADF>
            <PinProfile>
                <PINCODE>1234</PINCODE>
            </PinProfile>
        </IccProfile>
        """
        try officialTemplate.data(using: .utf8)!.write(to: url, options: [.atomic])
    }

    private func element(named name: String, in node: XMLNode) -> XMLElement? {
        if let element = node as? XMLElement, element.name == name || element.attribute(forName: "name")?.stringValue == name {
            return element
        }
        for child in node.children ?? [] {
            if let result = element(named: name, in: child) {
                return result
            }
        }
        return nil
    }

    private func elements(named name: String, in node: XMLNode) -> [XMLElement] {
        var matches: [XMLElement] = []
        if let element = node as? XMLElement, element.name == name {
            matches.append(element)
        }
        for child in node.children ?? [] {
            matches.append(contentsOf: elements(named: name, in: child))
        }
        return matches
    }
}
