import AppKit
import MicroCAMCore
import SwiftUI

/// The active job in the toolbar; click to change it. Shown only when jobs
/// are on (Settings → Storage).
struct JobToolbarButton: View {
    @EnvironmentObject private var model: AppModel
    @State private var show = false

    var body: some View {
        HStack(spacing: 8) {
            Button { show.toggle() } label: {
                Label(model.settings.activeJob?.value ?? String(localized: "No job"), systemImage: "tag")
                    .labelStyle(.titleAndIcon)
            }
            .help("Job: files go into its folder")
            .popover(isPresented: $show, arrowEdge: .bottom) {
                JobForm { show = false }.padding(16).frame(width: 300)
            }
            if let check = model.activeJobCheck {
                JobCheckLabel(state: check)
            }
        }
    }
}

/// What the CRM says about the active job: customer, device and state, or a
/// warning. Shown only when the webhook is the CRM's receiver; never blocks
/// taking photos.
struct JobCheckLabel: View {
    @EnvironmentObject private var model: AppModel
    let state: CRMJobCheckState

    var body: some View {
        Group {
            switch state {
            case .checking:
                ProgressView().controlSize(.small)
                    .help("Checking the job in the CRM…")
            case .found(let job):
                // An icon only: the details would push the toolbar buttons
                // into the overflow menu of a narrow window. They are in the
                // tooltip and in the job popover.
                Button { open(job) } label: {
                    Image(systemName: job.closed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(job.closed ? Color.orange : Color.green)
                }
                .help(Self.hint(Self.details(job), job.closed
                    ? String(localized: "This job is closed in the CRM. Check the code before you take photos. Click to open it in the CRM.")
                    : String(localized: "Open the job in the CRM")))
            case .notFound(let message):
                Button { model.checkActiveJob(force: true) } label: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .help(Self.hint(String(localized: "Job not found in the CRM"),
                                Self.hint(String(localized: "Check the code for a typo. Photos are still saved. Click to check again."), message)))
            case .unverifiable(let message):
                Button { model.checkActiveJob(force: true) } label: {
                    Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
                }
                .help(Self.hint(String(localized: "Can't check in the CRM"),
                                Self.hint(String(localized: "The CRM didn't answer, so the job isn't checked. Photos are still saved. Click to try again."), message)))
            }
        }
        .buttonStyle(.plain)
        .font(.callout)
    }

    /// "Jane Doe · MacBook Pro 14" M3 · In repair"
    static func details(_ job: CRMJobInfo) -> String {
        [job.summary, job.stateLabel].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func hint(_ text: String, _ message: String?) -> String {
        guard let message, !message.isEmpty else { return text }
        return text + "\n" + message
    }

    private func open(_ job: CRMJobInfo) {
        if let url = job.pageURL { NSWorkspace.shared.open(url) }
    }
}

private struct JobForm: View {
    @EnvironmentObject private var model: AppModel
    let done: () -> Void
    @State private var draft = ""
    @State private var invalid = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Job").font(.headline)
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
            }
            TextField("e.g. PR-260042", text: $draft)
                .textFieldStyle(.roundedBorder)
                .onSubmit(apply)
            if invalid {
                Text("Use only letters, digits and hyphens.").font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button("No job") { draft = ""; apply() }
                    .disabled(model.settings.activeJob == nil)
                Spacer()
                Button("Set", action: apply).keyboardShortcut(.defaultAction)
            }
        }
        .onAppear { draft = model.settings.activeJob?.value ?? "" }
    }

    private func apply() {
        invalid = !model.setActiveJob(draft)
        guard !invalid else { return }
        done()
        // Give the keyboard back to the main window so Space/R/G work again.
        model.mainWindow?.makeFirstResponder(nil)
    }
}
