import MicroCAMCore
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Group {
            if model.launchMode == .viewer {
                ViewerView(viewer: model.viewer)
                    .background(WindowAccessor { model.attachMainWindow($0) })
            } else {
                cameraBody
            }
        }
        .onChange(of: model.openSettingsRequest) { openSettings() }
    }

    /// Hidden in Settings → Preview, unless needed right now (see `ToolbarButtons`).
    private func shows(_ button: ToolbarButton) -> Bool {
        ToolbarButtons.isVisible(button, hidden: model.settings.hiddenToolbarButtons,
                                 state: ToolbarButtonState(recording: model.isRecording || model.isStartingRecording
                                                               || model.isFinalizingRecording,
                                                           adjustmentsOpen: model.showAdjustments))
    }

    /// Sidebar width and visibility survive a relaunch.
    @AppStorage("sidebarVisible") private var sidebarVisible = true
    private let sidebarWidth = UserDefaults.standard.object(forKey: "sidebarWidth") as? Double ?? 200

    private var cameraBody: some View {
        NavigationSplitView(columnVisibility: Binding(
            get: { sidebarVisible ? .all : .detailOnly },
            set: { sidebarVisible = $0 != .detailOnly }
        )) {
            SidePanel(library: model.library, compare: $model.comparePair)
                .navigationSplitViewColumnWidth(min: 150, ideal: sidebarWidth, max: 420)
                .background(GeometryReader { proxy in
                    Color.clear.onChange(of: proxy.size.width) { _, width in
                        if width >= 150 { UserDefaults.standard.set(Double(width), forKey: "sidebarWidth") }
                    }
                })
        } detail: {
            ZStack {
                PreviewView()
                CameraStateOverlay(engine: model.engine)
                if model.zoomScale > 1.01 {
                    Text(String(format: "%.1f×", model.zoomScale))
                        .font(.caption.monospacedDigit()).padding(6)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(12)
                }
                SelfTimerOverlay(runner: model.selfTimer)
                if model.isDrawing {
                    DrawingPalette(model: model)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                // Above the palette while drawing.
                MessageToast()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(16)
                    .padding(.bottom, model.isDrawing ? 52 : 0)
            }
            .animation(.easeOut(duration: 0.2), value: model.message)
            .animation(.easeOut(duration: 0.2), value: model.isDrawing)
            .frame(minWidth: 400)
            .background(WindowAccessor { model.attachMainWindow($0) })
        }
        .modifier(WindowTitle(engine: model.engine, timelapse: model.timelapse, mcp: model.mcp))
        .importsItemProviders([.image]) { model.importPhotos($0) }
        // A fixed toolbar: the system's sidebar button stays in the sidebar's
        // part and never falls into the » overflow of a narrow window, which it
        // did as an item of a customizable toolbar (0.5.0). Buttons are chosen
        // in Settings → Preview instead.
        .toolbar {
            if model.settings.jobsEnabled {
                ToolbarItem(placement: .navigation) { JobToolbarButton() }
            }
            // One item group, not a ControlGroup: macOS draws the buttons in one
            // capsule anyway, and each keeps its own popover anchor (a popover
            // on a button inside a toolbar ControlGroup never appears, one on
            // the group points at its middle).
            ToolbarItemGroup(placement: .principal) {
                PhotoToolbarButton(runner: model.selfTimer)
                if shows(.record) { RecordButton() }
                TimelapseToolbarButton(runner: model.timelapse, show: $model.showTimelapse)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if shows(.draw) {
                    Toggle(isOn: $model.isDrawing) { Label("Draw", systemImage: "pencil.tip.crop.circle") }
                        .toggleStyle(.button)
                        .help("Draw on the picture (D)")
                }
                if model.streamViewers > 0 {
                    Label("Watching: \(model.streamViewers)", systemImage: "dot.radiowaves.left.and.right")
                        .labelStyle(.titleAndIcon).foregroundStyle(.secondary)
                        .help("Watching now")
                }
                if shows(.adjustments) {
                    Button { model.showAdjustments.toggle() } label: {
                        Label("Image adjustments", systemImage: "slider.horizontal.3")
                    }
                    .help("Image adjustments")
                    .popover(isPresented: $model.showAdjustments) {
                        // Titled like the timelapse and job popovers.
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Image adjustments").font(.headline)
                            AdjustmentsForm()
                        }
                        .padding(16).frame(width: 360)
                    }
                }
                UnsentToolbarButton(sends: model.failedSends)
                SettingsLink { Label("Settings", systemImage: "gearshape") }
                    .help("Settings (⌘,)")
            }
        }
        .sheet(isPresented: $model.showFirstRun) {
            FirstRunView().interactiveDismissDisabled()
        }
        .sheet(item: Binding(
            get: { model.filesToMove.map { MoveRequest(files: $0) } },
            set: { if $0 == nil { model.filesToMove = nil } }
        )) { request in
            MoveToJobSheet(files: request.files)
        }
        .sheet(item: $model.comparePair) { pair in
            CompareView(before: pair.before, after: pair.after, initialMode: model.compareInitialMode)
        }
    }
}

