import AVFoundation
import AppKit
import CoreImage
import MicroCAMCore
import Quartz

/// Screenshot demo, enabled only by environment variables set by
/// `scripts/make-screenshots.sh`. Still photos stand in for the camera and the
/// app captures its own windows (own windows need no Screen Recording
/// permission). Never active in normal use. `MICROCAM_DEMO_STREAM_PORT` (and
/// optionally `MICROCAM_DEMO_STREAM_PIN`, `MICROCAM_DEMO_STREAM_MODE=imageOnly`)
/// also serves the frames as a live stream for `scripts/stream-smoke.sh`.
/// `MICROCAM_DEMO_MCP_PORT` (and optionally `MICROCAM_DEMO_MCP_TOKEN`) serves
/// the MCP server on 127.0.0.1 with an in-memory token, never the Keychain one.
/// `MICROCAM_DEMO_VIEWER=1` starts in viewer mode instead (no network search);
/// with `MICROCAM_DEMO_VIEWER_URL` (a demo stream, optionally with
/// `MICROCAM_DEMO_VIEWER_PIN`) it connects and runs the native drawing tools.
/// `MICROCAM_DEMO_MOTION=1` pans the picture at 30 fps, like a board moved
/// under the microscope, to measure the video stream.
/// `MICROCAM_DEMO_WEBHOOK_URL` turns the webhook on with that URL (no token,
/// sending right after taking on), to try the CRM job check and failed sends
/// against a local test receiver.
struct DemoConfig {
    let frames: [URL]
    let root: URL
    let job: String?
    let compare: (URL, URL)?
    let shotsDir: URL?
    var streamPort: Int? = nil
    var streamPIN: String? = nil
    var streamMode: StreamMode? = nil
    var mcpPort: Int? = nil
    var mcpToken: String? = nil
    var viewer = false
    var viewerURL: String? = nil
    var viewerPIN: String? = nil
    var motion = false
    var webhookURL: String? = nil

    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> DemoConfig? {
        let urls = { (key: String) in
            (env[key] ?? "").split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        }
        let frames = urls("MICROCAM_DEMO_FRAMES")
        guard !frames.isEmpty, let root = env["MICROCAM_DEMO_ROOT"] else { return nil }
        let pair = urls("MICROCAM_DEMO_COMPARE")
        return DemoConfig(frames: frames,
                          root: URL(fileURLWithPath: root, isDirectory: true),
                          job: env["MICROCAM_DEMO_JOB"],
                          compare: pair.count == 2 ? (pair[0], pair[1]) : nil,
                          shotsDir: env["MICROCAM_DEMO_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) },
                          streamPort: env["MICROCAM_DEMO_STREAM_PORT"].flatMap { Int($0) },
                          streamPIN: env["MICROCAM_DEMO_STREAM_PIN"],
                          streamMode: env["MICROCAM_DEMO_STREAM_MODE"].flatMap(StreamMode.init(rawValue:)),
                          mcpPort: env["MICROCAM_DEMO_MCP_PORT"].flatMap { Int($0) },
                          mcpToken: env["MICROCAM_DEMO_MCP_TOKEN"],
                          viewer: env["MICROCAM_DEMO_VIEWER"] == "1",
                          viewerURL: env["MICROCAM_DEMO_VIEWER_URL"],
                          viewerPIN: env["MICROCAM_DEMO_VIEWER_PIN"],
                          motion: env["MICROCAM_DEMO_MOTION"] == "1",
                          webhookURL: env["MICROCAM_DEMO_WEBHOOK_URL"])
    }

    /// Separate, freshly reset settings domain: the demo never touches real settings.
    func settingsStore() -> SettingsStore {
        let suite = "xyz.vaclavik.microcam.demo"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        let store = SettingsStore(defaults: UserDefaults(suiteName: suite) ?? .standard)
        if viewer {
            var settings = AppSettings()
            settings.appMode = .viewer
            settings.viewerManualURL = viewerURL
            store.save(settings)
        }
        return store
    }
}

@MainActor
final class DemoDriver {
    private unowned let model: AppModel
    private let config: DemoConfig
    private let context = CIContext()
    private var frame: CVPixelBuffer?
    private var still: CIImage?
    private var pool: CVPixelBufferPool?
    private var timer: Timer?
    /// Behaviour checks, written to demo-checks.txt next to the screenshots.
    private var checks: [String] = []
    /// The File menu's items while it was open (import check).
    private var menuTitles: [String] = []
    private func check(_ ok: Bool, _ what: String) { checks.append("\(ok ? "ok  " : "FAIL") \(what)") }

    init(model: AppModel, config: DemoConfig) {
        self.model = model
        self.config = config
    }

    func start() {
        if model.launchMode == .viewer {
            // No Bonjour search in the demo; only the given demo stream.
            if let url = config.viewerURL { model.viewer.connect(manual: url) }
            NSApp.activate(ignoringOtherApps: true)
            if let dir = config.shotsDir { Task { await runViewerScript(into: dir) } }
            return
        }
        model.activateDemo(root: config.root, job: config.job, streamPort: config.streamPort, streamPIN: config.streamPIN,
                           streamMode: config.streamMode, mcpPort: config.mcpPort, mcpToken: config.mcpToken)
        if let url = config.webhookURL {
            model.settings.webhookURL = url
            model.settings.webhookEnabled = true
            model.settings.webhookAutoSend = true
        }
        NSApp.activate(ignoringOtherApps: true)
        show(config.frames[0])
        timer = Timer.scheduledTimer(withTimeInterval: config.motion ? 1.0 / 30 : 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.config.motion { self.pan() }
                self.pushFrame()
            }
        }
        if let dir = config.shotsDir {
            Task { await runScript(into: dir) }
        }
    }

