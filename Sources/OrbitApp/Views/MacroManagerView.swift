import AppKit
import SwiftUI

/// The macro editor is deliberately a normal macOS document-like sheet.  The
/// controller owns parsing, persistence, playback and recording; this view is
/// only responsible for making those real operations discoverable and easy to
/// reach while an Android session is visible underneath.
struct MacroManagerView: View {
    let id: UUID
    @EnvironmentObject private var model: AppModel

    var body: some View {
        MacroManagerContent(deviceID: id, controller: model.macroController(id))
            .environmentObject(model)
    }
}

private struct MacroManagerContent: View {
    let deviceID: UUID
    @ObservedObject var controller: MacroController
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var deleteTarget: MacroDocument?
    @State private var showSyntaxReference = false

    var body: some View {
        NavigationSplitView {
            macroLibrary
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
        } detail: {
            editor
        }
        .navigationTitle("Macros")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .confirmationDialog(
            "Delete \u{201C}\(deleteTarget?.name ?? "macro")\u{201D}?",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Macro", role: .destructive) {
                guard let target = deleteTarget else { return }
                controller.select(target.id)
                controller.deleteSelected()
                deleteTarget = nil
            }
            Button("Cancel", role: .cancel) {
                deleteTarget = nil
            }
        } message: {
            Text("This deletes the saved macro from this device.")
        }
        // Use the native form proposal rather than fitting the sheet to
        // mutable editor text. On macOS, form sizing derives its maximum
        // height from the presenter, so validation can update the footer
        // without changing the split view's presentation bounds.
        .presentationSizing(.form)
        .frame(
            minWidth: 860,
            idealWidth: 960,
            minHeight: 560,
            idealHeight: 640,
            alignment: .top
        )
    }

    private var macroLibrary: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Library")
                    .font(.headline)
                Spacer()
                Button {
                    controller.newMacro()
                } label: {
                    MeoIcon("plus", size: 15)
                }
                .buttonStyle(.borderless)
                .help("Create a new macro")
                .accessibilityLabel("Create a new macro")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            if controller.documents.isEmpty {
                // Keep the empty state inside a native, flexible List. The
                // shared EmptyState uses an unbounded vertical frame, which
                // can move the entire split-view origin when the validation
                // footer grows under fitted presentation sizing.
                List {
                    EmptyView()
                }
                .listStyle(.sidebar)
                .overlay {
                    ContentUnavailableView {
                        VStack(spacing: 13) {
                            MeoIcon("terminal", size: 36)
                                .foregroundStyle(.secondary)
                                .frame(width: 72, height: 72)
                                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 18))
                            Text("No macros yet")
                                .font(.title3.weight(.semibold))
                        }
                    } description: {
                        Text("Create a macro for taps, swipes, key presses, text entry, waits, and app launches.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)
                    } actions: {
                        EmptyView()
                    }
                    .padding(18)
                }
            } else {
                List {
                    ForEach(controller.documents) { document in
                        Button {
                            controller.select(document.id)
                        } label: {
                            HStack(spacing: 10) {
                                MeoIcon("terminal", size: 16)
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(document.name)
                                        .lineLimit(1)
                                    Text(document.source.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Empty macro")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Export…") { controller.select(document.id); controller.exportMacro() }
                            Divider()
                            Button("Delete \(document.name)", role: .destructive) {
                                deleteTarget = document
                            }
                            .disabled(controller.isPlaying || controller.isRecording)
                        }
                    }
                }
                .listStyle(.sidebar)
            }

            Divider()
            HStack(spacing: 8) {
                Button {
                    controller.importMacro()
                } label: {
                    MeoLabel("Import…", icon: "arrow-line-down", iconSize: 14)
                }
                .buttonStyle(.borderless)
                .help("Import a .meomacro file")
                Spacer()
                Button {
                    controller.exportMacro()
                } label: {
                    MeoIcon("arrow-square-out", size: 15)
                }
                .buttonStyle(.borderless)
                .disabled(controller.selectedID == nil)
                .help("Export the selected macro")
                .accessibilityLabel("Export selected macro")
                Button {
                    if let selectedID = controller.selectedID {
                        deleteTarget = controller.documents.first(where: { $0.id == selectedID })
                    }
                } label: {
                    MeoIcon("trash", size: 15)
                }
                .buttonStyle(.borderless)
                .disabled(controller.selectedID == nil || controller.isPlaying || controller.isRecording)
                .help("Delete the selected macro")
                .accessibilityLabel("Delete selected macro")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 0) {
            editorHeader
            Divider()
            sourceEditor

            Divider()
            editorFooter
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var editorHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                MeoIcon("terminal-fill", size: 22)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                TextField("Macro name", text: $controller.draftName)
                    .textFieldStyle(.plain)
                    .font(.title3.weight(.semibold))
                    .accessibilityLabel("Macro name")
                Spacer()
                if controller.isPlaying {
                    HStack(spacing: 5) {
                        MeoIcon("play-fill", size: 12)
                            .accessibilityHidden(true)
                        Text("Running")
                    }
                        .foregroundStyle(.tint)
                        .font(.callout.weight(.medium))
                } else if controller.isRecording {
                    HStack(spacing: 5) {
                        Circle().fill(.red).frame(width: 7, height: 7)
                        Text("Recording")
                    }
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.red)
                }
            }

            HStack(spacing: 8) {
                Button {
                    _ = controller.validate()
                } label: {
                    MeoLabel("Validate", icon: "check-circle", iconSize: 14)
                }
                .buttonStyle(.bordered)
                .help("Parse and validate this macro without running it")

                Button {
                    controller.save()
                } label: {
                    MeoLabel("Save", icon: "check-circle-fill", iconSize: 14)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("s", modifiers: .command)
                .help("Save this macro")

                if controller.isPlaying {
                    Button {
                        controller.stop()
                    } label: {
                        MeoLabel("Stop", icon: "stop-fill", iconSize: 14)
                    }
                    .buttonStyle(.bordered)
                    .help("Stop macro playback")
                } else {
                    Button {
                        controller.run()
                        if controller.isPlaying {
                            // Playback targets the real display surface. Close
                            // the editor so the sheet cannot steal focus from
                            // the Android session while the macro runs.
                            dismiss()
                        }
                    } label: {
                        MeoLabel("Run", icon: "play-fill", iconSize: 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.isRecording || model.phase(deviceID) != .running)
                    .help(model.phase(deviceID) == .running ? "Run this macro on the Android device" : "Start Android before running a macro")
                }

                Spacer()

                Button {
                    if controller.isRecording {
                        controller.stopRecording()
                    } else {
                        controller.startRecording()
                        if controller.isRecording {
                            // Recording observes the live DisplayBridge input
                            // stream. The player must remain interactive so
                            // the user can perform the gestures being captured.
                            dismiss()
                        }
                    }
                } label: {
                    MeoLabel(controller.isRecording ? "Stop Recording" : "Record", icon: controller.isRecording ? "stop-fill" : "circle-fill", iconSize: 14)
                }
                .buttonStyle(.bordered)
                .disabled(controller.isPlaying || (!controller.isRecording && model.phase(deviceID) != .running))
                .help(controller.isRecording ? "Stop recording input events" : "Record input events from the Android display")
            }
        }
        .padding(16)
    }

    private var sourceEditor: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Source")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("AppleScript-like Android DSL")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            Divider()
            syntaxReference
            TextEditor(text: $controller.draftSource)
                .font(.system(.body, design: .monospaced))
                .textEditorStyle(.plain)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .accessibilityLabel("Macro source")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var syntaxReference: some View {
        Button {
            showSyntaxReference.toggle()
        } label: {
            HStack(spacing: 7) {
                MeoIcon("info", size: 14)
                    .accessibilityHidden(true)
                Text("Command reference")
                    .font(.caption.weight(.medium))
            }
        }
        .buttonStyle(.borderless)
        .help("Show the macro command reference")
        .accessibilityLabel("Command reference")
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.22))
        .popover(isPresented: $showSyntaxReference, arrowEdge: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    MacroSyntaxLine(command: "tap at 0.50, 0.50", detail: "one touch")
                    MacroSyntaxLine(command: "swipe from 0.20, 0.50 to 0.80, 0.50 duration 0.35 seconds", detail: "drag")
                    MacroSyntaxLine(command: "touch 1 at 0.50, 0.50 pressure 1", detail: "multi-touch contact")
                    MacroSyntaxLine(command: "scroll at 0.50, 0.50 by 0, -1", detail: "wheel input")
                    MacroSyntaxLine(command: "key \"SPACE\" down", detail: "key down / up")
                    MacroSyntaxLine(command: "type \"Hello\"", detail: "text input")
                    MacroSyntaxLine(command: "wait 0.25 seconds", detail: "pause")
                    MacroSyntaxLine(command: "launch \"com.example.game\"", detail: "start an app")
                    MacroSyntaxLine(command: "hold \"SHIFT\" for 0.5 seconds", detail: "press and release")
                    MacroSyntaxLine(command: "repeat 3 times … end repeat", detail: "repeat a block")
                }
                .padding(16)
            }
            .frame(width: 460, height: 300)
        }
    }

    private var editorFooter: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 16) {
                HStack(spacing: 7) {
                    Text("Repeat")
                        .foregroundStyle(.secondary)
                    Stepper(value: $controller.repeatCount, in: 1...1000) {
                        Text("\(controller.repeatCount)×")
                            .font(.body.monospacedDigit())
                            .frame(minWidth: 42, alignment: .leading)
                    }
                    .controlSize(.small)
                }
                HStack(spacing: 7) {
                    Text("Interval")
                        .foregroundStyle(.secondary)
                    TextField("0", value: $controller.intervalSeconds, format: .number.precision(.fractionLength(3)))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 68)
                    Text("seconds")
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack(spacing: 7) {
                MeoIcon("info", size: 14)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Coordinates use the 0 to 1 range, so macros follow the device display size.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            statusMessageRow
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(.bar)
    }

    private var statusMessageRow: some View {
        let message = visibleMessage
        let isError = message?.isError == true

        return HStack(alignment: .top, spacing: 7) {
            MeoIcon(isError ? "warning-circle" : "check-circle", size: 14)
                .foregroundStyle(isError ? .orange : .green)
                .accessibilityHidden(true)

            // Keep the row one caption line high. Long diagnostics remain
            // available through native horizontal scrolling and text
            // selection instead of changing the sheet's preferred height.
            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: message?.text ?? " ")
                    .font(.caption)
                    .foregroundStyle(isError ? .orange : .secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .opacity(message == nil ? 0 : 1)
        .accessibilityHidden(message == nil)
        // The visible diagnostic lives inside a horizontal ScrollView. Expose
        // the row itself as the stable accessibility element so validation
        // errors have a label even when the child scroll container does not
        // contribute its text to the AX tree.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(message?.text ?? ""))
        .accessibilityValue(Text(message?.isError == true ? "Error" : "Status"))
        .help(message?.text ?? "")
    }

    private var visibleMessage: (text: String, isError: Bool)? {
        if let error = controller.error, !error.isEmpty {
            return (error, true)
        }
        if !controller.status.isEmpty {
            return (controller.status, false)
        }
        return nil
    }
}

private struct MacroSyntaxLine: View {
    let command: String
    let detail: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text(command)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
