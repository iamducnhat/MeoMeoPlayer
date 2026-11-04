import Foundation
import EmulatorCore

#if canImport(FoundationXML)
import FoundationXML
#endif

/// Errors raised while preparing the stock Android Emulator ICC profile.
///
/// The compiler only prepares a copy of the profile for one AVD.  It does not
/// write to the SDK image and it intentionally has no IMEI or attestation
/// setter.
public enum VirtualSIMCompilerError: Error, LocalizedError, Sendable {
    case imageDirectoryMissing(String)
    case outputDirectoryInsideImage(String)
    case outputDirectoryUnavailable(String)
    case templateNotFound(String)
    case templateUnreadable(String, String)
    case malformedTemplate(String)
    case missingElement(String)
    case invalidField(String, String)
    case inconsistentMCCMNC(mcc: String, mnc: String, imsi: String)
    case writeFailed(String, String)

    public var errorDescription: String? {
        switch self {
        case .imageDirectoryMissing(let path):
            return "Android system image directory is missing: \(path)"
        case .outputDirectoryInsideImage(let path):
            return "ICC profile output must be outside the read-only system image: \(path)"
        case .outputDirectoryUnavailable(let path):
            return "ICC profile output directory is not usable: \(path)"
        case .templateNotFound(let path):
            return "The system image has no supported modem-simulator ICC profile template: \(path)"
        case .templateUnreadable(let path, let reason):
            return "Cannot read ICC profile template at \(path): \(reason)"
        case .malformedTemplate(let reason):
            return "ICC profile template is malformed: \(reason)"
        case .missingElement(let element):
            return "ICC profile template is missing the required element: \(element)"
        case .invalidField(let field, let reason):
            return "Invalid \(field): \(reason)"
        case .inconsistentMCCMNC(let mcc, let mnc, let imsi):
            return "IMSI \(imsi) does not start with MCC/MNC \(mcc)\(mnc)"
        case .writeFailed(let path, let reason):
            return "Cannot write prepared ICC profile at \(path): \(reason)"
        }
    }
}

/// Compiles the supported identity part of the Android Emulator modem
/// simulator profile.
///
/// Stock emulator builds accept the resulting file through `-icc-profile`.
/// `DeviceIdentity.phoneNumber` is represented in EF_MSISDN when the stock
/// template exposes that record; the runtime may also pass the same value to
/// the emulator's independent `-phone-number` option.  IMEI, IMEISV, EID,
/// KeyMint and Play Integrity values are intentionally outside this compiler.
public enum VirtualSIMCompiler {
    public static let profileFileName = "iccprofile_for_sim0.xml"

    /// Prepare a private per-AVD copy of the stock ICC profile.
    ///
    /// Returns `nil` when no supported SIM override was requested.  When one
    /// or more of ICCID, IMSI, or MSISDN were supplied, the returned URL is a
    /// compiled/staged artifact for the emulator launch.  It is not evidence
    /// that Android framework getters, a modem service, or a remote trust
    /// service accepted the value.
    public static func prepare(
        identity: DeviceIdentity,
        image: AndroidSystemImage,
        outputDirectory: URL
    ) throws -> URL? {
        let iccid = normalized(identity.iccid)
        let imsi = normalized(identity.imsi)
        let phoneNumber = normalized(identity.phoneNumber)

        // Empty fields mean "use the image's profile".  In particular, the
        // default MCC/MNC values alone are not an override because this
        // compiler does not generate a numeric-operator file.
        guard !iccid.isEmpty || !imsi.isEmpty || !phoneNumber.isEmpty else {
            return nil
        }

        try validate(identity: identity, iccid: iccid, imsi: imsi, phoneNumber: phoneNumber)

        let imageDirectory = image.directory.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: imageDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw VirtualSIMCompilerError.imageDirectoryMissing(imageDirectory.path)
        }

        let output = outputDirectory.standardizedFileURL
        guard !isInside(output, imageDirectory) else {
            throw VirtualSIMCompilerError.outputDirectoryInsideImage(output.path)
        }

