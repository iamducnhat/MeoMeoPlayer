import AppKit
import SwiftUI

/// A resolution-independent, offline icon used by the MeoMeoPlayer UI.
///
/// The argument accepts both the legacy SF Symbol spelling used by the first
/// UI pass (for example `checkmark.shield.fill`) and a small set of semantic
/// Phosphor names (for example `shield-check-fill`).  The adapter deliberately
/// has no SF Symbols fallback: a missing asset is visible in debug builds and
/// resolves to the bundled Phosphor question mark so a packaging mistake is
/// deterministic and offline.
struct MeoIcon: View {
    private let name: String
    private let size: CGFloat

    init(_ name: String, size: CGFloat = 16) {
        self.name = name
        self.size = max(1, size)
    }

    var body: some View {
        Image(nsImage: MeoIconCache.image(for: MeoIconCatalog.asset(for: name)))
            .resizable()
            .renderingMode(.template)
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Label-shaped wrapper that keeps SwiftUI's native LabelStyle behaviour,
/// while swapping only the icon rendering implementation.
struct MeoLabel: View {
    private let title: String
    private let icon: String
    private let iconSize: CGFloat

    init(_ title: String, icon: String, iconSize: CGFloat = 16) {
        self.title = title
        self.icon = icon
        self.iconSize = iconSize
    }

    /// Temporary migration spelling for call sites that still use the
    /// systemImage argument label. It is still resolved to Phosphor assets.
    init(_ title: String, systemImage: String, iconSize: CGFloat = 16) {
        self.init(title, icon: systemImage, iconSize: iconSize)
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            // Native menus, tab items and toolbars extract the underlying
            // NSImage and may ignore SwiftUI frame modifiers. Give them an
            // Image with a real point size, while retaining its PDF backing.
            Image(nsImage: MeoIconCache.image(for: MeoIconCatalog.asset(for: icon), pointSize: iconSize))
                .renderingMode(.template)
        }
    }
}

private enum MeoIconCatalog {
    /// SF Symbol names that appear in the existing views, mapped by meaning
    /// rather than by silhouette. This makes the visual language consistent
    /// even while a view is being migrated from `Image(systemName:)`.
    private static let legacy: [String: String] = [
        "app.badge": "app-window",
        "arrow.clockwise": "arrow-clockwise",
        "arrow.down.app": "download-simple",
        "arrow.down.circle": "arrow-circle-down",
        "arrow.down.to.line.compact": "arrow-line-down",
        "arrow.up.right.square": "arrow-square-out",
        "camera": "camera",
        "checkmark.circle.fill": "check-circle-fill",
        "checkmark.seal": "seal-check",
        "checkmark.seal.fill": "seal-check-fill",
        "checkmark.shield": "shield-check",
        "checkmark.shield.fill": "shield-check-fill",
        "chevron.backward": "caret-left",
        "circle.inset.filled": "circle-fill",
        "clock.arrow.circlepath": "clock-counter-clockwise",
        "cpu": "cpu",
        "cursorarrow.click": "cursor-click",
        "display": "desktop",
        "display.trianglebadge.exclamationmark": "monitor",
        "doc.on.doc": "copy",
        "ellipsis.circle": "dots-three-circle",
        "exclamationmark.circle": "warning-circle",
        "exclamationmark.triangle": "warning",
        "exclamationmark.triangle.fill": "warning-fill",
        "gearshape": "gear",
        "hand.raised": "hand",
        "house": "house",
        "info.circle": "info",
        "internaldrive": "hard-drive",
        "iphone": "device-mobile",
        "iphone.badge.plus": "device-mobile",
        "iphone.gen3": "device-mobile",
        "iphone.gen3.radiowaves.left.and.right": "devices",
        "keyboard": "keyboard",
        "location": "map-pin",
        "lock.shield": "lock-key",
        "magnifyingglass": "magnifying-glass",
        "memorychip": "memory",
        "minus.circle": "minus-circle",
        "network": "network",
        "pause.circle.fill": "pause-circle-fill",
        "pause.fill": "pause-fill",
        "person.2.badge.key": "user-circle-gear",
        "person.crop.circle": "user-circle",
        "person.crop.circle.badge.checkmark": "user-circle",
        "play.fill": "play-fill",
        "plus": "plus",
        "power": "power",
        "questionmark.circle": "question",
        "questionmark.diamond": "question",
        "rectangle.3.group": "squares-four",
        "rectangle.stack": "stack",
        "seal.check": "seal-check",
        "shield": "shield",
        "shippingbox": "package",
        "shippingbox.fill": "package-fill",
        "slider.horizontal.3": "sliders-horizontal",
        "speaker.wave.2": "speaker-high",
        "square.and.arrow.down": "download-simple",
        "square.stack.3d.up": "stack",
        "square.stack.3d.up.slash": "stack",
        "stop.fill": "stop-fill",
        "switch.2": "toggle-right",
        "terminal": "terminal",
        "terminal.fill": "terminal-fill",
        "text.alignleft": "text-align-left",
        "trash": "trash",
        "user.circle": "user-circle",
        "users": "users-three",
        "waveform.path.ecg": "waveform",
        "wifi.slash": "wifi-slash",
        "xmark": "x",
        "xmark.circle": "x-circle",
        "xmark.circle.fill": "x-circle-fill",
    ]

