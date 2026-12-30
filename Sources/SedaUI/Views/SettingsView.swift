import AppKit
import SedaCore
import ServiceManagement
import SwiftUI

public struct SettingsView: View {
    @Bindable var appState: AppState

    @State private var selectedTab: Int
    @State private var elevenLabsKey: String = ""
    @State private var llmKey: String = ""
    @State private var googleClientSecret: String = ""
    @State private var launchAtLogin: Bool = false

    @State private var newRuleName: String = ""
    @State private var newRuleAccount: String = ""
    @State private var newRuleRegex: String = ""
    @State private var newRuleFolder: String = ""

    public init(appState: AppState, initialTab: Int = 0) {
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
            elevenLabsKey = appState.loadSecret(.elevenLabsAPIKey)
            llmKey = appState.loadSecret(.llmAPIKey(appState.config.llm.provider))
            googleClientSecret = appState.loadSecret(.googleClientSecret)
            if isBundledApp {
                launchAtLogin = SMAppService.mainApp.status == .enabled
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

            if isBundledApp {
                Toggle("Launch Seda at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        try? enabled ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
                    }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private var calendarsTab: some View {
        Form {
            Section("Google OAuth Desktop Credentials (BYO)") {
                TextField("Client ID", text: $appState.config.googleClientId)
                    .onChange(of: appState.config.googleClientId) { _, _ in appState.saveConfig() }

                SecureField("Client Secret", text: $googleClientSecret)
                    .onChange(of: googleClientSecret) { _, val in
                        appState.saveSecret(val, for: .googleClientSecret)
                    }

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
                            Button("Disconnect", role: .destructive) {
                                appState.disconnectGoogleAccount(account)
                            }
                            .controlSize(.small)
                        }
                    }
                }

                Button("+ Connect Google Account") {
                    appState.connectGoogleAccount()
                }
                .buttonStyle(.borderedProminent)
                .disabled(appState.config.googleClientId.isEmpty || googleClientSecret.isEmpty)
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
                        Button("Reveal") {
                            let expanded = (appState.config.defaultOutputFolder as NSString).expandingTildeInPath
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: expanded)
                        }
                        .controlSize(.small)
                        .disabled(appState.config.defaultOutputFolder.isEmpty)

                        Button("Choose…") {
                            if let path = pickFolder() {
                                appState.config.defaultOutputFolder = path
                                appState.saveConfig()
                            }
                        }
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
                    text: Binding(
                        get: { appState.config.postExportHookCommand ?? "" },
                        set: {
                            appState.config.postExportHookCommand = $0.isEmpty ? nil : $0
                            appState.saveConfig()
                        }
                    )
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
                        Button(role: .destructive) {
                            appState.config.routingRules.removeAll { $0.id == rule.id }
                            appState.saveConfig()
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                        GridRow {
                            TextField("", text: $newRuleName, prompt: Text("Rule name (e.g. OVOU)"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                            TextField("", text: $newRuleAccount, prompt: Text("Account email (optional)"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            TextField("", text: $newRuleRegex, prompt: Text("Title regex (optional)"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                            HStack(spacing: 6) {
                                TextField("", text: $newRuleFolder, prompt: Text("Target folder"))
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                Button("Choose…") {
                                    if let path = pickFolder() {
                                        newRuleFolder = path
                                    }
                                }
                                .controlSize(.small)
                            }
                        }
                    }

                    HStack {
                        Spacer()
                        Button("Add Rule") {
                            guard !newRuleName.isEmpty, !newRuleFolder.isEmpty else { return }
                            appState.config.routingRules.append(
                                RoutingRule(
                                    name: newRuleName,
                                    accountEmail: newRuleAccount.isEmpty ? nil : newRuleAccount,
                                    titleRegex: newRuleRegex.isEmpty ? nil : newRuleRegex,
                                    outputFolder: newRuleFolder
                                )
                            )
                            newRuleName = ""
                            newRuleAccount = ""
                            newRuleRegex = ""
                            newRuleFolder = ""
                            appState.saveConfig()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(newRuleName.isEmpty || newRuleFolder.isEmpty)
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
                SecureField("ElevenLabs API Key", text: $elevenLabsKey)
                    .onChange(of: elevenLabsKey) { _, val in
                        appState.saveSecret(val, for: .elevenLabsAPIKey)
                    }
                TextField("Model ID", text: $appState.config.stt.modelId)
                    .onChange(of: appState.config.stt.modelId) { _, _ in appState.saveConfig() }
            }

            Section("Speaker Attribution & Optional Summary LLM") {
                Picker("Provider", selection: $appState.config.llm.provider) {
                    Text("Anthropic").tag(LLMProviderKind.anthropic)
                    Text("OpenAI-compatible").tag(LLMProviderKind.openAI)
                    Text("Gemini").tag(LLMProviderKind.gemini)
                }
                .onChange(of: appState.config.llm.provider) { _, kind in
                    llmKey = appState.loadSecret(.llmAPIKey(kind))
                    appState.saveConfig()
                }

                TextField("Model", text: $appState.config.llm.model)
                    .onChange(of: appState.config.llm.model) { _, _ in appState.saveConfig() }

                SecureField("LLM API Key", text: $llmKey)
                    .onChange(of: llmKey) { _, val in
                        appState.saveSecret(val, for: .llmAPIKey(appState.config.llm.provider))
                    }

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
                    Button("Choose…") {
                        if let path = pickFolder() {
                            appState.config.automation.workingDirectory = path
                            appState.saveConfig()
                        }
                    }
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
                    text: Binding(
                        get: { appState.config.automation.launchCommand ?? "" },
                        set: {
                            appState.config.automation.launchCommand = $0.isEmpty ? nil : $0
                            appState.saveConfig()
                        }
                    ), prompt: Text(appState.config.automation.target.defaultLaunchCommand)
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

    private var audioRetentionBinding: Binding<Int> {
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
                default: appState.config.audioRetentionMode = .deleteAfterTranscription
                }
                appState.saveConfig()
            }
        )
    }

    private var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    private func abbreviateHome(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func pickFolder() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}
