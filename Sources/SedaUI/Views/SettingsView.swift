import AppKit
import SedaCore
import ServiceManagement
import SwiftUI

@MainActor protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

@MainActor protocol FolderSelectionPanel {
    var canChooseDirectories: Bool { get set }
    var canChooseFiles: Bool { get set }
    var allowsMultipleSelection: Bool { get set }
    var url: URL? { get }
    func runModal() -> NSApplication.ModalResponse
}

extension NSOpenPanel: FolderSelectionPanel {}

public struct SettingsView: View {
    @Bindable var appState: AppState
    private let loginItem: (any LoginItemService)?

    @State private var selectedTab: Int
    @State private var credentials: [SecretKey: String] = [:]
    @State private var launchAtLogin: Bool = false

    @State private var draft = RoutingDraft()

    struct RoutingDraft: Equatable {
        var name = ""
        var account = ""
        var regex = ""
        var folder = ""

        var canAdd: Bool { !name.isEmpty && !folder.isEmpty }

        @MainActor
        mutating func add(to state: AppState) {
            guard canAdd else { return }
            state.config.routingRules.append(
                RoutingRule(
                    name: name, accountEmail: account.isEmpty ? nil : account,
                    titleRegex: regex.isEmpty ? nil : regex, outputFolder: folder))
            self = RoutingDraft()
            state.saveConfig()
        }
    }

    static func chooseRuleFolder(
        _ draft: Binding<RoutingDraft>, choose: @escaping @MainActor () -> String? = folderPicker()
    ) -> @MainActor () -> Void {
        {
            let original = draft.wrappedValue
            guard let path = choose(), draft.wrappedValue == original else { return }
            draft.wrappedValue.folder = path
        }
    }

    func addRuleAction(_ draft: Binding<RoutingDraft>) -> @MainActor () -> Void {
        { [appState] in draft.wrappedValue.add(to: appState) }
    }

    func removeRuleAction(_ id: UUID) -> @MainActor () -> Void {
        { [appState] in
            var rules = appState.config.routingRules
            rules.removeAll { $0.id == id }
            guard rules.count != appState.config.routingRules.count else { return }
            appState.config.routingRules = rules
            appState.saveConfig()
        }
    }

    public init(appState: AppState, initialTab: Int = 0) {
        self.init(
            appState: appState, initialTab: initialTab,
            loginItem: Self.loginItem(bundled: SedaNotifications.isRunningInsideAppBundle))
    }

    static func loginItem(bundled: Bool) -> (any LoginItemService)? {
        bundled ? SMAppService.mainApp : nil
    }

    init(appState: AppState, initialTab: Int = 0, loginItem: (any LoginItemService)?) {
        self.loginItem = loginItem
        self.appState = appState
        _selectedTab = State(initialValue: initialTab)
    }

    public var body: some View {
        TabView(selection: $selectedTab) {
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(0)
            calendarsTab
                .tabItem { Label("Calendars", systemImage: "calendar") }
                .tag(1)
            vaultRoutingTab
                .tabItem { Label("Vault & Routing", systemImage: "folder") }
                .tag(2)
            transcriptionTab
                .tabItem { Label("Transcription & AI", systemImage: "waveform.and.magnifyingglass") }
                .tag(3)
            automationTab
                .tabItem { Label("Automation", systemImage: "sparkles") }
                .tag(4)
            PermissionsView(appState: appState)
                .tabItem { Label("Permissions", systemImage: "hand.raised") }
                .tag(5)
        }
        .frame(width: 740, height: 500)
        .foregroundStyle(SedaTheme.textPrimary)
        .onAppear {
            let providerKey = SecretKey.llmAPIKey(appState.config.llm.provider)
            credentials = [
                .elevenLabsAPIKey: appState.loadSecret(.elevenLabsAPIKey),
                providerKey: appState.loadSecret(providerKey),
                .googleClientSecret: appState.loadSecret(.googleClientSecret),
            ]
            if let loginItem {
                launchAtLogin = loginItem.status == .enabled
            }
        }
        .onDisappear {
            appState.restoreAccessoryPolicyIfNoWindows()
        }
    }

