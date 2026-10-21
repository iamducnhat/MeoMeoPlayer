import Foundation

/// The host-side connection details exposed by the developer window.
///
/// A running MeoMeoPlayer guest is registered with the private ADB server that
/// the runtime starts for that instance.  It is therefore already addressable
/// by `-P` and `-s`; asking users to run `adb connect 127.0.0.1:<port>` would
/// describe a different transport and can accidentally touch a global ADB
/// server.  This value type keeps that distinction explicit and gives the UI
/// one tested place to build copyable, POSIX-safe commands.
struct ADBConnectionInfo: Equatable, Sendable {
    static let loopbackHost = "127.0.0.1"

    let adbExecutable: String
    let host: String
    let port: Int?
    let serial: String

    init(
        adbExecutable: String = "adb",
        host: String = ADBConnectionInfo.loopbackHost,
        port: Int?,
        serial: String
    ) {
        self.adbExecutable = adbExecutable.isEmpty ? "adb" : adbExecutable
        self.host = host.isEmpty ? Self.loopbackHost : host
        self.port = port
        self.serial = serial
    }

    var hasEndpoint: Bool {
        guard let port else { return false }
        return (1...65_535).contains(port) && !serial.isEmpty
    }

    var endpoint: String {
        guard let port else { return "Not available" }
        return "\(host):\(port)"
    }

    var serverDescription: String {
        guard hasEndpoint else { return "Private server is not allocated" }
        return "Private local ADB server"
    }

    /// Builds a command for the standard local ADB client.  Every token is
    /// quoted as a shell word, including flags, so a path or serial copied
    /// from this string cannot become shell syntax.
    func shellCommand(arguments: [String] = ["shell"]) -> String? {
        guard hasEndpoint, !arguments.isEmpty else { return nil }
        let tokens = [adbExecutable, "-H", host, "-P", String(port!), "-s", serial] + arguments
        return tokens.map(Self.shellQuote).joined(separator: " ")
    }

    var shellCommand: String? { shellCommand() }

    var devicesCommand: String? {
        guard hasEndpoint else { return nil }
        let tokens = [adbExecutable, "-H", host, "-P", String(port!),
                      "devices", "-l"]
        return tokens.map(Self.shellQuote).joined(separator: " ")
    }

    var propertyCommand: String? {
        shellCommand(arguments: ["shell", "getprop", "ro.product.model"])
    }

    static func shellQuote(_ value: String) -> String {
        guard !value.isEmpty else { return "''" }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
