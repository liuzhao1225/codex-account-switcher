import Combine
import Foundation
import SwiftUI
import SwitcherCore

@MainActor
final class ManualConfigurationDraft: ObservableObject {
    @Published var name = ""
    @Published var note = ""
    private(set) var loadedDetails: ManualConfigurationDetails?
    @Published var format: UpstreamAPIFormat = .responses
    @Published var domain = "" {
        didSet { if domain != oldValue { invalidateModels() } }
    }
    @Published var key = "" {
        didSet { if key != oldValue { invalidateModels() } }
    }
    @Published var selectedModel = ""
    @Published private(set) var models: [String] = []
    @Published private(set) var isFetching = false
    @Published private(set) var fetchError: ModelListError?
    private let client: any ModelListFetching
    private var fetchTask: Task<Void, Never>?
    private var generation = UUID()

    init(client: any ModelListFetching = ModelListClient()) { self.client = client }

    var canFetch: Bool {
        !domain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && canFetch && !isFetching
    }

    @discardableResult
    func fetchModels() -> Task<Void, Never>? {
        guard canFetch, !isFetching else { return nil }
        let requestID = UUID()
        generation = requestID
        let domain = domain
        let key = key
        fetchError = nil
        models = []
        isFetching = true
        let task = Task { [weak self, client] in
            do {
                let models = try await client.fetchModels(domain: domain, key: key)
                guard let self, !Task.isCancelled, generation == requestID else { return }
                self.models = models
                isFetching = false
                fetchTask = nil
            } catch {
                guard let self, !Task.isCancelled, generation == requestID else { return }
                isFetching = false
                fetchTask = nil
                if !(error is CancellationError) {
                    fetchError = error as? ModelListError ?? .requestFailed
                }
            }
        }
        fetchTask = task
        return task
    }

    func load(_ details: ManualConfigurationDetails) {
        let profile = details.profile
        domain = profile.apiBaseURL ?? ""
        key = details.key
        name = profile.displayName
        note = profile.note ?? ""
        format = profile.upstreamAPIFormat ?? .responses
        selectedModel = ""
        loadedDetails = details
    }

    func clearSensitiveData() {
        invalidateModels()
        key = ""
        loadedDetails = nil
    }

    private func invalidateModels() {
        generation = UUID()
        fetchTask?.cancel()
        fetchTask = nil
        models = []
        selectedModel = ""
        fetchError = nil
        isFetching = false
    }
}

struct ManualConfigurationForm: View {
    @ObservedObject var model: AppModel
    let onBack: () -> Void
    let editingID: UUID?
    @ViewState private var isLoading: Bool
    @ViewState private var loadFailed = false
    @StateObject private var draft: ManualConfigurationDraft
    @ViewState private var saveError: String?

    init(
        model: AppModel, draft: ManualConfigurationDraft = ManualConfigurationDraft(),
        editingID: UUID? = nil,
        onBack: @escaping () -> Void
    ) {
        self.model = model
        self.onBack = onBack
        self.editingID = editingID
        _isLoading = ViewState(initialValue: editingID != nil)
        _draft = StateObject(wrappedValue: draft)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    FormField(title: model.text("configuration_name")) {
                        TextField(model.text("configuration_name"), text: $draft.name)
                            .accessibilityLabel(model.text("configuration_name"))
                    }
                    FormField(title: model.text("api_base_url")) {
                        TextField(model.text("api_base_url"), text: $draft.domain)
                            .accessibilityLabel(model.text("api_base_url"))
                    }
                    FormField(title: model.text("api_key")) {
                        SecureField(model.text("api_key"), text: $draft.key)
                            .accessibilityLabel(model.text("api_key"))
                    }
                    Picker(model.text("upstream_format"), selection: $draft.format) {
                        Text("Responses").tag(UpstreamAPIFormat.responses)
                        Text("Chat Completions").tag(UpstreamAPIFormat.chatCompletions)
                    }
                    if draft.format == .chatCompletions {
                        Text(model.text("chat_requires_routing")).font(.caption).foregroundStyle(.secondary)
                    }
                    StatusNotice(text: model.text("automatic_routing_models"))
                    if editingID != nil {
                        TextField(model.text("account_note"), text: $draft.note)
                            .accessibilityLabel(model.text("account_note"))
                        Text(model.text("manual_edit_hint")).font(.caption).foregroundStyle(.secondary)
                    }
                    if editingID == nil {
                        Text(model.text("manual_configuration_hint"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let saveError { Text(saveError).font(.caption).foregroundStyle(.red) }
                }
                .padding(SwitcherDesign.inset)
            }
            .frame(height: 380)
            Divider()
            HStack {
                if model.isMutating || model.isRoutingBusy { ProgressView().controlSize(.small) }
                Spacer()
                Button(model.text("cancel")) {
                    draft.clearSensitiveData()
                    onBack()
                }
                Button(model.text("save_manual_configuration")) {
                    Task {
                        do {
                            if let editingID {
                                try await model.updateManualConfiguration(
                                    id: editingID, name: draft.name,
                                    domain: draft.domain, key: draft.key, modelID: nil,
                                    upstreamAPIFormat: draft.format, note: draft.note, expected: draft.loadedDetails)
                            } else {
                                try await model.addManualConfiguration(
                                    name: draft.name, domain: draft.domain,
                                    key: draft.key, modelID: nil, upstreamAPIFormat: draft.format)
                            }
                            draft.clearSensitiveData()
                            onBack()
                        } catch {
                            saveError =
                                (error as? ManualConfigurationError)?.message(language: model.settings.language)
                                ?? (error as? ModelListError)?.message(
                                    language: model.settings.language)
                                ?? error.localizedDescription
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!draft.canSave || isLoading || loadFailed)
            }
            .padding(SwitcherDesign.inset)
            .background(.regularMaterial)
        }
        .font(SwitcherDesign.body)
        .tint(SwitcherDesign.accent)
        .accentColor(SwitcherDesign.accent)
        .background(SwitcherDesign.canvas)
        .textFieldStyle(.roundedBorder)
        .disabled(model.isMutating || model.isRoutingBusy || isLoading)
        .overlay { if isLoading { ProgressView() } }
        .task(id: editingID) {
            guard let editingID else { return }
            do {
                let details = try await model.manualConfigurationDetails(id: editingID)
                try Task.checkCancellation()
                draft.load(details)
            } catch is CancellationError { return } catch {
                saveError = error.localizedDescription
                loadFailed = true
            }
            isLoading = false
        }
        .onDisappear { draft.clearSensitiveData() }
    }
}