        let templateURL = try findTemplate(in: imageDirectory)
        let sourceData: Data
        do {
            sourceData = try Data(contentsOf: templateURL, options: [.mappedIfSafe])
        } catch {
            throw VirtualSIMCompilerError.templateUnreadable(templateURL.path, error.localizedDescription)
        }

        let document: XMLDocument
        do {
            document = try XMLDocument(data: sourceData, options: [.nodePreserveAll])
        } catch {
            throw VirtualSIMCompilerError.malformedTemplate(error.localizedDescription)
        }

        if !iccid.isEmpty {
            try compileICCID(iccid, in: document)
        }
        if !imsi.isEmpty {
            try compileIMSI(imsi, in: document)
        }
        if !phoneNumber.isEmpty {
            try compileMSISDN(phoneNumber, in: document)
        }

        let data = document.xmlData(options: [.nodePrettyPrint])

        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        } catch {
            throw VirtualSIMCompilerError.outputDirectoryUnavailable("\(output.path): \(error.localizedDescription)")
        }

        let destination = output.appendingPathComponent(profileFileName)
        do {
            try data.write(to: destination, options: [.atomic])
        } catch {
            throw VirtualSIMCompilerError.writeFailed(destination.path, error.localizedDescription)
        }
        return destination
    }

    // MARK: - Validation

    private static func validate(
        identity: DeviceIdentity,
        iccid: String,
        imsi: String,
        phoneNumber: String
    ) throws {
        if !iccid.isEmpty {
            guard isDigits(iccid), (19...20).contains(iccid.count) else {
                throw VirtualSIMCompilerError.invalidField(
                    "ICCID",
                    "expected 19 or 20 decimal digits"
                )
            }
        }

        if !imsi.isEmpty {
            guard isDigits(imsi), imsi.count == 15 else {
                throw VirtualSIMCompilerError.invalidField(
                    "IMSI",
                    "expected exactly 15 decimal digits"
                )
            }

            let mcc = normalized(identity.mcc)
            let mnc = normalized(identity.mnc)
            guard isDigits(mcc), mcc.count == 3 else {
                throw VirtualSIMCompilerError.invalidField(
                    "MCC",
                    "expected exactly 3 decimal digits when an IMSI is supplied"
                )
            }
            guard isDigits(mnc), (2...3).contains(mnc.count) else {
                throw VirtualSIMCompilerError.invalidField(
                    "MNC",
                    "expected 2 or 3 decimal digits when an IMSI is supplied"
                )
            }
            guard imsi.hasPrefix(mcc + mnc) else {
                throw VirtualSIMCompilerError.inconsistentMCCMNC(mcc: mcc, mnc: mnc, imsi: imsi)
            }
        }

        if !phoneNumber.isEmpty {
            let digits = phoneNumber.first == "+" ? String(phoneNumber.dropFirst()) : phoneNumber
            guard isDigits(digits), (3...20).contains(digits.count) else {
                throw VirtualSIMCompilerError.invalidField(
                    "MSISDN",
                    "expected 3 to 20 decimal digits, optionally prefixed with +"
                )
            }
        }
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isDigits(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy { ("0"..."9").contains($0) }
    }

    // MARK: - Template lookup and XML navigation

    private static let templateRelativePaths = [
        "data/misc/modem_simulator/iccprofile_for_sim0.xml",
        "data/etc/iccprofile_for_sim0.xml",
        "data/misc/modem_simulator/files/iccprofile_for_sim0.xml"
    ]

    private static func findTemplate(in imageDirectory: URL) throws -> URL {
        let candidates = templateRelativePaths.map {
            imageDirectory.appendingPathComponent($0)
        }
        if let found = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            return found
        }
        throw VirtualSIMCompilerError.templateNotFound(
            candidates.map(\.path).joined(separator: ", ")
        )
    }

    private static func descendants(named name: String, in node: XMLNode) -> [XMLElement] {
        var matches: [XMLElement] = []
        if let element = node as? XMLElement, element.name == name {
            matches.append(element)
        }
        for child in node.children ?? [] {
            matches.append(contentsOf: descendants(named: name, in: child))
        }
        return matches
    }

    private static func attribute(_ name: String, on element: XMLElement) -> String {
        element.attribute(forName: name)?.stringValue ?? ""
    }

    private static func element(named name: String, under parent: XMLNode) -> XMLElement? {
        descendants(named: name, in: parent).first
    }

    private static func elements(named name: String, under parent: XMLNode) -> [XMLElement] {
        descendants(named: name, in: parent)
    }

    // MARK: - ICCID / IMSI

    private static func compileICCID(_ value: String, in document: XMLDocument) throws {
        guard let ef = elements(named: "EF", under: document).first(where: {
            attribute("name", on: $0).uppercased() == "EF_ICCID"
        }) else {
            throw VirtualSIMCompilerError.missingElement("EF name=EF_ICCID")
        }
        guard let ccid = element(named: "CCID", under: ef) else {
            throw VirtualSIMCompilerError.missingElement("CCID under EF_ICCID")
        }
        ccid.stringValue = value

        // The stock profile contains both the special modem-cache value and
        // a normal EF_ICCID B0 response.  Keep them coherent when the latter
        // is present; templates without B0 still use the documented CCID ATC.
        if let simio = elements(named: "SIMIO", under: ef).first(where: {
            attribute("cmd", on: $0).uppercased() == "B0"
        }) {
            let payload = encodeSwappedBCD(value)
            try replaceResponsePayload(in: simio, with: payload, expectedBytes: 10)
        }
    }

    private static func compileIMSI(_ value: String, in document: XMLDocument) throws {
        guard let ef = elements(named: "EF", under: document).first(where: {
            attribute("name", on: $0).uppercased() == "EF_IMSI"
        }) else {
            throw VirtualSIMCompilerError.missingElement("EF name=EF_IMSI")
        }
        guard let cimi = element(named: "CIMI", under: ef) else {
            throw VirtualSIMCompilerError.missingElement("CIMI under EF_IMSI")
        }
        cimi.stringValue = value
    }

    // MARK: - EF_MSISDN

    private static func compileMSISDN(_ value: String, in document: XMLDocument) throws {
        guard let ef = elements(named: "EF", under: document).first(where: {
            attribute("name", on: $0).uppercased() == "EF_MSISDN"
        }) else {
            throw VirtualSIMCompilerError.missingElement("EF name=EF_MSISDN")
        }
        guard let simio = elements(named: "SIMIO", under: ef).first(where: {
            attribute("cmd", on: $0).uppercased() == "B2" &&
            attribute("p1", on: $0).uppercased() == "1"
        }) else {
            throw VirtualSIMCompilerError.missingElement("EF_MSISDN SIMIO cmd=B2 p1=1")
        }

        let rawPayload = try responsePayload(from: simio)
        let existingBytes = try hexBytes(rawPayload)
        let recordSize = parseHex(attribute("p3", on: simio)) ?? existingBytes.count
        guard recordSize == existingBytes.count, recordSize >= 14 else {
            throw VirtualSIMCompilerError.malformedTemplate(
                "EF_MSISDN record length does not match its SIMIO payload"
            )
        }

        let calledParty = encodeCalledPartyBCD(value)
        let footerOffset = recordSize - 14
        // EF_MSISDN uses the same ADN-like 14-byte footer as the framework's
        // AdnRecord encoder: length, TON/NPI, packed number, capability ID,
        // and extension record ID.  Keep the alpha/tag bytes from the image.
        var bytes = existingBytes
        for index in footerOffset..<recordSize {
            bytes[index] = 0xFF
        }
        guard footerOffset + 1 + calledParty.count <= recordSize else {
            throw VirtualSIMCompilerError.invalidField("MSISDN", "does not fit the template's EF_MSISDN record")
        }
        bytes[footerOffset] = UInt8(calledParty.count)
        for (offset, byte) in calledParty.enumerated() {
            bytes[footerOffset + 1 + offset] = byte
        }
        try replaceResponsePayload(in: simio, with: hexString(bytes), expectedBytes: recordSize)
    }

    /// Return the response body after the status prefix (for example, after
    /// `144,0,`) while retaining the prefix for a rewritten SIMIO response.
    private static func responsePayload(from simio: XMLElement) throws -> String {
        let raw = (simio.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comma = raw.lastIndex(of: ",") else {
            throw VirtualSIMCompilerError.malformedTemplate("SIMIO response has no status/data separator")
        }
        let payload = String(raw[raw.index(after: comma)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty, payload.count.isMultiple(of: 2), payload.allSatisfy({ $0.isHexDigit }) else {
            throw VirtualSIMCompilerError.malformedTemplate("SIMIO response contains invalid hexadecimal data")
        }
        return payload.uppercased()
    }

    private static func replaceResponsePayload(
        in simio: XMLElement,
        with payload: String,
        expectedBytes: Int
    ) throws {
        let raw = (simio.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comma = raw.lastIndex(of: ",") else {
            throw VirtualSIMCompilerError.malformedTemplate("SIMIO response has no status/data separator")
        }
        let oldPayload = String(raw[raw.index(after: comma)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard oldPayload.count == expectedBytes * 2,
              oldPayload.allSatisfy({ $0.isHexDigit }),
              payload.count == expectedBytes * 2,
              payload.allSatisfy({ $0.isHexDigit }) else {
            throw VirtualSIMCompilerError.malformedTemplate("SIMIO response length does not match its record")
        }
        let prefix = String(raw[..<raw.index(after: comma)])
        simio.stringValue = prefix + payload.uppercased()
    }

    private static func hexBytes(_ value: String) throws -> [UInt8] {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count.isMultiple(of: 2), normalized.allSatisfy({ $0.isHexDigit }) else {
            throw VirtualSIMCompilerError.malformedTemplate("SIMIO response contains invalid hexadecimal data")
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(normalized.count / 2)
        var index = normalized.startIndex
        while index < normalized.endIndex {
            let next = normalized.index(index, offsetBy: 2)
            guard let byte = UInt8(normalized[index..<next], radix: 16) else {
                throw VirtualSIMCompilerError.malformedTemplate("SIMIO response contains an invalid byte")
            }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    private static func parseHex(_ value: String) -> Int? {
        Int(value.trimmingCharacters(in: .whitespacesAndNewlines), radix: 16)
    }

    /// ICCID is stored as swapped BCD in EF_ICCID: digit 1 occupies the low
    /// nibble of the first byte.  An odd final digit uses an F high nibble.
    private static func encodeSwappedBCD(_ value: String) -> String {
        let digits = Array(value)
        var result = ""
        result.reserveCapacity((digits.count + 1) / 2 * 2)
        var index = 0
        while index < digits.count {
            let first = digits[index]
            let second = index + 1 < digits.count ? digits[index + 1] : "F"
            result.append(second)
            result.append(first)
            index += 2
        }
        return result.uppercased()
    }

    /// Encode the EF_MSISDN ADN-like footer using the same called-party BCD
    /// layout used by Android's framework AdnRecord implementation.
    private static func encodeCalledPartyBCD(_ value: String) -> [UInt8] {
        let international = value.first == "+"
        let digits = Array(international ? value.dropFirst() : Substring(value))
        var bytes: [UInt8] = [international ? 0x91 : 0x81]
        var index = 0
        while index < digits.count {
            let low = UInt8(String(digits[index]))!
            let high: UInt8 = index + 1 < digits.count ? UInt8(String(digits[index + 1]))! : 0x0F
            bytes.append((high << 4) | low)
            index += 2
        }
        return bytes
    }

    private static func hexString(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
    }

    private static func isInside(_ candidate: URL, _ root: URL) -> Bool {
        let candidatePath = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        return candidatePath == rootPath || candidatePath.hasPrefix(rootPath + "/")
    }
}
