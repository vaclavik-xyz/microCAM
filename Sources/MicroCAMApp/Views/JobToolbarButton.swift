import AppKit
import MicroCAMCore
import SwiftUI

/// The active job in the toolbar; click to change it. Shown only when jobs
/// are on (Settings → Storage).
struct JobToolbarButton: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        // The CRM's verdict sits inside the button, so the toolbar capsule
        // wraps it with the code; the details would push the capture buttons
        // into » of a narrow window, so they are in the tooltip and popover.
        Button { model.showJobPicker.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "tag")
                Text(verbatim: model.settings.activeJob?.value ?? String(localized: "No job"))
                if let check = model.activeJobCheck {
                    JobCheckIcon(state: check)
                }
            }
        }
        .help(model.activeJobCheck.map(JobCheckIcon.help) ?? String(localized: "Job: files go into its folder"))
        .popover(isPresented: $model.showJobPicker, arrowEdge: .bottom) {
            JobForm { model.showJobPicker = false }.padding(16).frame(width: 380)
        }
    }
}

/// What the CRM says about the active job, as an icon in the job button.
/// Shown only when the webhook is the CRM's receiver; never blocks taking photos.
struct JobCheckIcon: View {
    let state: CRMJobCheckState

    var body: some View {
        switch state {
        case .checking:
            ProgressView().controlSize(.mini)
        case .found(let job):
            Image(systemName: job.closed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(job.closed ? Color.orange : Color.green)
        case .notFound:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .unverifiable:
            Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
        }
    }

    static func help(_ state: CRMJobCheckState) -> String {
        switch state {
        case .checking:
            String(localized: "Checking the job in the CRM…")
        case .found(let job):
            JobCheckLabel.hint(JobCheckLabel.details(job), job.closed
                ? String(localized: "This job is closed in the CRM. Check the code before you take photos.")
                : nil)
        case .notFound(let message):
            JobCheckLabel.hint(String(localized: "Job not found in the CRM"),
                               JobCheckLabel.hint(String(localized: "Check the code for a typo. Photos are still saved."), message))
        case .unverifiable(let message):
            JobCheckLabel.hint(String(localized: "Can't check in the CRM"),
                               JobCheckLabel.hint(String(localized: "The CRM didn't answer, so the job isn't checked. Photos are still saved."), message))
        }
    }
}

/// Text helpers for the CRM's answer about a job.
enum JobCheckLabel {
    /// "Jane Doe · MacBook Pro 14" M3 · In repair"
    static func details(_ job: CRMJobInfo) -> String {
        [job.summary, job.stateLabel].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func hint(_ text: String, _ message: String?) -> String {
        guard let message, !message.isEmpty else { return text }
        return text + "\n" + message
    }
}

private struct JobForm: View {
    @EnvironmentObject private var model: AppModel
    let done: () -> Void
    @State private var draft = ""
    @State private var invalid = false
    /// What the CRM listed for `draft`; nil while asking.
    @State private var listed: CRMJobListResult?
    /// Job folders on disk, marked in the list: photos were taken for them.
    @State private var folders: Set<String> = []
    /// The text `listed` answers; a list for older text must not be taken.
    @State private var listedQuery: String?
    /// The highlighted row; Return takes it (see `submit`).
    @State private var highlighted = 0
    /// The arrow keys moved the highlight since the list came.
    @State private var movedHighlight = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Job").font(.headline)
            activeJobDetails
            TextField(model.canBrowseCRMJobs ? String(localized: "Code, customer or device") : String(localized: "e.g. PR-260042"),
                      text: $draft)
                .textFieldStyle(.roundedBorder)
                .onSubmit(submit)
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
            if invalid {
                Text("Use only letters, digits and hyphens.").font(.caption).foregroundStyle(.red)
            }
            if model.canBrowseCRMJobs { crmList }
            HStack {
                Button("No job") { draft = ""; apply(nil) }
                    .disabled(model.settings.activeJob == nil)
                Spacer()
                Button("Set") { apply(nil) }
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                    .help("Use the typed code, also for a job the CRM doesn't list")
            }
        }
        .onAppear { folders = Set(model.layout?.jobFolders().map(\.value) ?? []) }
        // Ask while typing, a moment after the last key; an empty field lists the newest jobs.
        .task(id: draft) {
            guard model.canBrowseCRMJobs else { return }
            if !draft.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            let result = await model.listCRMJobs(query: draft)
            guard !Task.isCancelled else { return }
            listed = result
            listedQuery = draft
            highlighted = 0
            movedHighlight = false
        }
    }