/// Title: the camera the picture comes from (the user's name for it, if set).
/// Subtitle: its format (unless turned off in Settings → Preview); while recording "🔴 Recording 0:12:34" (and dropped
/// frames), then "Saving video…"; a running timelapse adds its progress, and
/// "Agent is watching" shows while an AI agent pulls frames over MCP.
/// This is the only recording indicator besides the red stop button, so the
/// picture stays clean. The app name stays in the menu bar and Dock.
private struct WindowTitle: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var engine: CaptureEngine
    @ObservedObject var timelapse: TimelapseRunner
    @ObservedObject var mcp: MCPController
    /// Ticks once a second while recording, to advance the time.
    @State private var now = Date()
    /// In @State so one timer survives re-evaluation; a `let` would create a
    /// new one on every redraw and could keep resetting it before it fires.
    @State private var tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    func body(content: Content) -> some View {
        content
            .navigationTitle(engine.cameras.first { $0.id == engine.currentCameraID }
                .map { model.settings.cameraName(for: $0.id, systemName: $0.name) }
                ?? String(localized: "No camera"))
            .navigationSubtitle(subtitle)
            .onReceive(tick) { date in if model.isRecording { now = date } }
    }

    private var subtitle: String {
        var parts: [String] = []
        if model.isRecording, let started = model.recordingStartedAt {
            let seconds = max(0, Int(now.timeIntervalSince(started)))
            let time = String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            parts.append(String(localized: "🔴 Recording \(time)"))
            if model.droppedFrames > 0 { parts.append(String(localized: "Dropped frames: \(model.droppedFrames)")) }
        } else if model.isFinalizingRecording {
            parts.append(String(localized: "Saving video…"))
        }
        if timelapse.isRunning, let schedule = timelapse.schedule {
            parts.append(String(localized: "Timelapse \(timelapse.shotsTaken) of \(schedule.shotCount)"))
        }
        if parts.isEmpty, model.settings.showFormatInTitle, let format = engine.activeFormat {
            parts.append(format.label)
        }
        if mcp.agentWatching { parts.append(String(localized: "Agent is watching")) }
        return parts.joined(separator: " · ")
    }
}

/// Message over the preview when there is nothing to show.
struct CameraStateOverlay: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var engine: CaptureEngine

    var body: some View {
        if model.cameraAuthorized == false {
            VStack(spacing: 12) {
                Text("microCAM isn't allowed to use the camera.").font(.title3)
                Text("Allow it in System Settings → Privacy & Security → Camera.").foregroundStyle(.secondary)
                Button("Open System Settings") { model.openPrivacySettings("Privacy_Camera") }
            }
            .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        } else if model.cameraAuthorized == true && engine.currentCameraID == nil {
            VStack(spacing: 8) {
                Text("No camera connected.").font(.title3)
                Text("Connect a USB microscope or a capture card.").foregroundStyle(.secondary)
            }
                .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        } else if let error = engine.lastError {
            // Same look as an error toast; stays at the top while the camera fails.
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(error).lineLimit(3)
            }
            .font(.callout)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .shadow(color: .black.opacity(0.2), radius: 8, y: 2)
            .frame(maxWidth: 560)
            .frame(maxHeight: .infinity, alignment: .top).padding(.top, 12)
        }
    }
}

struct TimelapseToolbarButton: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var runner: TimelapseRunner
    @Binding var show: Bool

    var body: some View {
        if ToolbarButtons.isVisible(.timelapse, hidden: model.settings.hiddenToolbarButtons,
                                    state: ToolbarButtonState(timelapseRunning: runner.isRunning, timelapseOpen: show)) {
            button
        }
    }

    private var button: some View {
        // Same symbol while running, in the accent colour: "timer.circle.fill"
        // drew visibly smaller than "timer" next to it.
        Button { show.toggle() } label: {
            Label {
                Text("Timelapse")
            } icon: {
                // Colour only while running: an explicit colour when idle kept
                // the icon bright in an inactive window, unlike its neighbours.
                if runner.isRunning {
                    Image(systemName: "timer").foregroundStyle(.tint)
                } else {
                    Image(systemName: "timer")
                }
            }
        }
        .help("Self-timer and timelapse")
        .popover(isPresented: $show, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 16) {
                SelfTimerSection()
                Divider()
                TimelapseForm(runner: runner)
            }
            .padding(16).frame(width: 320)
        }
    }
}

