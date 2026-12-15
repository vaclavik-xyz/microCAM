import AVFoundation
import AppKit
import ImageIO
import MicroCAMCore
import UniformTypeIdentifiers

/// Shown as a toast over the preview. Each message is new (own `id`), so the
/// same text twice restarts the auto-hide timer.
struct StatusMessage: Equatable, Identifiable {
    let text: String
    let isError: Bool
    let id = UUID()
}

@MainActor
final class AppModel: ObservableObject {
    /// The app's one model, for Shortcuts actions (App Intents), which the
    /// system creates outside the SwiftUI view tree.
    private(set) static weak var current: AppModel?
    @Published var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            scheduleSave()
            if settings.pauseWhenHidden != oldValue.pauseWhenHidden {
                lifecycle.update { $0.pauseWhenHidden = settings.pauseWhenHidden }
            }
            if settings.jobContext != oldValue.jobContext || settings.storageRootPath != oldValue.storageRootPath
                || settings.sortByType != oldValue.sortByType { capturesChanged() }
            streamHub.quality.value = settings.streamQuality
            if settings.streamingEnabled != oldValue.streamingEnabled
                || settings.streamingPort != oldValue.streamingPort { applyStreaming() }
            if settings.mcpEnabled != oldValue.mcpEnabled || settings.mcpPort != oldValue.mcpPort { mcp.apply() }
            if settings.webhookEnabled != oldValue.webhookEnabled || settings.webhookURL != oldValue.webhookURL {
                jobCheckTask?.cancel()   // its answer would be about the old CRM
                jobChecks = [:]   // another CRM, or none: answers about the old one don't apply
                failedSends.resume()
            }
            if settings.activeJob != oldValue.activeJob || settings.jobsEnabled != oldValue.jobsEnabled
                || settings.webhookEnabled != oldValue.webhookEnabled || settings.webhookURL != oldValue.webhookURL {
                checkActiveJob()
            }
        }
    }
    @Published private(set) var cameraAuthorized: Bool?
    @Published var message: StatusMessage?

    let engine = CaptureEngine()
    /// Camera or viewer, fixed for the life of the process; a change in
    /// Settings takes effect after `relaunch()`.
    let launchMode: AppMode
    lazy var viewer = ViewerModel(settings: { [unowned self] in self.settings },
                                  update: { [unowned self] body in body(&self.settings) })
    let lifecycle = LifecycleMonitor()
    weak var mainWindow: NSWindow?
    private let store: SettingsStore
    /// Set only when launched by `scripts/make-screenshots.sh`.
    let demo = DemoConfig.fromEnvironment()
    private var demoDriver: DemoDriver?

    // Presentation state, owned here so the demo script can drive it.
    @Published var showAdjustments = false
    /// The job popover under the job button (pick or type a job).
    @Published var showJobPicker = false
    @Published var showTimelapse = false
    @Published var comparePair: ComparePair?
    @Published var compareInitialMode = 0
    @Published var settingsTab = "device"
    /// Incremented to ask the main window to open Settings (SwiftUI `openSettings`).
    @Published var openSettingsRequest = 0
    private var pendingSave: DispatchWorkItem?

    /// Slider drags change settings dozens of times per second; write them
    /// once they settle (and on a normal quit).
    private func scheduleSave() {
        pendingSave?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.flushSettings() }
        }
        pendingSave = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    func flushSettings() {
        pendingSave?.cancel()
        pendingSave = nil
        store.save(settings)
    }

    let adjustmentsBox = LockedValue(ImageAdjustments.neutral)
    let adjustedMode = LockedValue(false)
    let previewRenderer: MetalPreviewRenderer?
    weak var previewView: PreviewContainerView?
    @Published private(set) var renderMode = RenderMode.passthrough
    @Published var gridVisible = false
    /// Drawing on the live picture: the palette shows and drags draw instead of panning.
    @Published var isDrawing = false {
        didSet { if !isDrawing { previewView?.annotationView.commitText() } }
    }
    @Published private(set) var zoomScale: CGFloat = 1
    private var keyboard: KeyboardMonitor?
    let quickLook = QuickLookController()
    /// Backs the side panel; tells `KeyboardMonitor` where it is.
    weak var sidePanelView: NSView?

    func handle(_ action: ShortcutAction) {
        guard launchMode == .camera else { return }
        switch action {
        case .toggleGrid: gridVisible.toggle()
        case .resetZoom: previewView?.resetZoom()
        case .photo: photoPressed()
        case .selfTimer: selfTimer.isRunning ? cancelSelfTimer() : takePhoto(after: settings.selfTimerDelay)
        case .cancelSelfTimer: cancelSelfTimer()
        case .toggleRecording: toggleRecording()
        case .quickLook: previewSelection()
        case .copySelection: copyFiles(library.selectedFiles)
        case .trashSelection: moveToTrash(library.selectedFiles)
        case .toggleDrawing: isDrawing.toggle()
        case .leaveDrawing: isDrawing = false
        case .moveSelection(let move): moveSelection(move)
        }
    }

    /// The arrow keys in the side panel, as in Finder: one capture selected,
    /// scrolled into view by the panel; an open Quick Look shows it.
    func moveSelection(_ move: GridMove) {
        let grid = library.grid
        let current = grid.anchor.flatMap { grid.selected.contains($0) ? $0 : nil } ?? library.selectedFiles.first
        guard let target = GridNavigation.target(from: current, move: move, order: library.files, frames: library.tileFrames,
                                                 sections: library.sections) else { return }
        library.grid = GridSelection(selected: [target], anchor: target)
        if quickLook.isVisible { preview(library.grid) }
    }

    func zoomChanged(_ scale: CGFloat) { zoomScale = scale }

    /// Menu zoom (⌘+ / ⌘−) around the centre of the picture.
    func zoom(by factor: CGFloat) {
        guard launchMode == .camera else { return }
        previewView?.zoom(by: factor, anchor: CGPoint(x: 0.5, y: 0.5))
    }

    /// Adjustments of the current camera; neutral values are not stored.
    var currentAdjustments: ImageAdjustments {
        get { settings.adjustments(forDevice: engine.currentCameraID) }
        set {
            guard let id = engine.currentCameraID else { return }
            let value = newValue.clamped()
            settings.adjustmentsByDevice[id] = value.isNeutral ? nil : value
            syncAdjustments()
        }
    }

    func syncAdjustments() {
        let a = currentAdjustments
        adjustmentsBox.value = a
        adjustedMode.value = !a.isNeutral
        // Demo mode has no capture session, so it always uses the Metal view.
        renderMode = a.isNeutral && demo == nil ? .passthrough : .adjusted
        previewRenderer?.invalidate()
    }

    init() {
        previewRenderer = MetalPreviewRenderer(adjustments: adjustmentsBox)
        store = demo?.settingsStore() ?? SettingsStore()
        let loaded = store.load()
        settings = loaded
        launchMode = loaded.appMode
        showFirstRun = settings.storageRoot == nil && launchMode == .camera
        language = launchLanguage   // no didSet in init: nothing is written
        let renderer = previewRenderer
        let adjusted = adjustedMode
        let recorder = self.recorder
        let adjustments = adjustmentsBox
        let hub = streamHub
        engine.onVideoSample = { sampleBuffer in
            if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                if adjusted.value { renderer?.push(pixelBuffer) }
                hub.offer(pixelBuffer, adjustments: adjustments.value)
            }
            recorder.appendVideo(sampleBuffer, adjustments: adjustments.value)
        }
        streamHub.onViewersChanged = { [weak self] count in
            guard let self else { return }
            self.streamViewers = count
            self.lifecycle.update { $0.streamViewers = count > 0 }
        }
        engine.onAudioSample = { recorder.appendAudio($0) }
        engine.onVideoDropped = { recorder.noteDroppedFrame() }
        recorder.onFailure = { [weak self] error in
            self?.stopRecording(reason: error.localizedDescription)
        }
        lifecycle.onWillSleep = { [weak self] in
            self?.stopRecording(reason: String(localized: "the Mac went to sleep"))
            self?.stopTimelapse()
            self?.cancelSelfTimer()
        }
        timelapse.onShot = { [weak self] in self?.takePhoto(kind: .timelapse) }
        timelapse.onFinish = { [weak self] in
            guard let self else { return }
            self.lifecycle.update { $0.timelapseRunning = false }
            self.message = StatusMessage(text: String(localized: "Timelapse finished. Photos taken: \(self.timelapse.shotsTaken)."), isError: false)
        }
        lifecycle.update { $0.pauseWhenHidden = settings.pauseWhenHidden }
        lifecycle.onChange = { [weak self] _ in self?.applyLifecycle() }
        engine.onCameraDisconnected = { [weak self] in
            self?.stopRecording(reason: String(localized: "the camera was disconnected"))
            self?.stopTimelapse()
            self?.cancelSelfTimer()
            self?.message = StatusMessage(text: String(localized: "The camera was disconnected. The picture comes back when you connect it again."), isError: true)
        }
        engine.onCamerasChanged = { [weak self] in
            guard let self, self.cameraAuthorized == true,
                  CameraReselectPolicy.shouldSelect(currentID: self.engine.currentCameraID,
                                                    rememberedID: self.settings.lastDeviceID,
                                                    available: self.engine.cameras.map(\.id)) else { return }
            self.selectCamera(self.settings.lastDeviceID)
            self.message = nil
            self.applyLifecycle()
        }
        // Camera mode only: in viewer mode the window holds the stream page, whose PIN, job search and
        // labels need every key (a swallowed numpad 0 kept a PIN like 2026 from being typed).
        keyboard = KeyboardMonitor(isMainWindow: { [weak self] window in
            window != nil && window === self?.mainWindow && self?.launchMode == .camera
        }, isInSidePanel: { [weak self] event in
            guard let view = self?.sidePanelView, view.window === event.window else { return false }
            return view.bounds.contains(view.convert(event.locationInWindow, from: nil))
        }, hasSelection: { [weak self] in self?.library.selection.isEmpty == false },
           isDrawing: { [weak self] in self?.isDrawing == true },
           isCountingDown: { [weak self] in self?.selfTimer.isRunning == true },
           handler: { [weak self] action in self?.handle(action) })
        checkUnfinishedRecordings()
        capturesChanged()
        checkActiveJob()
        if launchMode == .camera { failedSends.resume() }
        Self.current = self
        streamHub.quality.value = settings.streamQuality
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushSettings() }
        }
        // Files may change in Finder while microCAM is in the background.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.capturesChanged() }
        }
        if let demo {
            demoDriver = DemoDriver(model: self, config: demo)
            demoDriver?.start()
        } else if launchMode == .viewer {
            viewer.start()
        } else {
            Task { await start() }
        }
    }

    /// Demo mode: a fake camera fed with still photos, no permission prompts.
    /// With `streamPort` the stream runs too (no Bonjour, PIN only in memory),
    /// so `scripts/stream-smoke.sh` can check it without a camera.
    func activateDemo(root: URL, job: String?, streamPort: Int? = nil, streamPIN: String? = nil,
                      streamMode: StreamMode? = nil, mcpPort: Int? = nil, mcpToken: String? = nil) {
        cameraAuthorized = true
        engine.activateDemo()
        settings.storageRootPath = root.path
        settings.jobsEnabled = job != nil
        settings.activeJob = job.flatMap(JobCode.init)
        settings.recordAudio = false
        showFirstRun = false
        syncAdjustments()
        capturesChanged()
        // The demo never reads or writes the real photo PIN.
        cachedStreamPIN = .some(streamPIN.flatMap { PinGuard.isValidPIN($0) ? $0 : nil })
        if let streamPort {
            settings.streamingPort = streamPort
            if let streamMode { settings.streamingMode = streamMode }
            settings.streamingEnabled = true
        }
        // Same for the MCP token: kept in memory only, generated when not given.
        mcp.useDemoToken(mcpToken)
        if let mcpPort {
            settings.mcpPort = mcpPort
            settings.mcpEnabled = true
        }
    }

    func attachMainWindow(_ window: NSWindow) {
        mainWindow = window
        // AppKit focuses the job field on launch, which would swallow Space/R/G.
        // Start with no text field focused so the shortcuts work right away.
        DispatchQueue.main.async { window.makeFirstResponder(nil) }
        lifecycle.attach(window: window)
        quickLook.attach(to: window)
        // The arrows in Quick Look move the selection along, as in Finder (only while it shows the whole grid).
        quickLook.onCurrentItem = { [weak self] url in
            guard let self, self.library.selection.count <= 1, self.library.files.contains(url),
                  self.library.selection != [url] else { return }
            self.library.grid = GridSelection(selected: [url], anchor: url)
        }
    }

    /// Single place that decides whether the camera runs.
    func applyLifecycle() {
        applyAppNap()
        guard cameraAuthorized == true, demo == nil else { return }
        engine.setRunning(CaptureLifecyclePolicy.shouldRun(lifecycle.state))
    }

    private var awakeActivity: NSObjectProtocol?

    /// See `CaptureLifecyclePolicy.needsAppAwake`.
    private func applyAppNap() {
        let needed = CaptureLifecyclePolicy.needsAppAwake(lifecycle.state)
        if needed, awakeActivity == nil {
            awakeActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Recording, timelapse or live stream in progress")
        } else if !needed, let activity = awakeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            awakeActivity = nil
        }
    }

    func start() async {
        guard launchMode == .camera else { return }
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        cameraAuthorized = granted
        guard granted else { return }
        selectCamera(settings.lastDeviceID)
        applyLifecycle()
        applyStreaming()
        mcp.apply()
    }

    func selectCamera(_ id: String?) {
        let wanted = id.flatMap { settings.lastFormatByDevice[$0] }
        engine.selectCamera(id: id, format: wanted) { [weak self] applied in
            guard let self, let device = self.engine.currentCameraID else { return }
            self.cameraForBoard(device)
            self.settings.lastDeviceID = device
            if let applied { self.settings.lastFormatByDevice[device] = applied }
            self.syncAdjustments()
        }
    }

    func selectFormat(_ format: FormatChoice) {
        engine.selectCamera(id: engine.currentCameraID, format: format) { [weak self] applied in
            guard let self, let device = self.engine.currentCameraID, let applied else { return }
            self.settings.lastFormatByDevice[device] = applied
            self.syncAdjustments()
        }
    }

    func openPrivacySettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Drawing on the picture

    /// What is drawn over the live picture: one board for the app, kept only
    /// in memory and cleared when another camera is selected.
    let board = AnnotationBoard()
    /// The same four colours as the stream page's swatches.
    static let drawColors = ["#ff3b30", "#ffd60a", "#30d158", "#0a84ff"]
    let drawingTools: [AnnotationShape.Kind] = [.arrow, .ellipse, .pen, .text, .pointer]
    @Published var drawTool = AnnotationShape.Kind.arrow
    @Published var drawColor = AppModel.drawColors[0]
    @Published var textSize = AnnotationTextSize.medium
    @Published private(set) var hasDrawing = false
    @Published private(set) var canUndoDrawing = false
    private var boardCameraID: String?

    /// Call after every change of the board.
    func boardChanged() {
        hasDrawing = !board.persistent.isEmpty
        canUndoDrawing = board.persistent.contains { $0.author == AnnotationBoard.bench }
        previewView?.annotationView.boardChanged()
    }

    func undoDrawing() {
        previewView?.annotationView.commitText()
        if board.undo(by: AnnotationBoard.bench) != nil { boardChanged() }
    }

    func clearDrawing() {
        previewView?.annotationView.cancelText()
        if board.clearAll(by: AnnotationBoard.bench) { boardChanged() }
    }

    /// The drawing belongs to the board under one camera; another camera starts clean.
    private func cameraForBoard(_ id: String) {
        defer { boardCameraID = id }
        guard let previous = boardCameraID, previous != id else { return }
        clearDrawing()
    }

    // MARK: Storage and photos

    enum CaptureError: LocalizedError {
        case noStorageRoot, noFrame
        var errorDescription: String? {
            switch self {
            case .noStorageRoot: String(localized: "No folder is chosen for saving. Choose one in Settings → Storage.")
            case .noFrame: String(localized: "The camera isn't sending a picture. Check that it's connected.")
            }
        }
    }

    @Published var showFirstRun = false
    @Published private(set) var captureRevision = 0
    private let photoCapturer = PhotoCapturer()
    /// Names handed out but not yet on disk, so two captures in one second never collide.
    private var pendingURLs = Set<URL>()

    /// Where captures go, named in the app's language.
    var layout: StorageLayout? { settings.layout(language: .app) }

    var captureFolder: URL? {
        layout?.baseFolder(for: settings.jobContext)
    }

    /// `date` names the file; a recovered recording keeps the time it was made.
    func reserveURL(kind: CaptureKind, date: Date = Date()) throws -> URL {
        guard let layout else { throw CaptureError.noStorageRoot }
        let folder = try layout.prepareFolder(for: settings.jobContext, kind: kind)
        let pending = pendingURLs
        let namer = CaptureFileNamer(fileExists: {
            pending.contains($0) || FileManager.default.fileExists(atPath: $0.path)
        })
        let url = namer.nextURL(in: folder, prefix: layout.prefix(for: settings.jobContext), kind: kind, date: date)
        pendingURLs.insert(url)
        return url
    }

    func releaseURL(_ url: URL) { pendingURLs.remove(url) }

    func capturesChanged() {
        captureRevision += 1
        failedSends.dropMissing()
        let context = settings.jobContext
        let layout = layout
        library.reload(folders: layout?.listedFolders(for: context) ?? [],
                       others: { layout?.otherFolders(than: context) ?? [] })
    }

    /// Who asked for a photo; decides the message shown over the preview.
    enum CaptureSource { case local, remote, agent }

    /// A frame older than this is from a camera that stopped.
    static let freshFrame: TimeInterval = 1

    /// Calls back on the main queue with a frame at most `freshFrame` old, or
    /// nil when the camera sends none within `timeout` (e.g. it was paused
    /// and is starting again).
    func waitForFrame(timeout: TimeInterval, since start: Date = Date(), _ completion: @escaping (LatestFrame?) -> Void) {
        if let frame = engine.latestFrame.value, Date().timeIntervalSince(frame.receivedAt) < Self.freshFrame {
            return completion(frame)
        }
        guard Date().timeIntervalSince(start) < timeout else { return completion(nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            MainActor.assumeIsolated { self?.waitForFrame(timeout: timeout, since: start, completion) ?? completion(nil) }
        }
    }

    /// `source` marks a photo requested from the stream page or by an AI
    /// agent; `completion` reports the saved file (main queue). While something
    /// is drawn on the picture, a photo also saves a copy with the drawing next
    /// to it (`…_2.jpg`); `completion` still reports the original.
    func takePhoto(kind: CaptureKind = .photo, source: CaptureSource = .local,
                   completion: ((Result<URL, Error>) -> Void)? = nil) {
        guard let frame = engine.latestFrame.value, Date().timeIntervalSince(frame.receivedAt) < Self.freshFrame else {
            report(CaptureError.noFrame, prefix: String(localized: "Photo not saved"))
            completion?(.failure(CaptureError.noFrame))
            return
        }
        let url: URL
        do {
            url = try reserveURL(kind: kind)
        } catch {
            report(error, prefix: String(localized: "Photo not saved"))
            completion?(.failure(error))
            return
        }
        // A label still being typed belongs to the drawing when the photo button
        // or menu is used here (they don't take the focus from it). Photos from
        // another device or an agent leave the person typing alone.
        if source == .local && kind == .photo { previewView?.annotationView.commitText() }
        // What is drawn now, not when the file is written.
        let shapes = board.photoShapes(for: kind)
        photoCapturer.capture(frame.pixelBuffer, adjustments: adjustmentsBox.value,
                              quality: settings.jpegQuality, to: url) { [weak self] result in
            guard let self else { return }
            self.releaseURL(url)
            switch result {
            case .success:
                guard !shapes.isEmpty else {
                    self.photoSaved(url, copy: nil, source: source)
                    self.autoSendIfEnabled(url, kind: kind)
                    completion?(.success(url))
                    return
                }
                self.renderAnnotatedCopy(of: url, shapes: shapes) { copy in
                    switch copy {
                    case .success(let copy):
                        self.photoSaved(url, copy: copy, source: source)
                        self.autoSendIfEnabled(url, kind: kind)
                        self.autoSendIfEnabled(copy, kind: kind)
                    case .failure(let error):
                        // The photo itself is saved; only the copy failed.
                        self.report(error, prefix: String(localized: "Drawing not saved"))
                        self.capturesChanged()
                        self.autoSendIfEnabled(url, kind: kind)
                    }
                    completion?(.success(url))
                }
            case .failure(let error):
                self.report(error, prefix: String(localized: "Photo not saved"))
                completion?(.failure(error))
            }
        }
    }

    private func photoSaved(_ url: URL, copy: URL?, source: CaptureSource) {
        let name = url.lastPathComponent
        let text: String
        if let copy = copy?.lastPathComponent {
            text = switch source {
            case .local: String(localized: "Saved: \(name), with drawing: \(copy)")
            case .remote: String(localized: "Photo from another device saved: \(name), with drawing: \(copy)")
            case .agent: String(localized: "An agent took a photo: \(name), with drawing: \(copy)")
            }
        } else {
            text = switch source {
            case .local: String(localized: "Saved: \(name)")
            case .remote: String(localized: "Photo from another device saved: \(name)")
            case .agent: String(localized: "An agent took a photo: \(name)")
            }
        }
        message = StatusMessage(text: text, isError: false)
        capturesChanged()
    }

    /// Photos from Continuity Camera (File → Import from iPhone or iPad): saved
    /// like a photo into the current folder, without the image adjustments or
    /// the drawing, which belong to the microscope picture.
    func importPhotos(_ providers: [NSItemProvider]) -> Bool {
        guard launchMode == .camera else { return false }
        let type = UTType.image.identifier
        let images = providers.filter { $0.hasItemConformingToTypeIdentifier(type) }
        guard !images.isEmpty else { return false }
        for provider in images {
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { [weak self] in self?.saveImported(data, error: error) }
                }
            }
        }
        return true
    }

    private func saveImported(_ data: Data?, error: Error?) {
        let prefix = String(localized: "Photo not imported")
        guard let data else { return report(error ?? CocoaError(.fileReadUnknown), prefix: prefix) }
        let url: URL
        do {
            url = try reserveURL(kind: .photo)
        } catch {
            return report(error, prefix: prefix)
        }
        photoCapturer.save(imageData: data, quality: settings.jpegQuality, to: url) { [weak self] result in
            guard let self else { return }
            self.releaseURL(url)
            switch result {
            case .success:
                self.message = StatusMessage(text: String(localized: "Imported: \(url.lastPathComponent)"), isError: false)
                self.capturesChanged()
            case .failure(let error):
                self.report(error, prefix: prefix)
            }
        }
    }

    /// Renders shapes onto a saved capture and stores the result as the next
    /// index of the same timestamp (`…_2.jpg`); the original stays untouched.
    func saveAnnotatedCopy(of source: URL, shapes: [AnnotationShape],
                           completion: @escaping (Result<URL, Error>) -> Void) {
        guard CaptureFileName.parse(source.lastPathComponent) != nil else {
            return completion(.failure(CocoaError(.fileReadInvalidFileName)))
        }
        renderAnnotatedCopy(of: source, shapes: shapes) { result in
            switch result {
            case .success(let url):
                self.message = StatusMessage(text: String(localized: "Drawing from another device saved: \(url.lastPathComponent)"), isError: false)
                self.capturesChanged()
            case .failure(let error):
                self.report(error, prefix: String(localized: "Drawing not saved"))
            }
            completion(result)
        }
    }

    /// The copy with the drawing, written off the main thread; `completion` on the main actor.
    private func renderAnnotatedCopy(of source: URL, shapes: [AnnotationShape],
                                     completion: @escaping @MainActor (Result<URL, Error>) -> Void) {
        let destination = reserveEditedCopyURL(of: source)
        let quality = settings.jpegQuality
        Task.detached(priority: .userInitiated) {
            let result: Result<URL, Error> = Result {
                guard let src = CGImageSourceCreateWithURL(source as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
                      let rendered = AnnotationRenderer.render(shapes, onto: image),
                      let dest = CGImageDestinationCreateWithURL(destination as CFURL, "public.jpeg" as CFString, 1, nil)
                else { throw CocoaError(.fileWriteUnknown) }
                CGImageDestinationAddImage(dest, rendered, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
                return destination
            }
            await MainActor.run {
                self.releaseURL(destination)
                completion(result)
            }
        }
    }

    /// Next free `…_2.jpg` next to `source`, reserved until `releaseURL`.
    private func reserveEditedCopyURL(of source: URL) -> URL {
        let pending = pendingURLs
        let destination = CaptureFileNamer(fileExists: {
            pending.contains($0) || FileManager.default.fileExists(atPath: $0.path)
        }).editedCopyURL(of: source)
        pendingURLs.insert(destination)
        return destination
    }

    /// ⌘C and Copy in the side panel: the files, so Finder pastes them as
    /// files and Mail or Messages as attachments. A single photo also goes as
    /// an image, for apps that paste only pictures (Preview, Notes, a browser).
    func copyFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let items = urls.map { url in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            return item
        }
        if urls.count == 1, let url = urls.first, url.pathExtension.lowercased() == "jpg",
           let data = try? Data(contentsOf: url) {
            items[0].setData(data, forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))
            if let tiff = NSBitmapImageRep(data: data)?.tiffRepresentation { items[0].setData(tiff, forType: .tiff) }
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
        message = StatusMessage(text: String(localized: "Copied: \(urls.count)"), isError: false)
    }

    /// ⌘⌫ and Move to Trash in the side panel. The Trash keeps them, so no
    /// question first, as in Finder. A photo or video still being written
    /// stays, and files being moved to a job can't be touched until that ends.
    func moveToTrash(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard !isMovingFiles else {
            message = StatusMessage(text: String(localized: "Still moving the previous files. Try again in a moment."), isError: false)
            return
        }
        var trashed = 0
        var problems: [String] = []
        for url in urls {
            if pendingURLs.contains(url) {
                problems.append(String(localized: "\(url.lastPathComponent) is still being saved"))
                continue
            }
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                trashed += 1
            } catch {
                problems.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        library.grid = GridSelection()
        capturesChanged()
        if problems.isEmpty {
            message = StatusMessage(text: String(localized: "Moved to Trash: \(trashed)"), isError: false)
        } else {
            let text = String(localized: "Moved to Trash: \(trashed). Not moved: \(problems.joined(separator: "; "))")
            message = StatusMessage(text: text, isError: true)
        }
    }

    /// Space in the side panel: Quick Look over the selection, or closes it.
    func previewSelection() {
        if quickLook.isVisible { return quickLook.close() }
        preview(library.grid)
    }

    /// Quick Look for `selection` (see `GridSelection.previewItems`).
    func preview(_ selection: GridSelection<URL>) {
        guard let preview = selection.previewItems(in: library.files) else { return }
        quickLook.show(items: preview.items, start: preview.start)
    }

    /// Opens the system Markup editor for a photo. Done saves the result as a
    /// new copy next to it (`…_2.jpg`) and selects it; the original is never
    /// touched, as with drawings from the stream page.
    func markUp(_ source: URL) {
        guard let window = mainWindow else { return }
        quickLook.close()
        MarkupSession.start(source, in: window) { [weak self] result in
            guard let self else { return }
            let destination = self.reserveEditedCopyURL(of: source)
            let written = result.flatMap { data in
                // .withoutOverwriting: never replace a file that appeared meanwhile.
                Result { try data.write(to: destination, options: .withoutOverwriting); return destination }
            }
            self.releaseURL(destination)
            switch written {
            case .success(let url):
                self.message = StatusMessage(text: String(localized: "Marked-up copy saved: \(url.lastPathComponent)"), isError: false)
                self.library.selectAfterReload(url)
                self.capturesChanged()
            case .failure(let error):
                self.report(error, prefix: String(localized: "Marked-up copy not saved"))
            }
        }
    }

    func report(_ error: Error, prefix: String) {
        let detail: String
        switch error {
        case StorageError.rootUnavailable(let url):
            detail = String(localized: "the folder \(url.path) isn't available. Check it in Settings → Storage.")
        case StorageError.cannotCreateFolder(let url):
            detail = String(localized: "can't create the folder \(url.path).")
        default:
            detail = error.localizedDescription
        }
        message = StatusMessage(text: "\(prefix): \(detail)", isError: true)
    }

    /// Empty input clears the job. Returns false for an invalid code.
    func setActiveJob(_ raw: String) -> Bool {
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            settings.activeJob = nil
            return true
        }
        guard let code = JobCode(raw) else { return false }
        settings.activeJob = code
        return true
    }

    func chooseStorageRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose the folder where microCAM saves photos and videos")
        panel.directoryURL = settings.storageRoot
            ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        if panel.runModal() == .OK, let url = panel.url {
            settings.storageRootPath = url.path
            showFirstRun = false
            capturesChanged()
        }
    }

    /// Explicit user choice from the first-run sheet, so creating it is fine.
    func useDefaultStorageRoot() {
        guard let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first else { return }
        let url = pictures.appendingPathComponent("microCAM", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            settings.storageRootPath = url.path
            showFirstRun = false
            capturesChanged()
        } catch {
            report(error, prefix: String(localized: "Can't create the folder"))
        }
    }

    func revealCaptureFolder() {
        guard let root = settings.storageRoot else { showFirstRun = true; return }
        let folder = captureFolder ?? root
        let target = FileManager.default.fileExists(atPath: folder.path) ? folder : root
        guard FileManager.default.fileExists(atPath: target.path) else {
            report(StorageError.rootUnavailable(root), prefix: String(localized: "Can't open the folder"))
            return
        }
        NSWorkspace.shared.open(target)
    }

    // MARK: Recording

    @Published private(set) var isRecording = false
    /// Waiting for the microphone before the writer starts.
    @Published private(set) var isStartingRecording = false
    /// Set when the user presses stop while the start is still pending.
    private var pendingStartCancelled = false
    /// The previous file is still being finalized; a new recording must wait.
    @Published private(set) var isFinalizingRecording = false
    @Published private(set) var recordingStartedAt: Date?
    @Published private(set) var droppedFrames = 0
    let recorder = Recorder()
    private var recordingFinalURL: URL?
    private var sleepAssertion: SleepAssertion?
    private var recordingTimer: Timer?

    func toggleRecording() {
        if isRecording {
            stopRecording(reason: nil)
        } else if isStartingRecording {
            pendingStartCancelled = true
        } else {
            startRecording()
        }
    }

    /// Worst status of the staging volume (where the file grows) and the
    /// storage root (where it is moved at the end).
    private func diskStatus() -> DiskSpaceStatus? {
        let volumes = [try? Recorder.stagingDirectory(), settings.storageRoot].compactMap { $0 }
        let bytes = volumes.compactMap {
            try? $0.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
        }
        guard let lowest = bytes.min() else { return nil }
        return DiskSpacePolicy.status(availableBytes: lowest)
    }

    /// A recording that didn't start or stop, with the text shown over the preview.
    struct RecordingFailure: LocalizedError {
        let errorDescription: String?
    }

    /// `agent` marks a recording started by an AI agent over MCP.
    /// `completion` (main queue) reports whether the recording is running.
    func startRecording(agent: Bool = false, completion: ((Result<Void, Error>) -> Void)? = nil) {
        func fail(_ text: String, isError: Bool = true) {
            message = StatusMessage(text: text, isError: isError)
            completion?(.failure(RecordingFailure(errorDescription: text)))
        }
        func fail(_ error: Error) {
            report(error, prefix: String(localized: "Recording didn't start"))
            completion?(.failure(RecordingFailure(errorDescription: message?.text)))
        }
        guard !isRecording, !isStartingRecording else {
            completion?(.failure(RecordingFailure(errorDescription: nil)))
            return
        }
        guard !isFinalizingRecording else {
            return fail(String(localized: "Still saving the previous video. Try again in a moment."), isError: false)
        }
        guard settings.storageRoot != nil else {
            showFirstRun = true
            completion?(.failure(CaptureError.noStorageRoot))
            return
        }
        guard let format = engine.activeFormat, engine.latestFrame.value != nil else { return fail(CaptureError.noFrame) }
        if diskStatus() == .critical {
            return fail(String(localized: "Recording didn't start: less than 500 MB free on the disk. Free up some space."))
        }
        let finalURL: URL
        let stagingURL: URL
        do {
            finalURL = try reserveURL(kind: .video)
            stagingURL = try Recorder.stagingDirectory().appendingPathComponent("\(UUID().uuidString).mov")
        } catch {
            return fail(error)
        }
        isStartingRecording = true
        pendingStartCancelled = false
        let begin: (Bool) -> Void = { [weak self] withAudio in
            guard let self else { return }
            self.isStartingRecording = false
            guard !self.pendingStartCancelled else {
                self.pendingStartCancelled = false
                self.releaseURL(finalURL)
                self.engine.setAudioCapture(microphoneID: nil) { _ in }
                return fail(String(localized: "Recording cancelled."), isError: false)
            }
            // The camera may have stopped while waiting for the microphone.
            guard self.engine.latestFrame.value != nil else {
                self.releaseURL(finalURL)
                self.engine.setAudioCapture(microphoneID: nil) { _ in }
                return fail(CaptureError.noFrame)
            }
            do {
                try self.recorder.start(stagingURL: stagingURL, finalURL: finalURL, format: format,
                                        codec: self.settings.videoCodec, quality: self.settings.videoQuality,
                                        withAudio: withAudio)
            } catch {
                self.releaseURL(finalURL)
                self.engine.setAudioCapture(microphoneID: nil) { _ in }
                return fail(error)
            }
            self.isRecording = true
            self.recordingStartedAt = Date()
            self.recordingFinalURL = finalURL
            self.droppedFrames = 0
            self.lifecycle.update { $0.recording = true }
            if self.settings.preventSleepWhileRecording {
                self.sleepAssertion = SleepAssertion(reason: String(localized: "microCAM is recording a video"))
            }
            if self.diskStatus() == .low {
                self.message = StatusMessage(text: String(localized: "The disk is almost full. Recording stops at 500 MB free."), isError: true)
            } else if agent {
                self.message = StatusMessage(text: String(localized: "An agent started recording."), isError: false)
            }
            self.recordingTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.recordingTick() }
            }
            completion?(.success(()))
        }
        guard settings.recordAudio else { begin(false); return }
        Task {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                message = StatusMessage(text: String(localized: "Recording without sound: microCAM isn't allowed to use the microphone (System Settings → Privacy & Security)."), isError: true)
                begin(false)
                return
            }
            // No microphone chosen means "System default"; nil would detach audio.
            let microphone = settings.lastMicrophoneID ?? AVCaptureDevice.default(for: .audio)?.uniqueID
            engine.setAudioCapture(microphoneID: microphone) { [weak self] attached in
                if !attached {
                    self?.message = StatusMessage(text: String(localized: "Recording without sound: the microphone can't be used."), isError: true)
                }
                begin(attached)
            }
        }
    }

    private func recordingTick() {
        droppedFrames = recorder.stats.value.framesDropped
        if diskStatus() == .critical { stopRecording(reason: String(localized: "the disk is full")) }
    }

    /// `agent` marks a stop requested by an AI agent over MCP; `completion`
    /// (main queue) reports the saved video.
    func stopRecording(reason: String?, agent: Bool = false, completion: ((Result<URL, Error>) -> Void)? = nil) {
        guard isRecording else {
            completion?(.failure(RecordingFailure(errorDescription: nil)))
            return
        }
        isRecording = false
        isFinalizingRecording = true
        recordingTimer?.invalidate()
        recordingTimer = nil
        sleepAssertion = nil
        let finalURL = recordingFinalURL
        recordingFinalURL = nil
        recorder.stop { [weak self] result in
            guard let self else { return }
            self.isFinalizingRecording = false
            if let finalURL { self.releaseURL(finalURL) }
            self.engine.setAudioCapture(microphoneID: nil) { _ in }
            self.recordingStartedAt = nil
            self.droppedFrames = self.recorder.stats.value.framesDropped
            self.lifecycle.update { $0.recording = false }
            switch result {
            case .success(let url):
                let name = url.lastPathComponent
                let text = reason.map { String(localized: "Recording stopped (\($0)). Video saved: \(name)") }
                    ?? (agent ? String(localized: "An agent stopped the recording. Video saved: \(name)")
                              : String(localized: "Video saved: \(name)"))
                self.message = StatusMessage(text: text, isError: reason != nil)
                self.capturesChanged()
                self.autoSendIfEnabled(url, kind: .video)
            case .failure(let error):
                self.report(error, prefix: String(localized: "Video not saved"))
            }
            completion?(result)
        }
    }

    /// Leftovers in the staging folder mean a previous run crashed mid-recording.
    /// Recordings a crash or power cut left in the staging folder: a playable
    /// one goes into the current folder, one that can't be played into the
    /// Trash (see `LeftoverRecordingPolicy`). Saying what happened is enough;
    /// nothing stays behind to report again on the next launch.
    private func checkUnfinishedRecordings() {
        guard let dir = try? Recorder.stagingDirectory(),
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles]),
              !files.isEmpty else { return }
        Task { await recoverLeftovers(files) }
    }

    private func recoverLeftovers(_ files: [URL]) async {
        var recovered: [String] = []
        var trashed = 0
        for file in files {
            let asset = AVURLAsset(url: file)
            let playable = (try? await asset.load(.isPlayable)) == true
            let seconds = playable ? (try? await asset.load(.duration)).map(CMTimeGetSeconds) : nil
            switch LeftoverRecordingPolicy.action(playableSeconds: seconds, hasStorage: settings.storageRoot != nil) {
            case .recover:
                let date = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                guard let target = try? reserveURL(kind: .video, date: date) else { continue }
                defer { releaseURL(target) }
                if (try? FileManager.default.moveItem(at: file, to: target)) != nil { recovered.append(target.lastPathComponent) }
            case .trash:
                if (try? FileManager.default.trashItem(at: file, resultingItemURL: nil)) != nil { trashed += 1 }
            case .keep:
                break
            }
        }
        var parts: [String] = []
        if !recovered.isEmpty {
            parts.append(String(localized: "Recovered an unfinished recording: \(recovered.joined(separator: ", "))"))
            capturesChanged()
        }
        if trashed > 0 {
            parts.append(String(localized: "An unfinished recording ended before it could be played and was moved to the Trash."))
        }
        if !parts.isEmpty { message = StatusMessage(text: parts.joined(separator: " "), isError: false) }
    }

    // MARK: Self-timer

    enum SelfTimerError: LocalizedError {
        case busy, cancelled, invalidDelay
        var errorDescription: String? {
            switch self {
            case .busy: String(localized: "A self-timer is already counting down.")
            case .cancelled: String(localized: "The self-timer was cancelled.")
            case .invalidDelay: String(localized: "The self-timer delay must be 0 to \(SelfTimer.maxDelay) seconds.")
            }
        }
    }

    let selfTimer = SelfTimerRunner()
    /// On in the toolbar: local photos (Space, the button, ⌘T) wait for the
    /// countdown. Not saved, so after a relaunch photos are taken at once.
    @Published var selfTimerOn = false
    /// 0 while off, else the delay; picking a delay turns the self-timer on
    /// and is remembered.
    var selfTimerChoice: Int {
        get { selfTimerOn ? settings.selfTimerDelay : 0 }
        set {
            selfTimerOn = newValue > 0
            if newValue > 0 { settings.selfTimerDelay = newValue }
        }
    }
    /// Told when a running countdown is cancelled instead of taking its photo.
    private var selfTimerCompletion: ((Result<URL, Error>) -> Void)?

    /// Space, the photo button and ⌘T: cancel a running countdown, or take a
    /// photo, after the countdown while the self-timer is on.
    func photoPressed() {
        if selfTimer.isRunning { cancelSelfTimer() }
        else if selfTimerOn { takePhoto(after: settings.selfTimerDelay) }
        else { takePhoto() }
    }

    /// A photo after `seconds` of countdown over the picture, with a beep each
    /// second (0 takes it right away). Only one countdown runs at a time: from
    /// another device or a shortcut a second one fails with `busy`.
    func takePhoto(after seconds: Int, source: CaptureSource = .local,
                   completion: ((Result<URL, Error>) -> Void)? = nil) {
        guard SelfTimer.isValid(remoteDelay: seconds) else {
            completion?(.failure(SelfTimerError.invalidDelay))
            return
        }
        guard seconds > 0 else { return takePhoto(source: source, completion: completion) }
        guard !selfTimer.isRunning else {
            completion?(.failure(SelfTimerError.busy))
            return
        }
        // Fail now rather than after the countdown.
        guard settings.storageRoot != nil else { return takePhoto(source: source, completion: completion) }
        selfTimerCompletion = completion
        selfTimer.start(seconds: seconds, onTick: { left in
            // The last beep differs, so the photo doesn't come as a surprise.
            NSSound(named: left == 1 ? "Pop" : "Tink")?.play()
        }, onFire: { [weak self] in
            guard let self else { return }
            let completion = self.selfTimerCompletion
            self.selfTimerCompletion = nil
            self.takePhoto(source: source, completion: completion)
        })
    }

    func cancelSelfTimer() {
        guard selfTimer.isRunning else { return }
        selfTimer.cancel()
        let completion = selfTimerCompletion
        selfTimerCompletion = nil
        completion?(.failure(SelfTimerError.cancelled))
    }

    // MARK: Timelapse

    let timelapse = TimelapseRunner()

    func startTimelapse() {
        guard !timelapse.isRunning else { return }
        guard settings.storageRoot != nil else { showFirstRun = true; return }
        guard let schedule = TimelapseSchedule(interval: settings.timelapseInterval,
                                               duration: settings.timelapseDuration) else {
            message = StatusMessage(text: String(localized: "Timelapse didn't start: the interval must be at least 1 second and the duration at least one interval (at most 7 days)."),
                                    isError: true)
            return
        }
        lifecycle.update { $0.timelapseRunning = true }
        timelapse.start(schedule)
    }

    func stopTimelapse() { timelapse.stop() }

    // MARK: Library

    let library = LibraryModel()
    @Published var filesToMove: [URL]?

    @Published private(set) var isMovingFiles = false

    /// Runs off the main thread: a move to another volume copies whole videos.
    func moveFiles(_ urls: [URL], to target: JobContext) {
        guard let layout else { showFirstRun = true; return }
        guard !isMovingFiles else {
            message = StatusMessage(text: String(localized: "Still moving the previous files. Try again in a moment."), isError: false)
            return
        }
        isMovingFiles = true
        message = StatusMessage(text: String(localized: "Moving files: \(urls.count)…"), isError: false)
        Task {
            let outcomes = await Task.detached(priority: .userInitiated) {
                JobFileMover(layout: layout).move(urls, to: target)
            }.value
            isMovingFiles = false
            var moved = 0, skipped = 0
            var failed: [MoveOutcome] = []
            for outcome in outcomes {
                switch outcome.result {
                case .success: moved += 1
                case .failure(.alreadyThere): skipped += 1
                case .failure: failed.append(outcome)
                }
            }
            var parts = [String(localized: "Moved: \(moved)")]
            if skipped > 0 { parts.append(String(localized: "already in that job: \(skipped)")) }
            if let first = failed.first {
                parts.append(String(localized: "failed: \(failed.count) (\(first.source.lastPathComponent))"))
            }
            message = StatusMessage(text: parts.joined(separator: ", "), isError: !failed.isEmpty)
            capturesChanged()
        }
    }

    // MARK: Streaming

    /// Bonjour type the viewer looks for.
    static let streamServiceType = "_microcam._tcp"
    let streamHub = StreamHub(queue: DispatchQueue(label: "microcam.stream"))
    private var streamServer: HTTPServer?
    @Published private(set) var streamViewers = 0
    @Published private(set) var streamError: String?
    private var cachedStreamPIN: String?? = nil
    private lazy var streamBackend = StreamBackendAdapter(model: self)

    var streamPIN: String? {
        if case .some(let value) = cachedStreamPIN { return value }
        let value = KeychainToken.read(account: "stream-pin")
        cachedStreamPIN = .some(value)
        return value
    }

    func setStreamPIN(_ pin: String?) {
        let value = pin.flatMap { PinGuard.isValidPIN($0) ? $0 : nil }
        KeychainToken.write(value, account: "stream-pin")
        cachedStreamPIN = .some(value)
    }

    /// Starts, restarts or stops the server to match settings (camera mode only;
    /// a pending switch to viewer mode keeps streaming until the relaunch).
    func applyStreaming() {
        guard launchMode == .camera, settings.streamingEnabled else {
            streamServer?.stop()
            streamServer = nil
            streamError = nil
            return
        }
        if streamServer == nil {
            // The server calls the router on the main queue, so these closures may assume the main actor.
            let router = StreamRouter(backend: streamBackend, mode: { [weak self] in
                MainActor.assumeIsolated { self?.settings.streamingMode ?? .imageOnly }
            }, pin: { [weak self] in
                MainActor.assumeIsolated { self?.streamPIN }
            })
            let hub = streamHub
            let server = HTTPServer(queue: DispatchQueue(label: "microcam.stream.server"), cannotStart: { port, reason in
                String(localized: "The stream can't start on port \(port): \(reason). Try another port.")
            }, onStream: { hub.add($0, feed: $1) }, onStop: { hub.closeAll() }) { request, _, reply in
                router.handle(request, completion: reply)
            }
            server.onError = { [weak self] in self?.streamError = $0 }
            streamServer = server
        }
        guard StreamPort.isValid(settings.streamingPort) else {
            streamServer?.stop()
            streamError = String(localized: "The port must be a number from 1024 to 65535.")
            return
        }
        // Demo mode stays on loopback and off Bonjour so it never shows up as a real bench.
        streamServer?.start(port: UInt16(settings.streamingPort),
                            serviceName: demo == nil ? (Host.current().localizedName ?? "microCAM") : nil,
                            serviceType: Self.streamServiceType, loopbackOnly: demo != nil)
    }

    /// Addresses shown in Settings → Stream. The demo shows a documentation
    /// address so screenshots never reveal a real network.
    func streamAddresses() -> [String] {
        demo == nil ? NetworkAddresses.streamIPv4() : ["192.0.2.10"]
    }

    // MARK: MCP server for AI agents

    private(set) lazy var mcp = MCPController(model: self)

    // MARK: Language

    /// Languages the bundle offers, e.g. `["cs", "en"]`.
    let languageChoices = LanguagePreference.choices(bundleLocalizations: Bundle.main.localizations)
    /// The language picked in Settings (nil = follow the system), as stored at launch.
    private(set) lazy var launchLanguage = storedLanguage()
    /// Current pick; takes effect after `relaunch()`.
    @Published var language: String? {
        didSet {
            guard demo == nil else { return }   // the demo never changes the real setting
            if let value = LanguagePreference.appleLanguages(for: language) {
                UserDefaults.standard.set(value, forKey: LanguagePreference.defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LanguagePreference.defaultsKey)
            }
        }
    }

    /// Only the app's own value, not the system-wide list `UserDefaults` would merge in.
    private func storedLanguage() -> String? {
        guard let id = Bundle.main.bundleIdentifier,
              let domain = UserDefaults.standard.persistentDomain(forName: id) else { return nil }
        return LanguagePreference.choice(appleLanguages: domain[LanguagePreference.defaultsKey] as? [String],
                                         available: languageChoices)
    }

    // MARK: Viewer mode

    /// Mode changes take effect on a fresh process. The helper waits for this
    /// one to quit, opens the bundle again and, should `open` fail, starts the
    /// executable directly. Quits only when the helper is running; otherwise
    /// the user is told to restart by hand and the app stays open.
    func relaunch() {
        flushSettings()
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app", let executable = Bundle.main.executableURL else {
            return relaunchFailed(String(localized: "microCAM isn't running as an app (.app)."))
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 1; /usr/bin/open -n \"$0\" || exec \"$1\"", bundle.path, executable.path]
        do {
            try process.run()
        } catch {
            return relaunchFailed(error.localizedDescription)
        }
        NSApp.terminate(nil)
    }

    private func relaunchFailed(_ detail: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Couldn't restart microCAM")
        alert.informativeText = detail + "\n" + String(localized: "Quit microCAM and open it again. The change applies on the next start.")
        alert.runModal()
    }

    func showFullScreen(on screen: NSScreen) {
        guard let window = mainWindow else { return }
        if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
        window.setFrame(screen.visibleFrame, display: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { window.toggleFullScreen(nil) }
    }

    // MARK: Integrations

    @Published private(set) var isSending = false

    /// Webhook is usable when enabled and the URL is valid http(s).
    var webhookEndpoint: URL? {
        guard settings.webhookEnabled, let raw = settings.webhookURL,
              let url = URL(string: raw.trimmingCharacters(in: .whitespaces)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    /// Sends the given captures one by one; videos only when enabled in Settings.
    func sendToWebhook(_ urls: [URL]) {
        guard let endpoint = webhookEndpoint else {
            message = StatusMessage(text: String(localized: "The webhook isn't set up. Set it up in Settings → Integrations."), isError: true)
            return
        }
        guard !isSending else {
            message = StatusMessage(text: String(localized: "Still sending the previous files. Try again in a moment."), isError: false)
            return
        }
        let files = urls.filter { settings.webhookSendVideos || $0.pathExtension.lowercased() != "mov" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else {
            message = StatusMessage(text: String(localized: "Nothing to send. Sending videos is off in Settings → Integrations."), isError: false)
            return
        }
        isSending = true
        let client = WebhookClient(endpoint: endpoint, token: webhookToken)
        Task {
            var sent = 0
            var failure: String?
            for (index, file) in files.enumerated() {
                message = StatusMessage(text: String(localized: "Sending \(index + 1) of \(files.count)…"), isError: false)
                do {
                    try await client.upload(file: file)
                    sent += 1
                    failedSends.recordSuccess(file)
                } catch {
                    failure = Self.webhookFailureText(error)
                    failedSends.recordFailure(file, error: error)
                    break
                }
            }
            isSending = false
            if let failure {
                message = StatusMessage(text: String(localized: "Sent \(sent) of \(files.count). Error: \(failure)"), isError: true)
            } else {
                message = StatusMessage(text: String(localized: "Files sent: \(sent)"), isError: false)
            }
        }
    }

    /// What went wrong with one upload, for the status line.
    static func webhookFailureText(_ error: Error) -> String {
        switch error {
        case WebhookError.httpStatus(let code, let serverMessage?):
            String(localized: "the server answered with code \(code): \(serverMessage)")
        case WebhookError.httpStatus(let code, nil):
            String(localized: "the server answered with code \(code)")
        default:
            error.localizedDescription
        }
    }

    /// New captures sent on their own (Settings → Integrations → "Send right
    /// after taking"). The endpoint and token are read when each file goes,
    /// so a changed setting applies to files already waiting.
    private lazy var autoSendQueue: WebhookSendQueue = {
        let queue = WebhookSendQueue { [weak self] file in
            guard let endpoint = self?.webhookEndpoint else { throw AutoSendError.notSetUp }
            try await WebhookClient(endpoint: endpoint, token: self?.webhookToken).upload(file: file)
        }
        queue.onResult = { [weak self] file, result in
            guard let self else { return }
            let name = file.lastPathComponent
            switch result {
            case .success:
                self.failedSends.recordSuccess(file)
                self.message = StatusMessage(text: String(localized: "Sent to the webhook: \(name)"), isError: false)
            case .failure(let error):
                self.failedSends.recordFailure(file, error: error)
                let detail = Self.webhookFailureText(error)
                self.message = StatusMessage(
                    text: String(localized: "Not sent to the webhook: \(name). Error: \(detail)"), isError: true)
            }
        }
        return queue
    }()

    enum AutoSendError: LocalizedError {
        case notSetUp
        var errorDescription: String? {
            String(localized: "The webhook isn't set up. Set it up in Settings → Integrations.")
        }
    }

    /// Sends that failed, sent again by themselves or on request.
    lazy var failedSends: FailedSendController = {
        let controller = FailedSendController(
            file: demo == nil ? FailedSendController.defaultFile() : nil,
            isReady: { [weak self] in self?.webhookEndpoint != nil },
            upload: { [weak self] file in
                guard let endpoint = self?.webhookEndpoint else { throw AutoSendError.notSetUp }
                try await WebhookClient(endpoint: endpoint, token: self?.webhookToken).upload(file: file)
            })
        controller.onNotSetUp = { [weak self] in
            self?.message = StatusMessage(
                text: String(localized: "The webhook isn't set up. Set it up in Settings → Integrations."), isError: true)
        }
        controller.onManualRetryFinished = { [weak self] sent, left in
            self?.message = left == 0
                ? StatusMessage(text: String(localized: "Files sent: \(sent)"), isError: false)
                : StatusMessage(text: String(localized: "Sent: \(sent). Still not sent: \(left)"), isError: true)
        }
        return controller
    }()

    /// The webhook token: from the Keychain, never in the demo.
    var webhookToken: String? { demo == nil ? KeychainToken.read() : nil }

    // MARK: Job check in the CRM

    /// The CRM's answers per job code, for this session.
    @Published private(set) var jobChecks: [String: CRMJobCheckState] = [:]
    private var jobCheckTask: Task<Void, Never>?

    /// Where to ask the CRM about `code`; nil when jobs are off or the webhook
    /// isn't the CRM's attachment receiver.
    func jobCheckURL(for code: String) -> URL? {
        guard settings.jobsEnabled, let endpoint = webhookEndpoint else { return nil }
        return CRMJobCheck.jobURL(uploadURL: endpoint, code: code)
    }

    /// Whether the job picker can ask the CRM for its open jobs.
    var canBrowseCRMJobs: Bool { jobListURL(query: "") != nil }

    func jobListURL(query: String) -> URL? {
        guard settings.jobsEnabled, let endpoint = webhookEndpoint else { return nil }
        return CRMJobList.listURL(uploadURL: endpoint, query: query)
    }

    /// Open jobs from the CRM matching `query`; nil when there's no CRM to ask.
    func listCRMJobs(query: String) async -> CRMJobListResult? {
        if let demoJobs = demoJobList {
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return .jobs(needle.isEmpty ? demoJobs : demoJobs.filter {
                [$0.code, $0.customerName ?? "", $0.deviceName ?? ""].contains { $0.localizedCaseInsensitiveContains(needle) }
            })
        }
        guard let url = jobListURL(query: query) else { return nil }
        return await CRMJobList.fetch(listURL: url, token: webhookToken)
    }

    /// Demo only: the CRM's open jobs, without a CRM to ask.
    var demoJobList: [CRMJobInfo]?

    /// Demo only: what the CRM "said", without a CRM to ask.
    func setJobCheckForDemo(_ state: CRMJobCheckState, code: String) {
        guard demo != nil else { return }
        jobCheckTask?.cancel()
        jobChecks[code] = state
    }

    /// What the CRM said about the active job; nil when it isn't asked.
    var activeJobCheck: CRMJobCheckState? {
        guard let code = settings.activeJob?.value, jobCheckURL(for: code) != nil else { return nil }
        return jobChecks[code] ?? .checking
    }

    /// Asks the CRM about the active job, unless it already answered for good
    /// this session. Never blocks taking photos; `force` asks again.
    func checkActiveJob(force: Bool = false) {
        guard let code = settings.activeJob?.value, let url = jobCheckURL(for: code) else { return }
        if !force, jobChecks[code]?.isDefinitive == true { return }
        jobCheckTask?.cancel()
        jobChecks[code] = .checking
        let token = webhookToken
        jobCheckTask = Task { [weak self] in
            let state = await CRMJobCheck.check(code: code, jobURL: url, token: token)
            // Settings changed meanwhile: the answer is about another CRM.
            guard !Task.isCancelled, let self, self.jobCheckURL(for: code) == url else { return }
            self.jobChecks[code] = state
        }
    }

    /// Queues a capture just saved when automatic sending applies to it.
    func autoSendIfEnabled(_ file: URL, kind: CaptureKind) {
        guard webhookEndpoint != nil,
              WebhookAutoSend.shouldSend(file, kind: kind, settings: settings) else { return }
        autoSendQueue.enqueue(file)
    }
}
