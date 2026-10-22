import SwiftUI

/// An editing layer that sits on top of the real Android display.
///
/// The controls editor deliberately does not render a second guest snapshot.
/// The display below this view remains the source of truth for placement, so
/// a control is positioned against the same content rectangle that receives
/// the eventual Android input. The overlay is only hit-testable while the
/// editor is active; `PlayerView` disables the normal input bridge for that
/// interval so a drag cannot become an accidental guest touch.
struct LiveControlsEditorOverlay: View {
    @ObservedObject var workspace: ControlsEditorWorkspace
    let guestSize: CGSize
    let placementEnabled: Bool

    @State private var isDropTargeted = false

    var body: some View {
        GeometryReader { proxy in
            let geometry = GuestControlGeometry(viewSize: proxy.size, guestSize: guestSize)

            ZStack {
                if placementEnabled {
                    placementSurface(geometry: geometry)
                }
            }
            .coordinateSpace(name: "meomeo-live-controls")
            .contentShape(Rectangle())
            .focusable(placementEnabled)
            .onDeleteCommand {
                guard placementEnabled else { return }
                _ = workspace.removeSelected()
            }
            .onMoveCommand { direction in
                guard placementEnabled, let binding = workspace.selectedBinding else { return }
                let amount = normalizedNudge(for: geometry)
                let delta: CGPoint
                switch direction {
                case .left:
                    delta = CGPoint(x: -amount.x, y: 0)
                case .right:
                    delta = CGPoint(x: amount.x, y: 0)
                case .up:
                    delta = CGPoint(x: 0, y: -amount.y)
                case .down:
                    delta = CGPoint(x: 0, y: amount.y)
                @unknown default:
                    return
                }
                _ = workspace.move(
                    bindingID: binding.id,
                    to: CGPoint(x: binding.x + delta.x, y: binding.y + delta.y)
                )
            }
            .dropDestination(for: ControlToolPayload.self) { payloads, location in
                guard placementEnabled,
                      payloads.count == 1,
                      let payload = payloads.first,
                      workspace.accepts(payload),
                      let tool = payload.controlTool,
                      let point = geometry.normalizedPoint(at: location) else {
                    return false
                }
                return workspace.add(tool: tool, at: point) != nil
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }
            .accessibilityLabel("Android control placement surface")
            .accessibilityHint("Drag a control from the editor list onto the Android display. Use the arrow keys to nudge the selected control and Delete to remove it.")
        }
        .allowsHitTesting(placementEnabled)
        .opacity(placementEnabled ? 1 : 0)
    }

    @ViewBuilder
    private func placementSurface(geometry: GuestControlGeometry) -> some View {
        if !geometry.contentRect.isEmpty {
            // The dim tint is intentionally limited to the guest content
            // rectangle. Letterbox space remains outside the editor target.
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isDropTargeted ? Color.accentColor.opacity(0.08) : .clear)
                .overlay {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.accentColor.opacity(0.9), style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                    }
                }
                .frame(width: geometry.contentRect.width, height: geometry.contentRect.height)
                .position(x: geometry.contentRect.midX, y: geometry.contentRect.midY)

            ForEach(workspace.draft.bindings) { binding in
                bindingGuides(binding, geometry: geometry)
            }

            ForEach(workspace.draft.bindings) { binding in
                let point = geometry.point(for: CGPoint(x: binding.x, y: binding.y))
                LiveControlMarker(
                    binding: binding,
                    isSelected: workspace.selectedBindingID == binding.id,
                    geometry: geometry,
                    onSelect: { workspace.selectBinding(binding.id) },
                    onMove: { location in
                        _ = workspace.move(bindingID: binding.id, to: location)
                    }
                )
                .position(point)
                .zIndex(workspace.selectedBindingID == binding.id ? 10 : 3)

                if bindingUsesEndpoint(binding) {
                    let end = geometry.point(for: CGPoint(x: binding.x2, y: binding.y2))
                    LiveControlEndpointHandle(
                        endpoint: .end,
                        isSelected: workspace.selectedBindingID == binding.id,
                        geometry: geometry,
                        onSelect: { workspace.selectBinding(binding.id) },
                        onMove: { location in
                            _ = workspace.moveEndpoint(bindingID: binding.id, endpoint: .end, to: location)
                        },
                        normalizedPoint: CGPoint(x: binding.x2, y: binding.y2)
                    )
                    .position(end)
                    .zIndex(workspace.selectedBindingID == binding.id ? 12 : 4)
                }
            }
        }
    }

    @ViewBuilder
    private func bindingGuides(_ binding: HostControlBinding, geometry: GuestControlGeometry) -> some View {
        let start = geometry.point(for: CGPoint(x: binding.x, y: binding.y))

        if bindingUsesEndpoint(binding) {
            let end = geometry.point(for: CGPoint(x: binding.x2, y: binding.y2))
            Path { path in
                path.move(to: start)
                path.addLine(to: end)
            }
            .stroke(
                workspace.selectedBindingID == binding.id
                    ? Color.accentColor.opacity(0.9)
                    : Color.white.opacity(0.48),
                style: StrokeStyle(lineWidth: workspace.selectedBindingID == binding.id ? 2 : 1, dash: [6, 5])
            )
            .allowsHitTesting(false)

            if [.analogStick, .dpad].contains(binding.action) {
                Circle()
                    .stroke(Color.white.opacity(0.42), lineWidth: 1)
                    .frame(
                        width: CGFloat(binding.radius) * geometry.contentRect.width * 2,
                        height: CGFloat(binding.radius) * geometry.contentRect.width * 2
                    )
                    .position(start)
                    .allowsHitTesting(false)
            }
        } else if [.analogStick, .dpad, .aim, .skill, .pinch].contains(binding.action) {
            Circle()
                .stroke(Color.white.opacity(0.42), lineWidth: 1)
                .frame(
                    width: CGFloat(binding.radius) * geometry.contentRect.width * 2,
                    height: CGFloat(binding.radius) * geometry.contentRect.width * 2
                )
                .position(start)
                .allowsHitTesting(false)
        }
    }

    private func bindingUsesEndpoint(_ binding: HostControlBinding) -> Bool {
        [.swipe, .analogStick, .dpad].contains(binding.action)
    }

    private func normalizedNudge(for geometry: GuestControlGeometry) -> CGPoint {
        guard !geometry.contentRect.isEmpty else { return CGPoint(x: 0.01, y: 0.01) }
        return CGPoint(
            x: min(0.05, max(0.0025, 8 / geometry.contentRect.width)),
            y: min(0.05, max(0.0025, 8 / geometry.contentRect.height))
        )
    }
}

