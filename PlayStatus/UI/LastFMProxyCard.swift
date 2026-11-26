import SwiftUI

struct LastFMProxyCard: View {
    @State private var saved: LastFMProxySettings?
    @State private var draft = LastFMProxySettings()
    @State private var loaded = false
    @State private var loadProblem: String?
    @State private var feedback: String?
    @State private var applying = false
    @State private var test: Task<Void, Never>?

    var body: some View {
        SettingsCard {
            SettingsStackedRow(title: "Last.fm proxy", caption: "Your browser uses its own network settings for sign-in.") {
                Picker("Last.fm proxy mode", selection: $draft.mode) {
                    ForEach(LastFMProxySettings.Mode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)

                if draft.mode != .system {
                    HStack {
                        TextField("Host", text: $draft.host)
                            .accessibilityLabel("Proxy host")
                        TextField("Port", text: $draft.port)
                            .accessibilityLabel("Proxy port")
                            .frame(width: 74)
                    }
                    HStack {
                        TextField("Username (optional)", text: $draft.username)
                            .accessibilityLabel("Proxy username")
                        SecureField("Password (optional)", text: $draft.password)
                            .accessibilityLabel("Proxy password")
                    }
                }

                HStack {
                    Button("Test connection", action: testConnection)
                        .disabled(test != nil)
                    if test != nil { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Apply", action: apply)
                        .disabled(saved == draft)
                }
                .controlSize(.small)
            }
            .disabled(!loaded || applying)

            if let loadProblem { SettingsCardNote(text: loadProblem) }
            if let feedback { SettingsCardNote(text: feedback) }
        }
        .task {
            guard !loaded else { return }
            switch await LastFMClient.shared.proxySettings {
            case .success(let settings):
                saved = settings
                draft = settings
            case .failure(let error):
                loadProblem = "\(error.message) Last.fm requests are paused. Choose a route and apply it to resume."
            }
            loaded = true
        }
        .onChange(of: draft) { _, _ in
            cancelTest()
            feedback = nil
        }
        .onDisappear { cancelTest() }
    }

    private func cancelTest() {
        test?.cancel()
        test = nil
    }

    private func testConnection() {
        let settings = draft
        feedback = nil
        test = Task {
            let message: String
            do {
                try await LastFMClient.shared.testProxy(settings)
                message = "Reached the Last.fm API."
            } catch {
                message = error.localizedDescription
            }
            guard !Task.isCancelled, draft == settings else { return }
            feedback = message
            test = nil
        }
    }

    private func apply() {
        let settings = draft
        cancelTest()
        feedback = nil
        applying = true
        Task {
            defer { applying = false }
            do {
                let value = try await LastFMClient.shared.applyProxy(settings)
                saved = value
                draft = value
                loadProblem = nil
            } catch {
                feedback = error.localizedDescription
            }
        }
    }
}