/// Take photo; a plain button, so it shares one capsule with record and
/// timelapse (a pull-down menu got a capsule of its own). The self-timer is
/// chosen in the timelapse popover and the Camera menu; while it's on the icon
/// has a clock in the accent colour, and during a countdown the button cancels it.
struct PhotoToolbarButton: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var runner: SelfTimerRunner

    var body: some View {
        if ToolbarButtons.isVisible(.photo, hidden: model.settings.hiddenToolbarButtons,
                                    state: ToolbarButtonState(selfTimerActive: model.selfTimerOn || runner.isRunning)) {
            if runner.isRunning {
                Button { model.cancelSelfTimer() } label: {
                    Label("Cancel self-timer", systemImage: "xmark.circle")
                }
                .help("Cancel the countdown (Esc)")
            } else {
                Button { model.handle(.photo) } label: {
                    Label {
                        Text("Take photo")
                    } icon: {
                        // Colour only while on, like the timelapse button.
                        if model.selfTimerOn {
                            Image(systemName: "camera.badge.clock").foregroundStyle(.tint)
                        } else {
                            Image(systemName: "camera")
                        }
                    }
                }
                .help(model.selfTimerOn
                      ? String(localized: "Take a photo after \(model.settings.selfTimerDelay) s (Space)")
                      : String(localized: "Take a photo (Space)"))
            }
        }
    }
}

/// Off or a delay: inline in the Camera menu, segmented in the timelapse popover.
struct SelfTimerPicker: View {
    @EnvironmentObject private var model: AppModel
    var segmented = false

    var body: some View {
        Picker("Self-timer", selection: $model.selfTimerChoice) {
            Text("Off").tag(0)
            ForEach(SelfTimer.delays, id: \.self) { Text("\($0) s").tag($0) }
        }
        .modifier(SelfTimerPickerStyle(segmented: segmented))
    }
}

private struct SelfTimerPickerStyle: ViewModifier {
    let segmented: Bool

    func body(content: Content) -> some View {
        if segmented { content.pickerStyle(.segmented).labelsHidden() } else { content.pickerStyle(.inline) }
    }
}

/// Above the timelapse in its popover: both take photos on a clock, and the
/// toolbar keeps one capsule of photo, record and timelapse.
struct SelfTimerSection: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Self-timer").font(.headline)
                Text("Photos wait for a countdown, so both hands are free. S takes one photo with it.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SelfTimerPicker(segmented: true)
        }
    }
}

/// The countdown in large digits over the middle of the picture; never in the photo.
struct SelfTimerOverlay: View {
    @ObservedObject var runner: SelfTimerRunner

    var body: some View {
        if let remaining = runner.remaining {
            Text(verbatim: "\(remaining)")
                .font(.system(size: 96, weight: .semibold, design: .rounded).monospacedDigit())
                .contentTransition(.numericText(countsDown: true))
                .frame(width: 160, height: 160)
                .background(.regularMaterial, in: Circle())
                .shadow(color: .black.opacity(0.25), radius: 12, y: 3)
                .animation(.easeOut(duration: 0.2), value: remaining)
                .accessibilityLabel(Text("Photo in \(remaining) s"))
                .allowsHitTesting(false)
        }
    }
}

struct MoveRequest: Identifiable {
    let files: [URL]
    var id: String { files.map(\.path).joined(separator: "|") }
}

/// Record/stop, with visible "starting" (waiting for the microphone; pressing
/// again cancels) and "saving" (previous file still finalizing) states.
struct RecordButton: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if model.isFinalizingRecording {
            Label("Saving video…", systemImage: "hourglass")
                .help("Finishing the previous video")
        } else {
            Button { model.toggleRecording() } label: {
                if model.isStartingRecording {
                    Label("Cancel recording", systemImage: "xmark.circle")
                } else if model.isRecording {
                    Label {
                        Text("Stop recording")
                    } icon: {
                        Image(systemName: "stop.circle.fill")
                            .symbolRenderingMode(.palette).foregroundStyle(.white, .red)
                    }
                } else {
                    Label("Record", systemImage: "record.circle")
                }
            }
            .help(model.isStartingRecording ? String(localized: "Waiting for the microphone. Click to cancel.")
                                            : String(localized: "Start or stop recording (R)"))
        }
    }
}