private struct LiveControlMarker: View {
    let binding: HostControlBinding
    let isSelected: Bool
    let geometry: GuestControlGeometry
    let onSelect: () -> Void
    let onMove: (CGPoint) -> Void

    @State private var dragOrigin: CGPoint?

    var body: some View {
        let tool = ControlTool(binding: binding)
        VStack(spacing: 3) {
            HStack(spacing: 5) {
                MeoIcon(tool?.icon ?? "cursor-click", size: 16)
                if !binding.label.isEmpty {
                    Text(binding.label)
                        .font(.system(.caption, design: .rounded).weight(.semibold))
                        .lineLimit(1)
                }
            }
            if !binding.triggerValue.isEmpty {
                Text(binding.triggerValue.uppercased())
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .opacity(0.82)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.9) : Color.black.opacity(0.72))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(isSelected ? Color.white.opacity(0.92) : Color.white.opacity(0.38), lineWidth: isSelected ? 2 : 1)
                }
        }
        .shadow(color: .black.opacity(0.28), radius: 5, y: 2)
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onTapGesture(perform: onSelect)
        .gesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .named("meomeo-live-controls"))
                .onChanged { value in
                    if dragOrigin == nil {
                        dragOrigin = CGPoint(x: binding.x, y: binding.y)
                        onSelect()
                    }
                    guard let dragOrigin,
                          !geometry.contentRect.isEmpty else { return }
                    let point = CGPoint(
                        x: dragOrigin.x + value.translation.width / geometry.contentRect.width,
                        y: dragOrigin.y + value.translation.height / geometry.contentRect.height
                    )
                    onMove(point)
                }
                .onEnded { _ in
                    dragOrigin = nil
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(binding.label.isEmpty ? (tool?.title ?? binding.action.title) : binding.label)
        .accessibilityValue(controlAccessibilityValue(tool: tool))
        .accessibilityHint("Drag to reposition this control. Its properties appear in the information pane.")
        .accessibilityAction { onSelect() }
    }

    private func controlAccessibilityValue(tool: ControlTool?) -> String {
        let title = tool?.title ?? binding.action.title
        if binding.triggerValue.isEmpty { return title }
        return "\(title), \(binding.triggerValue.uppercased())"
    }
}

private struct LiveControlEndpointHandle: View {
    let endpoint: ControlEndpoint
    let isSelected: Bool
    let geometry: GuestControlGeometry
    let onSelect: () -> Void
    let onMove: (CGPoint) -> Void

    @State private var dragOrigin: CGPoint?
    let normalizedPoint: CGPoint

    var body: some View {
        Circle()
            .fill(Color.accentColor.opacity(isSelected ? 0.96 : 0.76))
            .overlay {
                Circle().stroke(Color.white.opacity(0.92), lineWidth: 1.5)
            }
            .frame(width: isSelected ? 18 : 14, height: isSelected ? 18 : 14)
            .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
            .onTapGesture(perform: onSelect)
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named("meomeo-live-controls"))
                    .onChanged { value in
                        if dragOrigin == nil {
                            dragOrigin = normalizedPoint
                            onSelect()
                        }
                        guard let dragOrigin,
                              !geometry.contentRect.isEmpty else { return }
                        onMove(CGPoint(
                            x: dragOrigin.x + value.translation.width / geometry.contentRect.width,
                            y: dragOrigin.y + value.translation.height / geometry.contentRect.height
                        ))
                    }
                    .onEnded { _ in
                        dragOrigin = nil
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(endpoint == .start ? "Control start point" : "Control end point")
            .accessibilityHint("Drag to reposition this endpoint.")
    }
}
