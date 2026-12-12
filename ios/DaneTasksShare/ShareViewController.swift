import DaneTasksKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        guard let context = extensionContext else { return }
        let host = UIHostingController(rootView: ShareSheet(context: context))
        addChild(host)
        view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        host.didMove(toParent: self)
    }
}

@MainActor
private struct ShareSheet: View {
    let context: NSExtensionContext

    @State private var draft: ShareDraft?
    @State private var connectionID: UUID?
    @State private var destination: String?
    @State private var isSaving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if draft != nil {
                    Form {
                        Section("Title") {
                            TextField("Task title", text: binding(\.title), axis: .vertical)
                                .accessibilityLabel("Task title")
                        }
                        Section("Notes") {
                            TextField("Add notes", text: binding(\.notes), axis: .vertical)
                                .lineLimit(2...8)
                                .accessibilityLabel("Notes")
                            if let url = draft?.link {
                                Label(url.absoluteString, systemImage: "link")
                                    .font(.footnote).foregroundStyle(.secondary)
                                    .accessibilityLabel("Link included in notes: \(url.absoluteString)")
                            }
                        }
                        Section {
                            LabeledContent("List") { Label("Inbox", systemImage: "tray") }
                            if let destination { LabeledContent("Server", value: destination) }
                        } footer: {
                            Text("Saved as one task, exactly as written.")
                        }
                        if let error {
                            Section {
                                Label(error, systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                    .disabled(isSaving)
                } else if let error {
                    ContentUnavailableView("Couldn’t open this share", systemImage: "square.and.arrow.down",
                                           description: Text(error))
                } else {
                    ProgressView("Reading shared item…")
                }
            }
            .navigationTitle("Add to Tasks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        context.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                    }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView().accessibilityLabel("Saving task")
                    } else {
                        Button("Save") { Task { await save() } }
                            .disabled(connectionID == nil || draft?.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
                    }
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .task {
            do {
                let draft = try await Self.loadDraft(from: context)
                guard let connection = try SavedConnection.read() else { throw TaskEntryError.notConfigured }
                _ = try inbox(for: connection.id)
                self.draft = draft
                connectionID = connection.id
                destination = connection.baseURL.host
            } catch { self.error = TaskEntryError.message(for: error) }
        }
    }

    private func binding(_ key: WritableKeyPath<ShareDraft, String>) -> Binding<String> {
        Binding(get: { draft?[keyPath: key] ?? "" }, set: { draft?[keyPath: key] = $0 })
    }

    private func inbox(for connection: UUID) throws -> String {
        guard let snapshot = try WidgetFile.read() else { throw TaskEntryError.missingInbox }
        return try snapshot.shareInbox(for: connection)
    }

    private func save() async {
        guard !isSaving, let draft, let connectionID else { return }
        isSaving = true
        error = nil
        var submitted = false
        do {
            // Re-read on confirmation: Settings may have changed since preview.
            guard let connection = try SavedConnection.read() else { throw TaskEntryError.notConfigured }
            let snapshot = try WidgetFile.read()
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let api = APIClient(transport: URLSessionTransport(session: session)) { connection.configuration }
            submitted = true
            try await draft.save(previewedConnection: connectionID, connection: connection.id, snapshot: snapshot, api: api)
            context.completeRequest(returningItems: nil, completionHandler: nil)
        } catch {
            var message = TaskEntryError.message(for: error)
            if submitted, let apiError = error as? APIError {
                switch apiError {
                case .transport, .invalidResponse:
                    message += " Check Inbox before trying again; the task may already have been saved."
                default: break
                }
            }
            self.error = message
            isSaving = false
            UIAccessibility.post(notification: .announcement, argument: message)
        }
    }

    private static func loadDraft(from context: NSExtensionContext) async throws -> ShareDraft {
        let items = context.inputItems.compactMap { $0 as? NSExtensionItem }
        var bodies: [String] = []
        var url: URL?
        var suggestedTitle: String?
        func addText(_ string: String?) {
            let text = string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !text.isEmpty, !bodies.contains(text) { bodies.append(text) }
        }
        for item in items {
            suggestedTitle = suggestedTitle ?? item.attributedTitle?.string
            addText(item.attributedContentText?.string)
            for provider in item.attachments ?? [] {
                // Ask for the host's actual representation, not an abstract
                // parent type (for example public.utf8-plain-text vs public.text).
                let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
                if let type = types.first(where: { $0.conforms(to: .url) }) {
                    let value = try await provider.loadItem(forTypeIdentifier: type.identifier, options: nil)
                    let link = value as? URL ?? (value as? String).flatMap(URL.init(string:))
                        ?? (value as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    guard let link, url == nil || url == link else { throw TaskEntryError.unsupportedShare }
                    url = link
                    suggestedTitle = suggestedTitle ?? provider.suggestedName
                } else if let type = types.first(where: { $0.conforms(to: .plainText) || $0 == .text }) {
                    let value = try await provider.loadItem(forTypeIdentifier: type.identifier, options: nil)
                    let text = value as? String ?? (value as? NSAttributedString)?.string
                        ?? (value as? Data).flatMap {
                            String(data: $0, encoding: type == .utf16PlainText ? .utf16 : .utf8)
                        }
                    guard let text else { throw TaskEntryError.unsupportedShare }
                    addText(text)
                }
            }
        }
        guard let draft = ShareDraft(text: bodies.joined(separator: "\n"), url: url, suggestedTitle: suggestedTitle) else {
            throw TaskEntryError.unsupportedShare
        }
        return draft
    }
}