    private var generalTab: some View {
        Form {
            Picker("Appearance", selection: $appState.config.appearance) {
                ForEach(AppearanceMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: appState.config.appearance) { _, _ in appState.saveConfig() }

            TextField("Your Display Name (Channel 0 / Mic)", text: $appState.config.userDisplayName)
                .onChange(of: appState.config.userDisplayName) { _, _ in appState.saveConfig() }

            Picker("When a calendar meeting's call starts", selection: $appState.config.scheduledMeetingStart) {
                ForEach(ScheduledMeetingStart.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .onChange(of: appState.config.scheduledMeetingStart) { _, _ in appState.saveConfig() }
            .help(
                "Ask me: a notification with Start recording and Don't record. Start recording: record without asking.")

            Toggle("Show 1-click prompt for ad-hoc calls", isOn: $appState.config.promptAdHocCalls)
                .onChange(of: appState.config.promptAdHocCalls) { _, _ in appState.saveConfig() }

            if let loginItem {
                Toggle("Launch Seda at login", isOn: Self.loginBinding($launchAtLogin, service: loginItem))
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // Loading the service status on appearance must never register or unregister a login item.
    static func loginBinding(_ enabled: Binding<Bool>, service: any LoginItemService) -> Binding<Bool> {
        Binding(
            get: { enabled.wrappedValue },
            set: { requested in
                guard requested != enabled.wrappedValue else { return }
                do {
                    try requested ? service.register() : service.unregister()
                    enabled.wrappedValue = requested
                } catch {
                    enabled.wrappedValue = service.status == .enabled
                }
            })
    }

    private var calendarsTab: some View {
        Form {
            Section("Google OAuth Desktop Credentials (BYO)") {
                TextField("Client ID", text: $appState.config.googleClientId)
                    .onChange(of: appState.config.googleClientId) { _, _ in appState.saveConfig() }

                SecureField("Client Secret", text: secretBinding($credentials, for: .googleClientSecret))

                Text(
                    "Set Google Cloud OAuth consent screen to \"In production\" to avoid 7-day Testing token expiration."
                )
                .font(.caption)
                .foregroundStyle(SedaTheme.textSecondary)
            }

            Section("Connected Google Accounts") {
                if appState.config.googleAccounts.isEmpty {
                    Text("No accounts connected.")
                        .foregroundStyle(SedaTheme.textSecondary)
                } else {
                    ForEach(appState.config.googleAccounts) { account in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(account.email)
                                if account.needsReauth {
                                    Text("Re-auth needed (refresh token expired)")
                                        .font(.caption)
                                        .foregroundStyle(SedaTheme.amberText)
                                }
                            }
                            Spacer()
                            Button("Disconnect", role: .destructive, action: disconnectAction(account))
                                .controlSize(.small)
                        }
                    }
                }

                Button("+ Connect Google Account", action: appState.connectGoogleAccount)
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        appState.config.googleClientId.isEmpty || (credentials[.googleClientSecret] ?? "").isEmpty)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private var vaultRoutingTab: some View {
        Form {
            Section("Default Vault Folder") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Output folder")
                            .fontWeight(.medium)
                        Spacer()
                        Button("Reveal", action: revealFolderAction())
                            .controlSize(.small)
                            .disabled(appState.config.defaultOutputFolder.isEmpty)

                        Button("Choose…", action: folderAction(\.defaultOutputFolder))
                            .controlSize(.small)
                    }

                    TextField("Output folder path", text: $appState.config.defaultOutputFolder, axis: .vertical)
                        .labelsHidden()
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1...3)
                        .textFieldStyle(.roundedBorder)
                        .help(appState.config.defaultOutputFolder)
                        .onChange(of: appState.config.defaultOutputFolder) { _, _ in appState.saveConfig() }
                }

                Picker("Audio Retention", selection: audioRetentionBinding) {
                    Text("Store .m4a next to transcript (Default)").tag(0)
                    Text("Store .m4a in App Support (30 days)").tag(1)
                    Text("Delete .m4a after transcription").tag(2)
                }

                TextField(
                    "Post-export shell hook (optional)",
                    text: commandBinding(\.postExportHookCommand)
                )
                .help("Receives SEDA_MARKDOWN_PATH, SEDA_AUDIO_PATH, SEDA_MEETING_ID, SEDA_CALENDAR, SEDA_TITLE.")
            }

            Section("Calendar / Title Routing Rules") {
                ForEach(appState.config.routingRules) { rule in
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(rule.name).fontWeight(.medium)
                                if let acc = rule.accountEmail, !acc.isEmpty {
                                    Text(acc)
                                        .font(.caption)
                                        .foregroundStyle(SedaTheme.textSecondary)
                                }
                            }
                            Text(abbreviateHome(rule.outputFolder))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(SedaTheme.textSecondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button(role: .destructive, action: removeRuleAction(rule.id)) {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                        GridRow {
                            TextField("", text: $draft.name, prompt: Text("Rule name (e.g. OVOU)"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                            TextField("", text: $draft.account, prompt: Text("Account email (optional)"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            TextField("", text: $draft.regex, prompt: Text("Title regex (optional)"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                            HStack(spacing: 6) {
                                TextField("", text: $draft.folder, prompt: Text("Target folder"))
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                Button("Choose…", action: Self.chooseRuleFolder($draft))
                                    .controlSize(.small)
                            }
                        }
                    }

                    HStack {
                        Spacer()
                        Button("Add Rule", action: addRuleAction($draft))
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(!draft.canAdd)
                    }
                }
                .padding(.top, 4)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private var transcriptionTab: some View {
        Form {
            Section("Speech-to-Text (ElevenLabs Scribe v2)") {
                SecureField("ElevenLabs API Key", text: secretBinding($credentials, for: .elevenLabsAPIKey))
                TextField("Model ID", text: $appState.config.stt.modelId)
                    .onChange(of: appState.config.stt.modelId) { _, _ in appState.saveConfig() }
            }

            Section("Speaker Attribution & Optional Summary LLM") {
                Picker("Provider", selection: $appState.config.llm.provider) {
                    Text("Anthropic").tag(LLMProviderKind.anthropic)
                    Text("OpenAI-compatible").tag(LLMProviderKind.openAI)
                    Text("Gemini").tag(LLMProviderKind.gemini)
                }
                .onChange(of: appState.config.llm.provider) { previous, kind in
                    credentials[.llmAPIKey(previous)] = nil
                    credentials[.llmAPIKey(kind)] = appState.loadSecret(.llmAPIKey(kind))
                    appState.saveConfig()
                }

                TextField("Model", text: $appState.config.llm.model)
                    .onChange(of: appState.config.llm.model) { _, _ in appState.saveConfig() }

                SecureField(
                    "LLM API Key", text: secretBinding($credentials, for: .llmAPIKey(appState.config.llm.provider)))

                Toggle(
                    "Generate AI summary in Obsidian note by default", isOn: $appState.config.llm.enableSummaryByDefault
                )
                .onChange(of: appState.config.llm.enableSummaryByDefault) { _, _ in appState.saveConfig() }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private var automationTab: some View {
        Form {
            Section("After a meeting ends") {
                Toggle("Send the finished meeting to an AI agent", isOn: $appState.config.automation.enabled)
                    .onChange(of: appState.config.automation.enabled) { _, _ in appState.saveConfig() }

                Picker("Open in", selection: $appState.config.automation.target) {
                    ForEach(MeetingAutomationTarget.allCases, id: \.self) { target in
                        Text(target.displayName).tag(target)
                    }
                }
                .onChange(of: appState.config.automation.target) { _, _ in appState.saveConfig() }

                HStack {
                    TextField(
                        "Working folder", text: $appState.config.automation.workingDirectory,
                        prompt: Text("Folder of the exported note")
                    )
                    .onChange(of: appState.config.automation.workingDirectory) { _, _ in appState.saveConfig() }
                    Button("Choose…", action: folderAction(\.automation.workingDirectory))
                        .controlSize(.small)
                }
            }

            Section("Prompt") {
                TextEditor(text: $appState.config.automation.prompt)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(SedaTheme.textPrimary)
                    .frame(minHeight: 70)
                    .onChange(of: appState.config.automation.prompt) { _, _ in appState.saveConfig() }
                Text(
                    "Placeholders: {{transcript_path}} {{audio_path}} {{title}} {{date}} {{attendees}} {{calendar}} {{meeting_id}}. With none, Seda appends the meeting details."
                )
                .font(.caption)
                .foregroundStyle(SedaTheme.textSecondary)
            }

            Section("Launch command (advanced)") {
                TextField(
                    "Launch command",
                    text: commandBinding(\.automation.launchCommand),
                    prompt: Text(appState.config.automation.target.defaultLaunchCommand)
                )
                .font(.system(size: 12, design: .monospaced))
                Text(
                    appState.config.automation.target.opensTerminal
                        ? "Runs in a new Terminal window so you can answer the agent. {{cwd}} and {{prompt_file}} are filled in."
                        : "Runs in the background and should print the new thread's URL. {{cwd}} and {{prompt_file}} are filled in."
                )
                .font(.caption)
                .foregroundStyle(SedaTheme.textSecondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // Loading a key on appearance or provider change must never write it back.
    // A delayed field edit belongs only to the provider that displayed the field.
    func secretBinding(_ text: Binding<[SecretKey: String]>, for key: SecretKey) -> Binding<String> {
        Binding(
            get: { text.wrappedValue[key] ?? "" },
            set: { [appState] value in
                if case .llmAPIKey(let provider) = key, provider != appState.config.llm.provider { return }
                text.wrappedValue[key] = value
                appState.saveSecret(value, for: key)
            })
    }

    func commandBinding(_ key: WritableKeyPath<SedaConfig, String?>) -> Binding<String> {
        Binding(
            get: { appState.config[keyPath: key] ?? "" },
            set: { value in
                appState.config[keyPath: key] = value.isEmpty ? nil : value
                appState.saveConfig()
            })
    }

    var audioRetentionBinding: Binding<Int> {
        Binding(
            get: {
                switch appState.config.audioRetentionMode {
                case .nextToTranscript: return 0
                case .appSupport: return 1
                case .deleteAfterTranscription: return 2
                }
            },
            set: { idx in
                switch idx {
                case 0: appState.config.audioRetentionMode = .nextToTranscript
                case 1: appState.config.audioRetentionMode = .appSupport(retentionDays: 30)
                case 2: appState.config.audioRetentionMode = .deleteAfterTranscription
                default: return
                }
                appState.saveConfig()
            }
        )
    }

    private func abbreviateHome(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    func disconnectAction(_ account: GoogleAccountConfig) -> @MainActor () -> Void {
        { [appState] in appState.disconnectGoogleAccount(account) }
    }

    func revealFolderAction(
        reveal: @escaping (String?, String) -> Bool = NSWorkspace.shared.selectFile
    ) -> @MainActor () -> Void {
        { [appState] in
            let path = appState.config.defaultOutputFolder
            guard !path.isEmpty else { return }
            _ = reveal(nil, (path as NSString).expandingTildeInPath)
        }
    }

    func folderAction(
        _ key: WritableKeyPath<SedaConfig, String>,
        choose: @escaping @MainActor () -> String? = Self.folderPicker()
    ) -> @MainActor () -> Void {
        { [appState] in
            let original = appState.config[keyPath: key]
            guard let path = choose(), appState.config[keyPath: key] == original else { return }
            appState.config[keyPath: key] = path
            appState.saveConfig()
        }
    }

    static let newFolderPanel: @MainActor () -> any FolderSelectionPanel = { NSOpenPanel() }

    static func folderPicker(
        makePanel: @escaping @MainActor () -> any FolderSelectionPanel = SettingsView.newFolderPanel
    ) -> @MainActor () -> String? {
        {
            var panel = makePanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK else { return nil }
            return panel.url?.path
        }
    }
}