    @ViewBuilder private var activeJobDetails: some View {
        if case .found(let job)? = model.activeJobCheck {
            // What the toolbar icon stands for: who and what this job is.
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: JobCheckLabel.details(job)).font(.callout)
                if job.closed {
                    Label("Job is closed", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange)
                }
                if let url = job.pageURL {
                    Button("Open the job in the CRM") { NSWorkspace.shared.open(url) }
                        .buttonStyle(.link)
                }
            }
            .textSelection(.enabled)
        } else if let check = model.activeJobCheck, check.isProblem {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: JobCheckIcon.help(check)).font(.callout).foregroundStyle(.secondary)
                Button("Check again") { model.checkActiveJob(force: true) }
                    .buttonStyle(.link)
            }
        }
    }

    private var jobs: [CRMJobInfo] {
        if case .jobs(let jobs)? = listed { return jobs }
        return []
    }

    /// Open jobs from the CRM: newest first, or those matching what is typed.
    @ViewBuilder private var crmList: some View {
        switch listed {
        case nil:
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 60)
        case .failed(let message)?:
            Text(JobCheckLabel.hint(String(localized: "Can't load the jobs from the CRM. Type the code instead."), message))
                .font(.callout).foregroundStyle(.secondary)
        case .jobs(let jobs)? where jobs.isEmpty:
            Text("No open job matches. Set the typed code to use it anyway.")
                .font(.callout).foregroundStyle(.secondary)
        case .jobs(let jobs)?:
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(jobs.enumerated()), id: \.element.code) { index, job in
                            CRMJobRow(job: job, hasPhotos: folders.contains(job.code),
                                      current: job.code == model.settings.activeJob?.value,
                                      highlighted: index == highlighted)
                                .id(index)
                                .onTapGesture { apply(job.code) }
                        }
                    }
                }
                // A popover gives a scroll view no height of its own: size it
                // to its rows, up to about seven of them.
                .frame(height: min(CGFloat(jobs.count) * 46, 322))
                .onChange(of: highlighted) { _, row in scroller.scrollTo(row) }
            }
        }
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard !jobs.isEmpty else { return .ignored }
        highlighted = min(max(highlighted + step, 0), jobs.count - 1)
        movedHighlight = true
        return .handled
    }

    /// Return: a job the CRM listed for exactly this text (the typed code
    /// itself, a row picked with the arrows, else the best match), or the
    /// typed code while the list is still coming or empty. Never a row of a
    /// list for older text: photos would go into the wrong job.
    private func submit() {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = listedQuery == draft ? jobs : []
        if let exact = current.first(where: { $0.code.caseInsensitiveCompare(typed) == .orderedSame }) {
            return apply(exact.code)
        }
        if current.indices.contains(highlighted), movedHighlight || !typed.isEmpty {
            return apply(current[highlighted].code)
        }
        if !typed.isEmpty { apply(nil) }
    }

    private func apply(_ code: String?) {
        invalid = !model.setActiveJob(code ?? draft)
        guard !invalid else { return }
        done()
        // Give the keyboard back to the main window so Space/R/G work again.
        model.mainWindow?.makeFirstResponder(nil)
    }
}

/// One open job in the picker: code, customer and device, state.
private struct CRMJobRow: View {
    let job: CRMJobInfo
    let hasPhotos: Bool
    let current: Bool
    let highlighted: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(verbatim: job.code).font(.body.weight(.semibold)).monospacedDigit()
                    if current {
                        Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.tint)
                    }
                    if hasPhotos {
                        Image(systemName: "photo").font(.caption).foregroundStyle(.secondary)
                            .help("Photos were already taken for this job")
                    }
                }
                if !job.summary.isEmpty {
                    Text(verbatim: job.summary).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
            }
            Spacer(minLength: 6)
            Text(verbatim: job.stateLabel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.vertical, 5).padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(highlighted ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }
}

private extension CRMJobCheckState {
    /// The CRM didn't confirm the job: worth checking again.
    var isProblem: Bool {
        switch self {
        case .notFound, .unverifiable: true
        case .checking, .found: false
        }
    }
}
