import AppKit
import MicroCAMCore
import SwiftUI

/// The active job in the toolbar; click to change it. Shown only when jobs
/// are on (Settings → Storage).
struct JobToolbarButton: View {
    @EnvironmentObject private var model: AppModel
    @State private var show = false

    var body: some View {
        // The CRM's verdict sits inside the button, so the toolbar capsule
        // wraps it with the code; the details would push the capture buttons
        // into » of a narrow window, so they are in the tooltip and popover.
        Button { show.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "tag")
                Text(verbatim: model.settings.activeJob?.value ?? String(localized: "No job"))
                if let check = model.activeJobCheck {
                    JobCheckIcon(state: check)
                }
            }
        }
        .help(model.activeJobCheck.map(JobCheckIcon.help) ?? String(localized: "Job: files go into its folder"))
        .popover(isPresented: $show, arrowEdge: .bottom) {
            JobForm { show = false }.padding(16).frame(width: 300)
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
            } else if let check = model.activeJobCheck, check.isProblem {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: JobCheckIcon.help(check)).font(.callout).foregroundStyle(.secondary)
                    Button("Check again") { model.checkActiveJob(force: true) }
                        .buttonStyle(.link)
                }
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

private extension CRMJobCheckState {
    /// The CRM didn't confirm the job: worth checking again.
    var isProblem: Bool {
        switch self {
        case .notFound, .unverifiable: true
        case .checking, .found: false
        }
    }
}