    static func asset(for rawName: String) -> String {
        let key = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let mapped = legacy[key] { return mapped }

        // Allow call sites to use a Phosphor stem directly. The list is kept
        // explicit so a typo cannot cause a network lookup or arbitrary file
        // access from the resource bundle.
        if knownAssets.contains(key) { return key }
        let normalized = key.replacingOccurrences(of: ".", with: "-")
        if knownAssets.contains(normalized) { return normalized }
        #if DEBUG
        assertionFailure("Unknown MeoIcon name: \(rawName)")
        #endif
        return "question"
    }

    private static let knownAssets: Set<String> = [
        "video-camera", "record", "folder-open", "file-arrow-up", "file-arrow-down", "game-controller",
        "app-window", "app-window-fill", "arrow-circle-down", "arrow-circle-down-fill",
        "arrow-clockwise", "arrow-line-down", "arrow-square-out", "camera", "camera-fill",
        "caret-left", "check-circle", "check-circle-fill", "circle", "circle-fill",
        "clock-counter-clockwise", "copy", "cpu", "cursor-click", "desktop", "device-mobile",
        "device-mobile-fill", "devices", "dots-three-circle", "dots-three-circle-fill",
        "download-simple", "gear", "gear-fill", "hand", "hard-drive", "house", "house-fill",
        "info", "keyboard", "lock-key", "magnifying-glass", "map-pin", "memory", "minus-circle",
        "monitor", "network", "package", "package-fill", "pause", "pause-circle", "pause-circle-fill",
        "pause-fill", "person", "play", "play-fill", "plus", "power", "question", "seal-check",
        "seal-check-fill", "shield", "shield-check", "shield-check-fill", "sliders-horizontal",
        "speaker-high", "squares-four", "stack", "star", "stop", "stop-fill", "terminal", "terminal-fill",
        "text-align-left", "trash", "toggle-right", "user-circle", "user-circle-gear", "users-three",
        "arrows-in", "arrows-out", "crosshair", "warning", "warning-circle", "warning-fill", "waveform", "wifi-slash", "x", "x-circle",
        "x-circle-fill",
    ]
}

private final class MeoIconCache {
    private static let cache = NSCache<NSString, NSImage>()
    private static let placeholder = "question"

    static func image(for asset: String, pointSize: CGFloat = 16) -> NSImage {
        let size = max(1, min(72, pointSize))
        let key = "\(asset)@\(size)" as NSString
        if let cached = cache.object(forKey: key) { return cached }

        if let image = load(asset: asset) {
            image.size = NSSize(width: size, height: size)
            image.isTemplate = true
            cache.setObject(image, forKey: key)
            return image
        }

        #if DEBUG
        assertionFailure("Missing bundled Phosphor icon asset: \(asset).pdf")
        #endif

        if let fallback = load(asset: placeholder) {
            fallback.size = NSSize(width: size, height: size)
            fallback.isTemplate = true
            cache.setObject(fallback, forKey: key)
            return fallback
        }

        // This path means the resources themselves are incomplete. Returning
        // an empty template keeps the UI deterministic without introducing an
        // SF Symbol fallback; the debug assertion above points to the cause.
        let empty = NSImage(size: NSSize(width: size, height: size))
        empty.isTemplate = true
        cache.setObject(empty, forKey: key)
        return empty
    }

    private static func load(asset: String) -> NSImage? {
        // The development SwiftPM bundle preserves the copied Resources
        // directory, while build-app.sh places the same tree in the app's
        // explicit OrbitAppResources directory. Try the installed app first
        // so a stale SwiftPM cache can never win over the app's own assets.
        let installedURL = InstanceAppBundle.resourceURL(
            forResource: asset,
            withExtension: "pdf",
            subdirectory: "OrbitAppResources/Phosphor"
        )
        return InstanceAppBundle.firstAvailableResource(
            preferred: installedURL,
            fallback: {
                // Resolve SwiftPM resources only after the packaged app path
                // has failed.  This keeps a resource-free child from touching
                // an accessor whose generated missing-bundle branch traps.
                guard let bundle = InstanceAppBundle.swiftPackageResourceBundle() else { return [] }
                return [
                    bundle.url(forResource: asset, withExtension: "pdf", subdirectory: "Resources/Phosphor"),
                    bundle.url(forResource: asset, withExtension: "pdf", subdirectory: "Phosphor"),
                ].compactMap { $0 }
            },
            load: { NSImage(contentsOf: $0) }
        )
    }
}
