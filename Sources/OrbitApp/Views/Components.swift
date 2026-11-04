import AppKit
import SwiftUI
import EmulatorCore

struct PhaseIndicator: View {
    let phase: DevicePhase
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(phase.title)
                .lineLimit(1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(color)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(color.opacity(0.08), in: Capsule())
        .accessibilityElement(children: .combine)
    }
    private var color: Color {
        switch phase {
        case .running: return .green
        case .failed: return .red
        case .paused: return .orange
        case .preparing, .starting, .booting, .stopping: return .accentColor
        case .stopped: return .secondary.opacity(0.65)
        }
    }
}

struct SectionCaption: View {
    var text: String
    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
    }
}

struct InfoRow: View {
    let title: String
    let value: String
    var monospaced = false
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value.isEmpty ? "Unavailable" : value)
                .font(monospaced ? .system(.body, design: .monospaced) : .body)
                .foregroundStyle(.primary).textSelection(.enabled)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct HelpLabel: View {
    let text: String
    let help: String
    var body: some View {
        HStack(spacing: 5) {
            Text(text)
            MeoIcon("info.circle", size: 12).foregroundStyle(.secondary).help(help)
        }
        .accessibilityElement(children: .combine).accessibilityHint(help)
    }
}

struct EmptyState: View {
    let symbol: String
    let title: String
    let message: String
    var body: some View {
        VStack(spacing: 13) {
            MeoIcon(symbol, size: 36).foregroundStyle(.secondary)
                .frame(width: 72, height: 72)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 18))
            Text(title).font(.title3.weight(.semibold))
            Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
        }.padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ErrorBanner: View {
    let message: String
    var dismiss: (() -> Void)?
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            MeoIcon("exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 8) {
                Text(message).textSelection(.enabled)
                if let destination = MacPermissionDestination.recovery(for: message) {
                    PermissionRecoveryHint(destination: destination)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if let dismiss {
                Button(action: dismiss) { MeoIcon("xmark", size: 12) }
                    .buttonStyle(.borderless).help("Dismiss")
                    .accessibilityLabel("Dismiss error")
            }
        }.font(.callout).padding(12)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.orange.opacity(0.2)))
    }
}

struct AsyncActionButton: View {
    let title: String
    let symbol: String
    let busy: Bool
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if busy { ProgressView().controlSize(.small).scaleEffect(0.8) }
                else { MeoIcon(symbol, size: 14) }
                Text(title)
            }
        }.disabled(busy)
    }
}

extension Date {
    var orbitTime: String { formatted(date: .omitted, time: .shortened) }
}

extension ByteCountFormatter {
    static func orbit(_ bytes: Int64) -> String { string(fromByteCount: bytes, countStyle: .file) }
}