    private func show(_ url: URL) {
        guard let image = CIImage(contentsOf: url) else { return }
        let width = Int(image.extent.width), height = Int(image.extent.height)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
        guard let buffer else { return }
        context.render(image, to: buffer)
        frame = buffer
        still = image
        CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                                           kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                                           kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pool)
        pushFrame()
    }

    /// The still picture, slightly zoomed and drifting in a slow circle.
    private func pan() {
        guard let still, let pool else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return }
        let t = CFAbsoluteTimeGetCurrent(), extent = still.extent
        let moved = still.clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: 1.15, y: 1.15)
                .translatedBy(x: -extent.width * (0.065 + 0.05 * sin(t * 0.7)), y: -extent.height * (0.065 + 0.05 * cos(t * 0.5))))
            .cropped(to: extent)
        context.render(moved, to: buffer)
        frame = buffer
    }

    /// Feeds the still frame through the same paths as the camera, including
    /// the recorder (as a timestamped sample buffer), so recording works too.
    private func pushFrame() {
        guard let frame else { return }
        model.engine.latestFrame.value = LatestFrame(pixelBuffer: frame, receivedAt: Date())
        model.previewRenderer?.push(frame)
        model.streamHub.offer(frame, adjustments: model.adjustmentsBox.value)
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: frame, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 10),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: frame, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        if let sample { model.recorder.appendVideo(sample, adjustments: model.adjustmentsBox.value) }
    }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func frame(_ index: Int) -> URL { config.frames[min(index, config.frames.count - 1)] }

    // MARK: Script

    private func runScript(into dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        await pause(1.5)
        guard let main = model.mainWindow else { NSApp.terminate(nil); return }
        main.setFrame(NSRect(x: 80, y: 80, width: 1440, height: 860), display: true)
        await pause(1.5)

        // 1. Main window: live image, job, side panel.
        let name = "\(config.job ?? StorageLayout.jobsDisabledPrefix)_2026-09-25_14-24-00.jpg"
        model.message = StatusMessage(text: String(localized: "Saved: \(name)"), isError: false)
        await pause(1.5)
        capture(main, withChildren: true, as: "01-main-window", in: dir)

        // 1b. Side panel scrolled half-way in a shorter window, two photos selected.
        main.setFrame(NSRect(x: 80, y: 80, width: 1100, height: 560), display: true)
        model.message = nil
        let photos = model.library.files.filter { $0.pathExtension.lowercased() == "jpg" }
        model.library.grid = GridSelection(selected: Set(photos.dropFirst(2).prefix(2)))
        await pause(1)
        if let scroll = scrollViews(in: main.contentView).first(where: { $0.convert($0.bounds, to: nil).minX < 50 }) {
            let clip = scroll.contentView
            clip.scroll(to: NSPoint(x: 0, y: (scroll.documentView?.bounds.height ?? 0) / 3))
            scroll.reflectScrolledClipView(clip)
        }
        await pause(1)
        capture(main, withChildren: true, as: "01b-side-panel-scrolled", in: dir)
        model.library.grid = GridSelection()
        main.setFrame(NSRect(x: 80, y: 80, width: 1440, height: 860), display: true)
        await pause(1)

        // 1c. An AI agent at work: its photo message and "Agent is watching" in the subtitle.
        model.mcp.noteAgentWatching()
        model.message = StatusMessage(text: String(localized: "An agent took a photo: \(name)"), isError: false)
        await pause(1.5)
        capture(main, withChildren: true, as: "01c-agent-watching", in: dir)
        model.message = nil

        // 1d–1g, 1m–1n. Title with recording and an agent at once, then without
        // the resolution; a narrow window; buttons hidden in Settings.
        await toolbarScript(main, into: dir)
        await jobCheckToolbarScript(main, into: dir)
        await jobPickerScript(main, into: dir)

        // 1h–1k. Shortcuts actions, a photo imported from an iPhone, job search.
        await shortcutsScript()
        await importScript(main, into: dir)
        await jobSearchScript(main, into: dir)

        // 2. Image adjustments popover on a warmer, punchier picture.
        show(frame(1))
        var adjustments = ImageAdjustments.neutral
        adjustments.contrast = 1.15
        adjustments.saturation = 1.3
        adjustments.temperature = 7300
        adjustments.sharpness = 0.6
        model.currentAdjustments = adjustments
        model.message = nil
        model.showAdjustments = true
        await pause(2)
        capture(main, withChildren: true, as: "02-image-adjustments", in: dir)
        model.showAdjustments = false
        model.currentAdjustments = .neutral

        // 3. Digital zoom with grid.
        show(frame(2))
        model.gridVisible = true
        model.previewView?.zoom(by: 2.5, anchor: CGPoint(x: 0.55, y: 0.55))
        await pause(1.5)
        capture(main, withChildren: true, as: "03-zoom-and-grid", in: dir)
        model.gridVisible = false
        model.previewView?.resetZoom()

        // 3b–3e. Drawing on the live picture with the mouse, a label, a pointer,
        // the same drawing zoomed in, and a photo that saves a copy with it.
        await drawingScript(main, into: dir)

        // 4. Recording in progress.
        show(frame(0))
        model.startRecording()
        await pause(4)
        capture(main, withChildren: true, as: "04-recording", in: dir)
        model.stopRecording(reason: nil)
        await pause(2)
        model.message = nil

        // 5. Timelapse running.
        show(frame(3))
        model.settings.timelapseInterval = 30
        model.settings.timelapseDuration = 3600
        model.startTimelapse()
        model.showTimelapse = true
        await pause(2)
        capture(main, withChildren: true, as: "05-timelapse", in: dir)
        model.showTimelapse = false
        await pause(0.5)
        model.stopTimelapse()
        model.message = nil

        // 6–7. Before/after compare.
        if let (before, after) = config.compare {
            model.compareInitialMode = 1
            model.comparePair = ComparePair(before: before, after: after)
            await pause(2.5)
            capture(main, withChildren: true, as: "06-compare-slider", in: dir)
            model.comparePair = nil
            await pause(1)
            model.compareInitialMode = 0
            model.comparePair = ComparePair(before: before, after: after)
            await pause(2.5)
            capture(main, withChildren: true, as: "07-compare-side-by-side", in: dir)
            model.comparePair = nil
            await pause(1)
        }

        // 8. Move to job.
        model.filesToMove = Array(model.library.files.prefix(2))
        await pause(1.5)
        capture(main, withChildren: true, as: "08-move-to-job", in: dir)
        model.filesToMove = nil
        await pause(1)

        // 8b. Quick Look (Space in the side panel) and 8c. the Markup editor on a photo.
        if let photo = model.library.files.first(where: { $0.pathExtension.lowercased() == "jpg" }) {
            model.library.grid = GridSelection(selected: [photo], anchor: photo)
            model.previewSelection()
            await pause(2)
            if let panel = NSApp.windows.first(where: { $0 is QLPreviewPanel && $0.isVisible }) {
                capture(panel, withChildren: false, as: "08b-quick-look", in: dir)
            }
            model.quickLook.close()
            await pause(1)
            // 8b2. The arrow keys in the side panel move the selection, as in Finder; Quick Look follows both ways.
            let files = model.library.files
            if files.count >= 4 {
                model.library.grid = GridSelection(selected: [files[0]], anchor: files[0])
                model.handle(.moveSelection(.right))
                check(model.library.selection == [files[1]], "side panel: → selects the next capture")
                model.handle(.moveSelection(.left))
                check(model.library.selection == [files[0]], "side panel: ← selects the previous capture")
                let frames = model.library.tileFrames
                let columns = frames[files[0]].map { here in frames.values.filter { abs($0.minY - here.minY) < 1 }.count } ?? 0
                model.handle(.moveSelection(.down))
                check(columns > 0 && model.library.selection == [files[min(columns, files.count - 1)]],
                      "side panel: ↓ selects the capture below (\(columns) columns)")
                model.handle(.moveSelection(.up))
                check(model.library.selection == [files[0]], "side panel: ↑ goes back up")
                model.previewSelection()
                await pause(1.5)
                model.handle(.moveSelection(.right))
                await pause(1)
                let panel = QLPreviewPanel.shared()!
                check(panel.currentPreviewItemIndex == 1, "side panel: an open Quick Look follows the arrows")
                panel.currentPreviewItemIndex = 2
                await pause(1)
                check(model.library.selection == [files[2]], "side panel: the arrows in Quick Look move the selection")
                model.quickLook.close()
                await pause(1)
            }
            model.markUp(photo)
            await pause(3)
            capture(main, withChildren: true, as: "08c-markup", in: dir)
            // Cancel: the demo never saves a copy.
            if let sheet = main.attachedSheet { main.endSheet(sheet) }
            model.library.grid = GridSelection()
            await pause(1)
        }

        // 9. First launch: where to save.
        model.showFirstRun = true
        await pause(1.5)
        capture(main, withChildren: true, as: "09-first-run", in: dir)
        model.showFirstRun = false
        await pause(1)

        // 10. Every Settings tab, with the optional parts switched on.
        model.settings.webhookEnabled = true
        model.settings.webhookURL = "https://crm.example.com/microcam"
        // In-memory token (see `activateDemo`); the listener stays on loopback.
        model.settings.mcpEnabled = true
        if !model.settings.streamingEnabled { model.settings.streamingEnabled = true }
        let tabs = ["general", "device", "image", "storage", "timelapse", "preview", "integrations", "stream"]
        for (index, tab) in tabs.enumerated() {
            model.settingsTab = tab
            if index == 0 { model.openSettingsRequest += 1 }
            await pause(index == 0 ? 2 : 1.2)
            if let settings = settingsWindow(besides: main) {
                capture(settings, withChildren: false, as: String(format: "10-settings-%d-%@", index + 1, tab), in: dir)
            }
            if tab == "general", let other = model.languageChoices.first(where: { $0 != model.language }) {
                // A language change offers a restart (the demo keeps it in memory only).
                model.language = other
                await pause(1)
                if let settings = settingsWindow(besides: main) {
                    capture(settings, withChildren: false, as: "10-settings-1-general-restart", in: dir)
                }
                model.language = model.launchLanguage
            }
        }
        try? checks.joined(separator: "\n").appending("\n")
            .write(to: dir.appendingPathComponent("demo-checks.txt"), atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    /// A job the CRM found, with a long customer and device name, in a
    /// window as narrow as the workshop's (0.7.1 put the name in the toolbar
    /// and pushed every capture button into »).
    private func jobCheckToolbarScript(_ main: NSWindow, into dir: URL) async {
        guard let code = model.settings.activeJob?.value else { return }
        let saved = (model.settings.webhookURL, model.settings.webhookEnabled)
        model.settings.webhookURL = "https://crm.example/api/ai/microcam/attachments"
        model.settings.webhookEnabled = true
        await pause(0.5)
        model.setJobCheckForDemo(.found(CRMJobInfo(
            code: code, customerName: "Alexandra Richardson-Whitmore", deviceName: "MacBook Air 13\" M1 2020",
            stateLabel: "Diagnostika", closed: false, url: "https://crm.example/jobs/1")), code: code)
        await pause(1)
        // What a wide window shows (the toolbar always holds an item that is never "visible").
        let wideVisible = main.toolbar?.visibleItems?.count ?? 0
        let wide = main.frame
        main.setFrame(NSRect(x: wide.minX, y: wide.minY, width: 900, height: 560), display: true)
        await pause(1.5)
        capture(main, withChildren: true, as: "01o-job-found-900", in: dir)
        let visible = main.toolbar?.visibleItems?.count ?? 0
        check(wideVisible > 0 && visible == wideVisible,
              "found job in a 900 pt window: no toolbar button in » (\(visible)/\(wideVisible))")
        main.setFrame(wide, display: true)
        model.settings.webhookURL = saved.0
        model.settings.webhookEnabled = saved.1
        await pause(0.5)
    }

    /// The job picker: open jobs from the CRM, then a search by customer.
    private func jobPickerScript(_ main: NSWindow, into dir: URL) async {
        guard let code = model.settings.activeJob?.value else { return }
        let saved = (model.settings.webhookURL, model.settings.webhookEnabled)
        model.settings.webhookURL = "https://crm.example/api/ai/microcam/attachments"
        model.settings.webhookEnabled = true
        func job(_ code: String, _ name: String, _ device: String, _ state: String) -> CRMJobInfo {
            CRMJobInfo(code: code, customerName: name, deviceName: device, stateLabel: state,
                       closed: false, url: "https://crm.example/jobs/\(code)")
        }
        model.demoJobList = [
            job("260518", "Emma Wilson", "iPhone 15 Pro", "Received"),
            job("260512", "Lucas Brown", "MacBook Pro 14\" M3 Pro", "In repair"),
            job(code, "Alexandra Richardson-Whitmore", "MacBook Air 13\" M1 2020", "Diagnostics"),
            job("260497", "Repair Ltd.", "iMac 24\" M1", "Waiting for a part"),
            job("PR-260215", "John Smith", "iPad Pro 11\" (4th generation)", "Diagnostics"),
        ]
        await pause(0.5)
        if let active = model.demoJobList?.first(where: { $0.code == code }) {
            model.setJobCheckForDemo(.found(active), code: code)
        }
        model.showJobPicker = true
        await pause(1.5)
        capture(main, withChildren: true, as: "01p-job-picker", in: dir)
        check(model.showJobPicker, "job picker: the popover is open")
        model.showJobPicker = false
        await pause(0.5)
        model.demoJobList = nil
        model.settings.webhookURL = saved.0
        model.settings.webhookEnabled = saved.1
        await pause(0.5)
    }

    private func toolbarScript(_ main: NSWindow, into dir: URL) async {
        // The agent from 1c is still watching.
        model.settings.showFormatInTitle = false
        model.startRecording()
        await pause(3)
        capture(main, withChildren: true, as: "01e-title-recording-and-agent", in: dir)
        model.stopRecording(reason: nil)
        model.message = nil
        while model.mcp.agentWatching || model.isFinalizingRecording { await pause(0.5) }
        await pause(0.5)
        capture(main, withChildren: true, as: "01d-title-without-resolution", in: dir)
        model.settings.showFormatInTitle = true

        // A narrow window: the sidebar button stays next to the window
        // buttons, also with the sidebar hidden (0.5.0 pushed it into »).
        let wide = main.frame
        main.setFrame(NSRect(x: wide.minX, y: wide.minY, width: 780, height: 500), display: true)
        await pause(1.5)
        capture(main, withChildren: true, as: "01f-narrow-window", in: dir)
        check(!(main.toolbar?.items.isEmpty ?? true), "toolbar present in a narrow window")
        let sidebarToggle = main.toolbar?.items.first { $0.itemIdentifier.rawValue.contains("toggleSidebar") }
        check(sidebarToggle != nil, "sidebar button in the toolbar")
        // visibleItems leaves out what went into the » overflow menu.
        check(main.toolbar?.visibleItems?.contains { $0.itemIdentifier.rawValue.contains("toggleSidebar") } == true,
              "sidebar button visible, not in » (narrow window)")
        NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
        await pause(1.5)
        capture(main, withChildren: true, as: "01g-narrow-sidebar-hidden", in: dir)
        check(main.toolbar?.visibleItems?.contains { $0.itemIdentifier.rawValue.contains("toggleSidebar") } == true,
              "sidebar button visible with the sidebar hidden")
        NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
        await pause(1)
        main.setFrame(wide, display: true)

        // Buttons hidden in Settings → Preview; ⌘I still opens the adjustments.
        model.settings.hiddenToolbarButtons = [.timelapse, .draw, .adjustments]
        await pause(1)
        capture(main, withChildren: true, as: "01m-fewer-buttons", in: dir)
        model.showAdjustments = true
        await pause(1.5)
        check(NSApp.windows.contains { $0.isVisible && String(describing: type(of: $0)).contains("Popover") },
              "image adjustments open from the menu with their button hidden")
        capture(main, withChildren: true, as: "01n-adjustments-from-menu", in: dir)
        model.showAdjustments = false
        await pause(1)
        model.settings.hiddenToolbarButtons = []
        await pause(1)
    }

    /// The Shortcuts actions, run the way the system runs them.
    private func shortcutsScript() async {
        func files() -> Set<String> { Set(model.library.files.map(\.lastPathComponent)) }
        func failure(_ body: () async throws -> Void) async -> ShortcutError? {
            do { try await body(); return nil } catch { return error as? ShortcutError }
        }
        show(frame(0))
        var before = files()
        _ = try? await TakePhotoIntent().perform()
        await pause(1)
        check(files().subtracting(before).contains { $0.hasSuffix(".jpg") }, "Shortcuts: take photo saves a photo")

        before = files()
        _ = try? await StartRecordingIntent().perform()
        check(model.isRecording, "Shortcuts: start recording")
        if case .alreadyRecording = await failure({ _ = try await StartRecordingIntent().perform() }) {
            check(true, "Shortcuts: start while recording says so")
        } else { check(false, "Shortcuts: start while recording says so") }
        await pause(2)
        _ = try? await StopRecordingIntent().perform()
        await pause(1)
        check(!model.isRecording && files().subtracting(before).contains { $0.hasSuffix(".mov") },
              "Shortcuts: stop recording saves the video")
        if case .notRecording = await failure({ _ = try await StopRecordingIntent().perform() }) {
            check(true, "Shortcuts: stop without recording says so")
        } else { check(false, "Shortcuts: stop without recording says so") }

        let job = model.settings.activeJob
        let setJob = SetJobIntent()
        setJob.job = "PR-260500"
        _ = try? await setJob.perform()
        check(model.settings.activeJob?.value == "PR-260500", "Shortcuts: set job")
        setJob.job = "a/b"
        if case .invalidJob = await failure({ _ = try await setJob.perform() }) {
            check(model.settings.activeJob?.value == "PR-260500", "Shortcuts: invalid job is refused")
        } else { check(false, "Shortcuts: invalid job is refused") }
        setJob.job = nil
        _ = try? await setJob.perform()
        check(model.settings.activeJob == nil, "Shortcuts: empty job clears it")
        model.settings.activeJob = job
        model.message = nil
        await pause(1)
    }

    /// File → Import from iPhone or iPad: the menu item, and a photo handed
    /// over the way Continuity Camera does it.
    private func importScript(_ main: NSWindow, into dir: URL) async {
        check(importMenuItem() != nil, "File menu has the Import from iPhone or iPad item")
        var titles: [String] = []
        if let fileMenu = importMenuItem()?.menu, let content = main.contentView {
            // Open the File menu for real and capture it while it tracks. The
            // timer fires on the main thread; it must always end the tracking,
            // or popUp never returns.
            nonisolated(unsafe) let menu = fileMenu
            let timer = Timer(timeInterval: 1, repeats: false) { [self] _ in
                MainActor.assumeIsolated {
                    menuTitles = menu.items.map(\.title)
                    for window in NSApp.windows where window.isVisible && window !== model.mainWindow
                        && String(describing: type(of: window)).contains("Menu") {
                        capture(window, withChildren: false, as: "01l-file-menu", in: dir)
                    }
                    menu.cancelTracking()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            fileMenu.popUp(positioning: nil, at: NSPoint(x: 260, y: content.bounds.height - 40), in: content)
            titles = menuTitles
            check(titles.contains { $0.contains("iPhon") || $0.contains("iPad") }, "open File menu shows \(titles)")
        }
        let before = Set(model.library.files.map(\.lastPathComponent))
        let accepted = NSItemProvider(contentsOf: frame(3)).map { model.importPhotos([$0]) } ?? false
        await pause(2)
        let added = Set(model.library.files.map(\.lastPathComponent)).subtracting(before)
        check(accepted && added.count == 1 && added.first?.hasSuffix(".jpg") == true, "imported photo saved: \(added.sorted())")
        capture(main, withChildren: true, as: "01h-imported-photo", in: dir)
        model.message = nil
    }

    /// Older jobs in the storage folder, found by typing into the side panel's search field.
    private func jobSearchScript(_ main: NSWindow, into dir: URL) async {
        let photos = model.library.files.filter { $0.pathExtension.lowercased() == "jpg" }
        for (index, code) in ["PR-260388", "PR-260215", "PR-259901", "RX-1042"].enumerated() {
            let folder = config.root.appendingPathComponent(code, isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (n, photo) in photos.prefix(index + 2).enumerated() {
                let name = "\(code)_2026-0\(8 - index / 2)-1\(index)_1\(n)-00-00.jpg"
                try? FileManager.default.copyItem(at: photo, to: folder.appendingPathComponent(name))
            }
        }
        let job = model.settings.activeJob
        guard let field = searchFields(in: main.contentView?.superview).first else {
            return check(false, "job search field in the side panel")
        }
        main.makeFirstResponder(field)
        (main.firstResponder as? NSTextView)?.insertText("pr-26", replacementRange: NSRange(location: NSNotFound, length: 0))
        await pause(1.5)
        capture(main, withChildren: true, as: "01i-job-search", in: dir)
        (main.firstResponder as? NSTextView)?.insertText("0215", replacementRange: NSRange(location: NSNotFound, length: 0))
        await pause(1)
        capture(main, withChildren: true, as: "01j-job-search-one", in: dir)
        // Click the one result, like a person would.
        if let table = tableViews(in: main.contentView?.superview).first, table.numberOfRows == 1 {
            let row = table.convert(table.rect(ofRow: 0), to: nil)
            let point = NSPoint(x: row.midX, y: row.midY)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                main.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: main.windowNumber, context: nil, eventNumber: 0,
                                                  clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!)
            }
        }
        await pause(1.5)
        check(model.settings.activeJob?.value == "PR-260215", "a click on a found job switches to it")
        check(field.stringValue.isEmpty, "the search is cleared after switching")
        capture(main, withChildren: true, as: "01k-job-switched", in: dir)
        model.settings.activeJob = job
        await pause(1)
    }

    private func searchFields(in view: NSView?) -> [NSSearchField] {
        guard let view else { return [] }
        return (view as? NSSearchField).map { [$0] } ?? view.subviews.flatMap { searchFields(in: $0) }
    }

    private func tableViews(in view: NSView?) -> [NSTableView] {
        guard let view else { return [] }
        return (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap { tableViews(in: $0) }
    }

    /// A placeholder that AppKit fills with Continuity Camera items when the menu opens.
    private func importMenuItem() -> NSMenuItem? {
        let items = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items) ?? []
        return items.first { $0.identifier == NSMenuItem.importFromDeviceIdentifier }
    }

    private func drawingScript(_ main: NSWindow, into dir: URL) async {
        guard let overlay = model.previewView?.annotationView else { return }

        show(frame(0))
        model.isDrawing = true
        model.drawColor = AppModel.drawColors[1]
        await pause(1)
        // Real mouse events through the window: they must reach the overlay, not pan the image.
        model.drawTool = .ellipse
        await pause(0.2)
        drag(in: main, overlay, from: .init(x: 0.52, y: 0.3), to: .init(x: 0.78, y: 0.72))
        model.drawTool = .arrow
        await pause(0.2)
        drag(in: main, overlay, from: .init(x: 0.18, y: 0.2), to: .init(x: 0.45, y: 0.47))
        model.drawColor = AppModel.drawColors[0]
        model.drawTool = .pen
        await pause(0.2)
        drag(in: main, overlay, from: .init(x: 0.15, y: 0.78), to: .init(x: 0.48, y: 0.8), wave: 0.03)
        check(model.board.persistent.map(\.kind) == [.ellipse, .arrow, .pen], "three shapes drawn with the mouse")
        check(model.zoomScale == 1, "drawing did not pan or zoom the image")
        model.drawColor = AppModel.drawColors[1]
        model.drawTool = .text
        model.textSize = .large
        await pause(0.2)
        overlay.beginText(at: .init(x: 0.55, y: 0.17), text: "C12 short")
        overlay.commitText()
        check(model.board.persistent.last?.text == "C12 short", "label added")
        model.drawTool = .pointer
        await pause(0.2)
        drag(in: main, overlay, from: .init(x: 0.25, y: 0.62), to: .init(x: 0.42, y: 0.56), wave: 0.02)
        check(model.board.hasPointers, "pointer on the board")
        await pause(0.3)
        capture(main, withChildren: true, as: "03b-drawing", in: dir)
        await pause(Double(AnnotationBoard.pointerLifetime) + 0.5)
        check(!model.board.hasPointers, "pointer gone after 2.5 s")

        // A click on the label with the text tool edits it.
        model.drawTool = .text
        await pause(0.2)
        if let label = model.board.persistent.last, let p = label.points.first {
            click(in: main, overlay, at: .init(x: p.x + 0.01, y: p.y + 0.02))
        }
        await pause(0.8)
        let editor = overlay.subviews.compactMap { $0 as? NSTextField }.first
        check(editor?.stringValue == "C12 short", "click on a label opens it for editing")
        capture(main, withChildren: true, as: "03c-text-editing", in: dir)
        overlay.cancelText()

        // The drawing stays on the board when zoomed.
        model.isDrawing = false
        model.previewView?.zoom(by: 2, anchor: CGPoint(x: 0.6, y: 0.55))
        await pause(1)
        capture(main, withChildren: true, as: "03d-drawing-zoomed", in: dir)
        model.previewView?.resetZoom()

        // A photo: the original and a copy with the drawing, including a label
        // still being typed (the photo button does not take the focus from it).
        model.isDrawing = true
        model.drawTool = .text
        await pause(0.3)
        overlay.beginText(at: .init(x: 0.1, y: 0.08), text: "R7")
        let before = Set(model.library.ownFiles)
        model.takePhoto()
        check(model.board.persistent.contains { $0.text == "R7" }, "a label being typed goes into the photo")
        model.isDrawing = false
        await pause(3)
        capture(main, withChildren: true, as: "03e-photo-with-drawing", in: dir)
        let added = Set(model.library.ownFiles).subtracting(before).map(\.lastPathComponent).sorted()
        check(added.count == 2 && added.contains { $0.hasSuffix("_2.jpg") }, "photo and copy saved: \(added)")
        model.clearDrawing()
        check(model.board.isEmpty && overlay.isHidden, "clear all empties the board and hides the overlay")
        model.message = nil
    }

    /// A drag from `a` to `b` (image points), sent to the window like a real mouse.
    private func drag(in window: NSWindow, _ overlay: AnnotationOverlayView, from a: AnnotationPoint,
                      to b: AnnotationPoint, wave: Double = 0) {
        let steps = 16
        window.sendEvent(mouse(.leftMouseDown, a, overlay, window))
        for i in 1...steps {
            let f = Double(i) / Double(steps)
            let p = AnnotationPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f + (i % 2 == 0 ? wave : -wave))
            window.sendEvent(mouse(.leftMouseDragged, p, overlay, window))
        }
        window.sendEvent(mouse(.leftMouseUp, b, overlay, window))
    }

    private func click(in window: NSWindow, _ overlay: AnnotationOverlayView, at p: AnnotationPoint) {
        window.sendEvent(mouse(.leftMouseDown, p, overlay, window))
        window.sendEvent(mouse(.leftMouseUp, p, overlay, window))
    }

    private func mouse(_ type: NSEvent.EventType, _ p: AnnotationPoint, _ overlay: AnnotationOverlayView,
                       _ window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: overlay.convert(overlay.geometry.viewPoint(p), to: nil),
                           modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                           pressure: type == .leftMouseUp ? 0 : 1)!
    }

    /// Viewer mode before a camera computer is found, and its Settings.
    private func runViewerScript(into dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        await pause(1.5)
        guard let main = model.mainWindow else { NSApp.terminate(nil); return }
        main.setFrame(NSRect(x: 80, y: 80, width: 1280, height: 800), display: true)
        await pause(1.5)
        capture(main, withChildren: true, as: "11-viewer", in: dir)
        if config.viewerURL != nil { await viewerToolsScript(main, into: dir) }
        model.openSettingsRequest += 1
        await pause(2)
        if let settings = settingsWindow(besides: main) {
            capture(settings, withChildren: false, as: "12-viewer-settings", in: dir)
        }
        NSApp.terminate(nil)
    }

    /// Viewer connected to a demo stream: the page hides its own tools, the
    /// native ones drive it, and the picture keeps its size.
    private func viewerToolsScript(_ main: NSWindow, into dir: URL) async {
        let viewer = model.viewer
        func js(_ script: String) async -> Any? { try? await viewer.webView?.evaluateJavaScript(script) }
        let imageWidth = "Math.round(live.getBoundingClientRect().width)"
        await pause(4)
        capture(main, withChildren: true, as: "11b-viewer-live", in: dir)
        let feed = await js("document.body.dataset.feed") as? String
        let playing = await js("document.getElementById('video').currentTime > 0") as? Bool
        check(feed == "video" && playing == true, "viewer: plays the H.264 video stream (feed \(feed ?? "-"))")
        check(await js("getComputedStyle(document.getElementById('bar')).display") as? String == "none",
              "viewer: the page hides its own tools")
        check(viewer.photoEnabled == (config.viewerPIN != nil), "viewer: photo button only with a PIN")
        let liveWidth = await js(imageWidth) as? Int
        viewer.isDrawing = true
        await pause(1)
        check(await js("drawing") as? Bool == true, "viewer: Draw turns drawing on in the page")
        _ = await js("shapes.push({kind:'ellipse',points:[{x:.3,y:.3},{x:.6,y:.7}],color:color,width:.006}); redraw(); 0")
        viewer.drawColor = AppModel.drawColors[1]
        viewer.drawTool = .text
        await pause(1)
        check(viewer.hasDrawing, "viewer: the page reports what is drawn")
        let pageTool = await js("tool") as? String, pageColor = await js("color") as? String
        check(pageTool == "text" && pageColor == AppModel.drawColors[1], "viewer: tool and colour reach the page")
        check(await js(imageWidth) as? Int == liveWidth, "viewer: drawing keeps the picture's size")
        capture(main, withChildren: true, as: "11c-viewer-drawing", in: dir)
        if let pin = config.viewerPIN {
            viewer.takePhoto()
            await pause(1.5)
            _ = await js("""
                (() => { const i = document.getElementById('pinInput'); i.value = '\(pin)';
                         i.dispatchEvent(new Event('input')); document.getElementById('pinForm').requestSubmit(); return 0; })()
                """)
            await pause(3)
            check(viewer.showsPhoto, "viewer: Take photo shows the photo")
            capture(main, withChildren: true, as: "11d-viewer-photo", in: dir)
            viewer.backToLive()
            await pause(1.5)
            check(!viewer.showsPhoto, "viewer: Live view goes back")
            check(viewer.galleryAvailable, "viewer: the page offers the photo browser")
            viewer.isGalleryOpen = true
            await pause(2.5)
            check(await js("galleryOpen") as? Bool == true, "viewer: Photos opens the photo browser in the page")
            check((await js("document.querySelectorAll('.tile').length") as? Int ?? 0) > 0, "viewer: the photo browser lists photos")
            check(viewer.isGalleryDocked, "viewer: in a big window the photos are a sidebar")
            // A front-desk viewer window was 889 px wide and got the photos over the picture.
            let frame = main.frame
            main.setFrame(NSRect(x: frame.minX, y: frame.minY, width: 889, height: 669), display: true)
            await pause(1)
            check(viewer.isGalleryDocked, "viewer: an 889 px window still gets the sidebar")
            main.setFrame(frame, display: true)
            await pause(1)
            let sidebarImage = await js("Math.round(live.getBoundingClientRect().left)") as? Int ?? 0
            check(sidebarImage >= Int(ViewerModel.sidebarWidth), "viewer: the picture sits beside the sidebar (left \(sidebarImage))")
            capture(main, withChildren: true, as: "11e-viewer-photos", in: dir)
            // The page gets every key: camera-mode shortcuts (0 resets the zoom) must not swallow a numpad 0.
            _ = await js("showPicker(true); 0")
            await pause(0.5)
            _ = await js("document.getElementById('jobSearch').focus(); 0")
            main.makeFirstResponder(viewer.webView)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let key = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .numericPad, timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: main.windowNumber, context: nil, characters: "0",
                                              charactersIgnoringModifiers: "0", isARepeat: false, keyCode: 82) {
                    NSApp.sendEvent(key)
                }
            }
            await pause(0.5)
            check(await js("document.getElementById('jobSearch').value") as? String == "0", "viewer: a numpad 0 reaches the page")
            _ = await js("showPicker(false); 0")
            _ = await js("document.querySelector('.tile').click(); 0")
            await pause(2)
            check(viewer.showsPhoto && viewer.isGalleryOpen, "viewer: a photo from the sidebar replaces the live picture, the sidebar stays")
            check(!viewer.isDrawing, "viewer: a photo from the browser opens without drawing")
            let saveHidden = await js("document.getElementById('save').classList.contains('hidden')") as? Bool
            check(!viewer.hasDrawing && saveHidden == true, "viewer: no Save without a drawing")
            capture(main, withChildren: true, as: "11f-viewer-photos-photo", in: dir)
            let first = await js("frozen.name") as? String
            _ = await js("document.getElementById('nextShot').click(); 0")
            await pause(1.5)
            let second = await js("frozen.name") as? String
            check(await js("frozen.index") as? Int == 1 && second != nil && second != first, "viewer: the arrow shows the next photo")
            check(await js("document.querySelector('.tile.sel')?.dataset.name") as? String == second, "viewer: the sidebar marks the photo shown")
            // Keys typed into the window, as at the front desk.
            func press(_ characters: String, _ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = []) {
                main.makeFirstResponder(viewer.webView)
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let key = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: main.windowNumber, context: nil, characters: characters,
                                                  charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode) {
                        NSApp.sendEvent(key)
                    }
                }
            }
            let columns = await js("getComputedStyle(document.querySelector('.tiles')).gridTemplateColumns.split(' ').length") as? Int ?? 0
            press(String(Character(UnicodeScalar(UInt16(NSDownArrowFunctionKey))!)), 125, [.numericPad, .function])   // ↓
            await pause(1.5)
            check(await js("frozen.index") as? Int == 1 + columns, "viewer: ↓ goes a row down in the sidebar (\(columns) columns)")
            press(" ", 49)
            await pause(2.5)
            check(viewer.isFullView && main.styleMask.contains(.fullScreen), "viewer: Space shows the photo full screen")
            check(await js("getComputedStyle(document.getElementById('gallery')).display") as? String == "none", "viewer: full screen hides the sidebar")
            capture(main, withChildren: true, as: "11h-viewer-full", in: dir)
            press("\u{1b}", 53)
            await pause(2.5)
            check(!viewer.isFullView && !main.styleMask.contains(.fullScreen) && viewer.isGalleryOpen,
                  "viewer: Esc goes back from full screen, the sidebar stays")
            // The full view ends while the window is still animating into full screen: it comes back out.
            press(" ", 49)
            await pause(0.2)
            _ = await js("setFullView(false); 0")
            await pause(3.5)
            check(!viewer.isFullView && !main.styleMask.contains(.fullScreen),
                  "viewer: leaving the full view during the animation leaves no full screen behind (page \(viewer.isFullView), window \(main.styleMask.contains(.fullScreen)))")
            // Download hands over the original, or the drawing saved first as a copy (not written to Downloads here).
            func handedOver(_ withDrawing: Bool) async -> (name: String, bytes: Int)? {
                let file = try? await viewer.webView?.callAsyncJavaScript("return await microcam.download(w)", arguments: ["w": withDrawing],
                                                                         contentWorld: .page) as? [String: Any]
                guard let name = file?["name"] as? String, let data = (file?["data"] as? String).flatMap({ Data(base64Encoded: $0) })
                else { return nil }
                return (name, data.count)
            }
            check(viewer.downloadAvailable, "viewer: the page offers Download")
            let shown = await js("frozen.name") as? String
            let original = await handedOver(false)
            check(original?.name == shown && (original?.bytes ?? 0) > 1000, "viewer: Download hands over the original")
            _ = await js("shapes.push({kind:'ellipse',points:[{x:.3,y:.3},{x:.6,y:.7}],color:color,width:.006}); redraw(); 0")
            let drawn = await handedOver(true)
            let copyIndex = drawn.flatMap { CaptureFileName.parse($0.name)?.index } ?? 0
            check(drawn != nil && drawn?.name != shown && copyIndex >= 2,
                  "viewer: Download with drawing saves the copy first and hands it over (\(drawn?.name ?? "-"))")
            _ = await js("shapes = []; redraw(); 0")
            capture(main, withChildren: true, as: "11g-viewer-photos-next", in: dir)
            viewer.backToLive()
            await pause(1.5)
        }
        viewer.isDrawing = false
        await pause(1)
        try? checks.joined(separator: "\n").appending("\n")
            .write(to: dir.appendingPathComponent("demo-checks-viewer.txt"), atomically: true, encoding: .utf8)
    }

    private func scrollViews(in view: NSView?) -> [NSScrollView] {
        guard let view else { return [] }
        return (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }

    /// By its SwiftUI identifier first: the Markup window from 8c can linger
    /// visible and would otherwise be captured instead.
    private func settingsWindow(besides main: NSWindow) -> NSWindow? {
        let candidates = NSApp.windows.filter {
            $0 !== main && $0.isVisible && !String(describing: type(of: $0)).contains("Popover")
        }
        return candidates.first { $0.identifier?.rawValue.contains("Settings") == true } ?? candidates.first
    }

    // MARK: Capture

    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    /// `CGWindowListCreateImage` is unavailable in the macOS 15 SDK headers but
    /// still works for the app's own windows; resolve it at runtime.
    private let createImage: CreateImage? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
              let symbol = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(symbol, to: CreateImage.self)
    }()

    private func image(of window: NSWindow) -> CGImage? {
        // kCGWindowListOptionIncludingWindow, kCGWindowImageBoundsIgnoreFraming | kCGWindowImageBestResolution
        createImage?(.null, 1 << 3, UInt32(window.windowNumber), (1 << 0) | (1 << 3))?.takeRetainedValue()
    }

    /// Composites the window with its sheet and popovers onto a soft backdrop.
    private func capture(_ window: NSWindow, withChildren: Bool, as name: String, in dir: URL) {
        var windows = [window]
        if withChildren {
            windows += (window.childWindows ?? []).filter(\.isVisible)
            if let sheet = window.attachedSheet { windows.append(sheet) }
            windows += NSApp.windows.filter {
                $0.isVisible && !windows.contains($0) && String(describing: type(of: $0)).contains("Popover")
            }
        }
        let margin: CGFloat = 48, scale: CGFloat = 2
        let union = windows.map(\.frame).reduce(window.frame) { $0.union($1) }.insetBy(dx: -margin, dy: -margin)
        let width = Int(union.width * scale), height = Int(union.height * scale)
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        let colors = [NSColor(calibratedRed: 0.20, green: 0.23, blue: 0.30, alpha: 1).cgColor,
                      NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.13, alpha: 1).cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: nil, colors: colors, locations: [0, 1]) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(height)), end: CGPoint(x: CGFloat(width), y: 0), options: [])
        }
        for w in windows {
            guard let img = image(of: w) else { continue }
            let rect = CGRect(x: (w.frame.minX - union.minX) * scale, y: (w.frame.minY - union.minY) * scale,
                              width: w.frame.width * scale, height: w.frame.height * scale)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 40, color: NSColor.black.withAlphaComponent(0.5).cgColor)
            ctx.draw(img, in: rect)
            ctx.restoreGState()
        }
        guard let result = ctx.makeImage(),
              let png = NSBitmapImageRep(cgImage: result).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: dir.appendingPathComponent("\(name).png"))
    }
}
