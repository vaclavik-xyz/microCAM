import MicroCAMCore
import SwiftUI

/// Marks a capture in the side panel that the webhook didn't take.
struct UnsentBadge: View {
    let url: URL
    @ObservedObject var sends: FailedSendController

    var body: some View {
        if let entry = sends.entry(for: url) {
            Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                .font(.caption2.weight(.semibold)).foregroundStyle(.white)
                .padding(4)
                .background(entry.retriesAutomatically ? Color.orange : Color.red, in: RoundedRectangle(cornerRadius: 4))
                .padding(4)
                .help(UnsentText.tooltip(entry))
        }
    }
}

/// Count of unsent captures in the toolbar; the popover lists them with
/// "Try again" and "Dismiss". Shown only while something is unsent.
struct UnsentToolbarButton: View {
    @ObservedObject var sends: FailedSendController
    @State private var show = false

    var body: some View {
        if !sends.list.isEmpty {
            Button { show.toggle() } label: {
                Label("Not sent: \(sends.list.count)", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                    .labelStyle(.titleAndIcon).foregroundStyle(.orange)
            }
            .help("Files the webhook didn't take")
            .popover(isPresented: $show, arrowEdge: .bottom) {
                UnsentList(sends: sends).padding(16).frame(width: 380)
            }
        }
    }
}

private struct UnsentList: View {
    @ObservedObject var sends: FailedSendController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Not sent").font(.headline)
            Text("microCAM tries again by itself when the network or the server was down. Files the server refused wait for you.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(sends.list.entries.reversed()) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: entry.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                Text(verbatim: UnsentText.status(entry))
                                    .font(.caption)
                                    .foregroundStyle(entry.retriesAutomatically ? Color.secondary : Color.red)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 4)
                            Button { sends.dismiss(entry) } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Dismiss: don't send this file again")
                        }
                    }
                }
            }
            .frame(maxHeight: 260)
            HStack {
                Button("Dismiss all", role: .destructive) { sends.dismissAll() }
                Spacer()
                if sends.isRetrying { ProgressView().controlSize(.small) }
                Button("Try again") { sends.retryAll() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(sends.isRetrying)
            }
        }
    }
}

/// The same count in Settings → Integrations.
struct UnsentSettingsRow: View {
    @ObservedObject var sends: FailedSendController

    var body: some View {
        if !sends.list.isEmpty {
            LabeledContent {
                HStack {
                    if sends.isRetrying { ProgressView().controlSize(.small) }
                    Button("Try again") { sends.retryAll() }.disabled(sends.isRetrying)
                }
            } label: {
                Text("Not sent: \(sends.list.count)")
                Text("microCAM tries again by itself when the network or the server was down. Files the server refused wait for you.")
            }
        }
    }
}

enum UnsentText {
    /// "Server answered 404: Job not found. Waits for you." / "No connection… Tries again at 14:05."
    static func status(_ entry: FailedSend) -> String {
        let reason: String
        switch (entry.statusCode, entry.message) {
        case (let code?, let message?): reason = String(localized: "The server answered with code \(code): \(message)")
        case (let code?, nil): reason = String(localized: "The server answered with code \(code)")
        case (nil, let message?): reason = message
        case (nil, nil): reason = String(localized: "No answer from the server")
        }
        guard let next = entry.nextAttempt else {
            return sentence(reason) + " " + String(localized: "Waits for you to try again.")
        }
        let time = next.formatted(date: .omitted, time: .shortened)
        return sentence(reason) + " " + String(localized: "Tries again at \(time).")
    }

    private static func sentence(_ text: String) -> String {
        guard let last = text.last, !".!?…".contains(last) else { return text }
        return text + "."
    }

    static func tooltip(_ entry: FailedSend) -> String {
        String(localized: "Not sent to the webhook.") + " " + status(entry)
    }
}
