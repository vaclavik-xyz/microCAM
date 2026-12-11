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
                Button { open(job) } label: {
                    HStack(spacing: 4) {
                        if job.closed {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            Text("Job is closed").foregroundStyle(.orange)
                        }
                        Text(verbatim: Self.details(job)).foregroundStyle(.secondary)
                    }
                }
                .help(job.closed ? String(localized: "This job is closed in the CRM. Check the code before you take photos. Click to open it in the CRM.")
                                 : String(localized: "Open the job in the CRM"))
            case .notFound(let message):
                Button { model.checkActiveJob(force: true) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text("Job not found in the CRM")
                    }
                    .foregroundStyle(.orange)
                }
                .help(Self.hint(String(localized: "Check the code for a typo. Photos are still saved. Click to check again."), message))
            case .unverifiable(let message):
                Button { model.checkActiveJob(force: true) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "questionmark.circle")
                        Text("Can't check in the CRM")
                    }
                    .foregroundStyle(.secondary)
                }
                .help(Self.hint(String(localized: "The CRM didn't answer, so the job isn't checked. Photos are still saved. Click to try again."), message))
            }
        }
        .buttonStyle(.plain)
        .font(.callout)
        .lineLimit(1).truncationMode(.tail)
        .frame(maxWidth: 320, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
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
