import AppKit
import Combine
import SwiftUI
import RadioBackend

enum SettingsPane: String, CaseIterable {
  case playback = "Playback", library = "Music source"
  case model = "AI model"

  var symbol: String {
    switch self {
    case .playback: "speaker.wave.2"
    case .library: "music.note.list"
    case .model: "cpu"
    }
  }
}

struct SettingsSwitch: View {
  let title: String
  var detail: String? = nil
  @Binding var isOn: Bool

  var body: some View {
    HStack(alignment:.top,spacing:16) {
      VStack(alignment:.leading,spacing:4) {
        Text(title).font(.body.weight(.medium))
        if let detail {
          Text(detail).font(.callout).foregroundStyle(.secondary)
        }
      }.fixedSize(horizontal:false,vertical:true)
      Spacer(minLength:0)
      Toggle(title,isOn:$isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
    }
  }
}

struct MixPreferenceControls: View {
  @ObservedObject var preferences: MixPreferences
  @Binding var mixPoints: Bool
  @State private var editing = false
  @State private var draft = ""
  @FocusState private var focused: Bool
  @Environment(\.colorScheme) private var scheme
  private var saved: String? { preferences.guidance.nonempty }
  private var accent: Color { RadioPalette(scheme:scheme).accent }

  var body: some View {
    VStack(alignment:.leading,spacing:13) {
      SettingsSwitch(title:"Use analysed mix points",
        detail:mixPoints ? "The DJ can choose where each mix starts and ends." :
          "Tracks usually play through to the final bars.",isOn:$mixPoints)
      Divider()
      SettingsSwitch(title:"Ask for feedback during sets",isOn:$preferences.ask)
      Divider()
      VStack(alignment:.leading,spacing:7) {
        HStack(alignment:.firstTextBaseline) {
          Text("Mix style").font(.body.weight(.medium))
          Spacer(minLength:6)
          if !editing {
            Button(saved == nil ? "Customise…" : "Edit…") {
              draft = preferences.guidance
              editing = true
              focused = true
            }.buttonStyle(.link).foregroundStyle(accent)
          }
        }
        if editing {
          TextField("Your instructions for future sets",text:$draft,axis:.vertical)
            .focused($focused).lineLimit(3...7).textFieldStyle(.plain)
            .onChange(of:draft) { _,value in
              if value.count > MixPreferences.limit { draft = String(value.prefix(MixPreferences.limit)) }
            }
            .padding(9).background(Color.primary.opacity(0.035),in:.rect(cornerRadius:7))
            .overlay(RoundedRectangle(cornerRadius:7).strokeBorder(accent.opacity(focused ? 0.8 : 0.2)))
          HStack {
            if saved != nil {
              Button("Use default") { preferences.edit(""); editing = false }.buttonStyle(.link)
            }
            Spacer(minLength:4)
            Button("Cancel") { editing = false }
            Button("Save") {
              preferences.edit(draft.trimmingCharacters(in:.whitespacesAndNewlines))
              editing = false
            }.buttonStyle(.borderedProminent).disabled(draft.nonempty == nil)
          }.controlSize(.small)
        } else {
          VStack(alignment:.leading,spacing:5) {
            Label(saved == nil ? "DJ default" : "Saved on this Mac",
                  systemImage:saved == nil ? "waveform" : "checkmark.circle.fill")
              .font(.caption.weight(.semibold)).foregroundStyle(accent)
            Text(saved ?? (mixPoints ? "Mix out earlier, vary the length of blends and take musical risks." :
              "Vary the length of blends and take musical risks."))
              .font(.callout).lineSpacing(1).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
          }
          .frame(maxWidth:.infinity,alignment:.leading).padding(11)
          .background(accent.opacity(0.065),in:.rect(cornerRadius:8))
        }
        Text("Mix style applies to all models on this Mac. Chat instructions take priority for this set.")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
      }
    }
  }
}

struct Preferences: View {
  let station: Station
  @State private var libraryStatus = ""
  @State private var readingLibrary = false
  @State private var analysingLibrary = false
  @AppStorage(RadioAppearance.key) private var appearance = RadioAppearance.auto
  @Environment(\.colorScheme) private var scheme
  @ObservedObject var settingsWindow: RadioSettingsWindow
  @State private var p = Provider.openAI
  @State private var model = ""
  @State private var key = ""
  @State private var libraryKey = ""
  @State private var keyStatus = ""
  @State private var demucsStatus = ""
  private var pane: SettingsPane { settingsWindow.pane }
  @State private var route = ""
  @State private var waitingForAirPlay = false
  @State private var outputStatus = RadioOutputStatus.idle
  @State private var playbackRoute: RadioOutputRoute?
  @State private var deviceWatch: RadioDeviceObservation?
  @State private var customModel = false
  @State private var replacingKey = false
  private struct ModelChoice: Equatable {
    let provider: Provider
    let access: DirectorAccess
    let profile: String
    let model: String
  }
  @State private var appliedModel: ModelChoice?
  @AppStorage("descriptionReasoningEffort") private var effort = DescriptionEffort.automatic
  @AppStorage("rememberAPIKeyChoice") private var remember = true
  @State private var confirmAccountSwitch = false
  @State private var mixPoints = false
  @State private var web = false
  @State private var beatport = false
  @State private var clipSeconds = 0
  @State private var reset = false
  @State private var devices: [AudioOutputDevice] = []
  @State private var access = DirectorAccess.apiKey
  @State private var profile = ""
  @State private var profiles: [ChatLogin.Profile] = []
  @State private var consoleConnected = false
  @State private var accountModels: [ChatModel] = []
  @State private var modelStatus = ""
  @State private var accountStatus = ""
  @State private var modelRequest: Task<Void, Never>?
  @State private var authRequest: Task<Void, Never>?
  @AppStorage("chatPlanWelcomeSeen") private var welcomeSeen = false
  @State private var showPlanWelcome = false

  private var isPlan: Bool { p == .openAI && access == .account }
  private var connected: Bool {
    p == .anthropic ? consoleConnected : profiles.contains { $0.id == profile && $0.connected }
  }
  private var hasModelChanges: Bool {
    guard let appliedModel else { return false }
    return !key.isEmpty || appliedModel != ModelChoice(provider: p, access: access,
      profile: isPlan ? profile : "", model: model)
  }
  private var changesAccount: Bool {
    station.changesAccount(provider: p, access: access, profile: profile, key: key)
  }
  private func loadActiveModel() {
    refreshProfiles()
    configure(station.provider, station.access, station.chatID)
    syncAppliedModel()
  }
  private func applyModel() {
    station.applyModel(provider: p, access: access, profile: profile, model: model,
                       key: key, remember: remember)
    syncAppliedModel()
  }
  private func syncAppliedModel() {
    model = station.model
    key = ""
    replacingKey = false
    appliedModel = ModelChoice(provider: station.provider, access: station.access,
      profile: isPlan ? station.chatID : "", model: station.model)
  }
  private func refreshOutputs() {
    let current = AudioDeviceCatalog.outputDevices()
    if devices != current { devices = current }
  }
  private func clearAccountModels() {
    modelRequest?.cancel()
    modelRequest = nil
    accountModels = []
    modelStatus = ""
  }
  private func refreshProfiles() {
    profiles = ChatLogin().profiles()
    consoleConnected = ConsoleLogin.hasProfile
  }
  private func configure(_ provider: Provider, _ mode: DirectorAccess, _ id: String) {
    authRequest?.cancel()
    authRequest = nil
    accountStatus = ""
    clearAccountModels()
    key = ""
    customModel = false
    replacingKey = false
    p = provider
    access = mode
    profile = id
    model = station.savedModel(p, mode, id)
    if isPlan && connected { loadModels() }
  }
  private func loadModels() {
    modelRequest?.cancel()
    modelStatus = "Loading models…"
    modelRequest = Task {
      do {
        let choices: [ChatModel]
        if isPlan {
          choices = try await ChatModel.list(token: ChatLogin().accessToken(profile))
        } else {
          let ids: [String]
          if access == .account {
            ids = try await p.availableModels(key: ConsoleLogin.token(), access: .account)
          } else {
            ids = try await station.availableModels(p, enteredKey: key)
          }
          choices = ids.map { ChatModel(id: $0, name: $0) }
        }
        try Task.checkCancellation()
        accountModels = choices
        if isPlan && model.isEmpty {
          model = choices.first?.id ?? ""
        }
        modelStatus = isPlan ? "" : "\(choices.count) account models loaded."
      } catch {
        guard !Task.isCancelled else { return }
        modelStatus = error.localizedDescription
      }
      modelRequest = nil
    }
  }
  private func authorize(disconnect: Bool = false) {
    clearAccountModels()
    if disconnect { station.didDisconnect(p, profile: profile) }
    accountStatus = disconnect ? "Disconnecting…" : "Complete sign-in in your browser."
    authRequest = Task {
      do {
        var message = ""
        if p == .openAI {
          if disconnect {
            let revoked = try await ChatLogin().signOut(profile)
            message =
              revoked
              ? "Disconnected."
              : "Disconnected on this Mac. Check app access in ChatGPT Settings to confirm revocation."
          } else {
            let result = try await ChatLogin().signIn(existing: profile.nonempty)
            try Task.checkCancellation()
            profile = result.id
            if !welcomeSeen {
              welcomeSeen = true
              showPlanWelcome = true
            }
          }
        } else if disconnect {
          try await ConsoleLogin.signOut()
        } else {
          try await ConsoleLogin.signIn()
        }
        try Task.checkCancellation()
        refreshProfiles()
        accountStatus = message
        if isPlan && connected {
          model = station.savedModel(p, access, profile)
          loadModels()
        }
      } catch {
        guard !Task.isCancelled else { return }
        refreshProfiles()
        accountStatus = error.localizedDescription
      }
      authRequest = nil
    }
  }
  @ViewBuilder private var accountControls: some View {
    if p == .openAI {
      Picker(
        "Account", selection: Binding(get: { profile }, set: { configure(p, access, $0) })
      ) {
        Text("New account").tag("")
        ForEach(profiles) { Text($0.label).tag($0.id) }
      }
      HStack {
        Text("ChatGPT plan limits apply.")
        Link("Manage usage", destination: ChatLogin.usageURL)
      }.font(.caption)
    } else {
      Text("Uses your Claude Console workspace. Model requests are billed to that workspace.").font(
        .caption)
      if ConsoleLogin.executable == nil {
        Text("Install Anthropic’s command-line tool to enable sign-in.")
        Text("brew install anthropics/tap/ant").font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
      }
    }
    HStack {
      if authRequest != nil {
        ProgressView().controlSize(.small)
        Button("Cancel") {
          authRequest?.cancel()
          authRequest = nil
          accountStatus = ""
          refreshProfiles()
        }
      } else {
        Button(
          isPlan ? (connected ? "Reconnect…" : "Continue with ChatGPT") : (connected ? "Reconnect…" : "Connect Claude Console…")
        ) { authorize() }
        .disabled(p == .anthropic && ConsoleLogin.executable == nil)
        if connected { Button("Disconnect") { authorize(disconnect: true) } }
      }
    }
    if !accountStatus.isEmpty { Text(accountStatus).font(.caption).textSelection(.enabled) }
  }
  @ViewBuilder private var modelControls: some View {
    let presets = p.presets.map { ChatModel(id: $0, name: $0) }
    HStack(spacing: 8) {
      if customModel {
        TextField("Model ID", text: $model).textFieldStyle(.roundedBorder)
        Button("Use list") { customModel = false }
      } else {
        LabeledContent("Model") {
          RadioModelPicker(options: isPlan ? accountModels : accountModels + presets,
                           selection: $model, loading: modelRequest != nil)
            .frame(minWidth: 140, maxWidth: .infinity).frame(height: 25)
        }
        Menu {
          Button(accountModels.isEmpty ? "Load account models" : "Refresh account models") { loadModels() }
            .disabled(modelRequest != nil || (access == .account && !connected))
          if !isPlan { Button("Enter model ID…") { customModel = true } }
        } label: {
          Image(systemName: "ellipsis.circle").font(.system(size: 16))
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          .accessibilityLabel("Model options").help("Model options")
      }
    }
    if !modelStatus.isEmpty { Text(modelStatus).font(.caption).foregroundStyle(.secondary) }
  }

  @ViewBuilder private var keyControls: some View {
    let configured = station.hasKey(p)
    if configured && !replacingKey {
      HStack {
        Label("API key configured", systemImage: "checkmark.circle")
          .foregroundStyle(.secondary)
        Spacer()
        Button("Replace…") { replacingKey = true }
      }
    } else {
      HStack {
        SecureField(configured ? "New API key" : "API key", text: $key)
          .textFieldStyle(.roundedBorder).onChange(of: key) { _, _ in clearAccountModels() }
        if configured {
          Button("Cancel") {
            key = ""
            clearAccountModels()
            replacingKey = false
          }
        }
      }
      Toggle("Save key in Keychain", isOn: $remember)
      if p == .openAI {
        Link("Create an API key", destination: URL(string: "https://platform.openai.com/api-keys")!)
          .font(.callout)
      }
    }
  }

  private var palette: RadioPalette { RadioPalette(scheme: scheme) }

  private func settingsSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).font(.system(size: 14, weight: .semibold)).padding(.leading,2).accessibilityAddTraits(.isHeader)
      VStack(alignment: .leading, spacing: 12) { content() }
        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
        .background(palette.inset,in:.rect(cornerRadius:12))
        .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(palette.edge,lineWidth:0.7))
    }
  }

  private var outputName: String {
    playbackRoute?.device.name ?? "No output available"
  }

  private func openSound() -> Bool {
    guard let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") else { return false }
    return NSWorkspace.shared.open(url)
  }

  private var macUsesAirPlay: Bool {
    devices.contains { $0.isAirPlay && $0.isSystemDefault }
  }

  private var outputDescription: String {
    if waitingForAirPlay { return "Choose your speaker under Output in Mac Sound." }
    if !route.isEmpty && macUsesAirPlay && playbackRoute?.device.isAirPlay == false {
      return "Mac Sound is using AirPlay. Choose Follow Mac output to use it here."
    }
    if route.isEmpty && macUsesAirPlay && playbackRoute?.device.isBuiltIn == true {
      return "AirPlay did not start. Select AirPlay again to retry."
    }
    let usingBuiltInFallback = playbackRoute.map { !$0.pinnedUID.isEmpty && $0.pinnedUID != route } ?? false
    switch outputStatus {
    case .active:
      if usingBuiltInFallback { return "Playing through the built-in output while the preferred output is unavailable." }
      if !route.isEmpty && playbackRoute?.pinnedUID == "" && playbackRoute?.device.id != route {
        return "Playing through Mac Sound while the selected output is unavailable."
      }
      return "Audio is rendering"
    case .waitingForPlayback: return "Waiting for playback…"
    case .connecting: return "Connecting…"
    case .failed(let reason): return reason
    case .idle:
      if playbackRoute == nil { return "Connect a speaker or choose an available output." }
      if usingBuiltInFallback { return "The preferred output is unavailable. Playback will use the built-in output." }
      if !route.isEmpty && playbackRoute?.pinnedUID == "" && playbackRoute?.device.id != route {
        return "The selected output is unavailable. Playback will use the Mac output."
      }
      return route.isEmpty ? "Following Mac Sound" : "Selected for this station"
    }
  }

  private var playbackPane: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 12) {
        Image(systemName: playbackRoute?.device.isAirPlay == true ? "airplayaudio" : "hifispeaker.fill")
          .font(.system(size: 19, weight: .medium)).foregroundStyle(palette.accent)
          .frame(width: 40, height: 40).background(palette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        VStack(alignment: .leading, spacing: 4) {
          Text(outputName).font(.system(size: 16, weight: .semibold)).lineLimit(2)
          Text(outputDescription).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        Spacer(minLength: 0)
      }.padding(12)
        .background(palette.inset, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.edge, lineWidth: 0.7))
      HStack(spacing: 12) {
        Text("Output").fixedSize()
        Spacer(minLength: 0)
        Menu {
          Button("Follow Mac output") { station.setOutputDevice("") }
          Button { station.chooseAirPlay(openSound: openSound) } label: {
            Label(macUsesAirPlay ? "AirPlay" : "AirPlay via Mac Sound…", systemImage: "airplayaudio")
          }
          Divider()
          ForEach(devices.filter { !$0.isAirPlay }) { device in
            Button(device.name) { station.setOutputDevice(device.id) }
          }
        } label: {
          Text(route.isEmpty ? "Follow Mac output" : devices.first { $0.id == route }?.name ?? "Unavailable device")
        }.frame(maxWidth: 240, alignment: .trailing).accessibilityLabel("Playback output")
      }
      HStack(spacing: 8) {
        Text(waitingForAirPlay ? "Waiting for AirPlay…" : "AirPlay speakers")
        Spacer(minLength: 0)
        if waitingForAirPlay {
          Button("Cancel") { station.cancelAirPlaySelection() }
        } else {
          Button("Open Mac Sound…") {
            if macUsesAirPlay {
              _ = openSound()
            } else {
              station.chooseAirPlay(openSound: openSound)
            }
          }
        }
      }
      Button {
        station.readOutputDetails { details in
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(details, forType: .string)
        }
      } label: { Label("Copy output details", systemImage: "doc.on.doc") }
      .buttonStyle(.plain).font(.callout.weight(.medium)).foregroundStyle(palette.accent)
      settingsSection("Transitions") {
        MixPreferenceControls(preferences:station.mixPreferences,
          mixPoints:Binding(get:{mixPoints},set:{station.mixPoints = $0}))
          .onReceive(station.$mixPoints.removeDuplicates()) { mixPoints = $0 }
      }
    }
  }

  private func locationRow(_ label: String, _ location: URL?, action: @escaping () -> Void) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 3) {
        Text(label)
        Text(location?.path(percentEncoded: false) ?? "Choose a location").font(.caption)
          .foregroundStyle(.secondary).lineLimit(3).truncationMode(.middle)
          .help(location?.path(percentEncoded: false) ?? "").textSelection(.enabled)
      }
      Spacer()
      Button("Choose…", action: action).accessibilityLabel("Choose " + label)
    }
  }

  @ViewBuilder private var libraryPane: some View {
    VStack(alignment: .leading, spacing: 20) {
      HStack {
        Image(systemName: "music.note.list").foregroundStyle(palette.accent)
        Text("Source")
        Spacer()
        Menu(station.usingFolder ? "Audio folder" : "rekordbox library") {
          Button("Use rekordbox library") { station.useRekordbox() }
          Button("Open an audio folder…") { station.chooseSource(folder: true) }
        }.fixedSize()
      }
      HStack(spacing: 12) {
        if readingLibrary { ProgressView().controlSize(.small) }
        Text(libraryStatus).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        Button(action: station.resyncLibrary) {
          Label(station.usingFolder ? "Rescan folder" : "Re-sync rekordbox",
                systemImage: "arrow.triangle.2.circlepath")
        }
        .labelStyle(.titleAndIcon)
        .accessibilityIdentifier("resync-library")
        .fixedSize()
        .disabled(readingLibrary || analysingLibrary ||
                  (station.usingFolder ? station.musicFolderLocation : station.databaseLocation) == nil)
        .help(analysingLibrary ? "Wait for library analysis to finish." :
          "Reload the selected source without interrupting playback or changing the queue.")
      }
      PassageScanControl(scan:station.passageScan)
      StemStorageView(defaults:station.defaults,allowance:station.stemAllowance)
      Divider()
      if station.usingFolder {
        locationRow("Audio folder", station.musicFolderLocation) { station.chooseSource(folder: true) }
      } else {
        locationRow(LibraryReader.sourceLabel, station.databaseLocation) { station.chooseSource(folder: false) }
        if station.databaseLocation?.pathExtension.lowercased() == "xml" {
          Text("Export changes to the same XML file, then click Re-sync rekordbox. Use Choose… for a different file.")
            .font(.caption).foregroundStyle(.secondary)
        } else {
          HStack {
            SecureField("rekordbox database key", text: $libraryKey)
            Button("Save in Keychain") { saveLibraryKey(libraryKey) }.disabled(libraryKey.isEmpty)
            Button("Forget") { saveLibraryKey("") }
          }
          Text(keyStatus.isEmpty ? "Only a direct connection needs a key. You can also choose a rekordbox XML export or an audio folder." : keyStatus)
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          locationRow("Synced audio files", station.cloudLocation) { station.chooseSource(folder: true, cloud: true) }
          Text("If rekordbox stores music in cloud storage, choose the folder that syncs the audio files to this Mac.")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      Divider()
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text("Demucs").font(.body.weight(.medium))
          Spacer()
          if station.defaults.url(forKey: "demucsRuntime") != nil {
            Button("Use default") { updateDemucs(nil) }
          }
          Button("Choose installation…") {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.message = "Select a trusted Demucs installation. DJ Harness will run its Python interpreter to separate tracks."
            panel.prompt = "Use installation"
            if panel.runModal() == .OK, let url = panel.url { updateDemucs(url) }
          }
        }
        Text(demucsStatus).font(.caption).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
      }.onAppear { demucsStatus = separationSummary }
    }
  }

  private var separationSummary: String {
    guard StemSeparationService.radioUsesDemucs else {
      return "Optional. Choose a Demucs-MLX installation to let the DJ create stems locally. Existing stems can play without it."
    }
    return "Local stem separation available · " + (ProcessInfo.processInfo.environment["DJ_HARNESS_DEMUCS"]
      ?? station.defaults.url(forKey: "demucsRuntime")?.path ?? "Default installation")
  }

  private func updateDemucs(_ url: URL?) {
    do {
      try station.selectDemucs(url)
      demucsStatus = separationSummary
    } catch { demucsStatus = error.localizedDescription }
  }

  private func saveLibraryKey(_ value: String) {
    do {
      try KeyStore.setDatabaseKey(value)
      libraryKey = ""
      keyStatus = value.isEmpty ? "Key removed from Keychain." : "Key saved in Keychain on this Mac."
      station.refresh()
    } catch {
      keyStatus = "Keychain could not update the database key."
    }
  }

  private var trackSelection: some View {
    VStack(alignment: .leading, spacing: 12) {
      let efforts = DescriptionEffort.choices(provider: station.provider, model: station.model)
      if efforts.count > 1 {
        Picker("Reasoning effort", selection: Binding(
          get: { efforts.contains(effort) ? effort : .automatic }, set: { effort = $0 }
        )) {
          ForEach(efforts, id: \.self) { Text($0.title).tag($0) }
        }.help("Applies to chat and automatic requests. Higher effort can use more time and tokens.")
      }
      SettingsSwitch(title:"Allow web search", isOn: Binding(
        get: { web },
        set: { station.setDiscovery(web: $0, beatport: station.beatportDiscovery) }
      ))
      if web {
        SettingsSwitch(title:"Suggest Beatport links for missing tracks", isOn: Binding(
          get: { beatport },
          set: { station.setDiscovery(web: station.web, beatport: $0) }
        )).padding(.leading, 18)
      }
      if station.canSendClips {
        Picker("Music clips per turn", selection: Binding(
          get: { clipSeconds }, set: station.setPlaybackClipSeconds
        )) {
          Text("Off").tag(0)
          Text("Up to 12 seconds").tag(12)
          Text("Up to 30 seconds").tag(30)
        }
        Text("Recordings and mix auditions share this limit for each message, refill or research visit. Only requested excerpts go to OpenAI.")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
    }
    .onReceive(station.$web.removeDuplicates()) { web = $0 }
    .onReceive(station.$beatportDiscovery.removeDuplicates()) { beatport = $0 }
    .onReceive(station.$playbackClipSeconds.removeDuplicates()) { clipSeconds = $0 }
  }

  private var modelPane: some View {
    VStack(alignment: .leading, spacing: 15) {
      Picker("Provider", selection: Binding(get: { p }, set: { configure($0, station.savedAccess($0), station.chatID) })) {
        ForEach(Provider.allCases, id: \.self) { Text($0.rawValue) }
      }
      Picker("Access", selection: Binding(get: { access }, set: { configure(p, $0, station.chatID) })) {
        Text("API key").tag(DirectorAccess.apiKey)
        Text(p == .openAI ? "ChatGPT plan" : "Claude Console").tag(DirectorAccess.account)
      }.pickerStyle(.segmented)
      if access == .account { accountControls }
      else { keyControls }
      if !isPlan || connected {
        Divider()
        modelControls
      }
      VStack(alignment: .leading, spacing: 6) {
        if access == .apiKey {
          HStack {
            Text("\(p.rawValue) bills each request to this account.")
            if p == .openAI {
              Link("Billing", destination: URL(string: "https://platform.openai.com/settings/organization/billing/overview")!)
                .foregroundStyle(palette.accent)
            }
          }
        }
        Text("The provider receives requests, notes and track details.")
        if AudioComparison.canSendClips(p, model.trimmingCharacters(in: .whitespacesAndNewlines), access) {
          Text("Audio stays on this Mac unless you allow music clips below.")
        } else if isPlan {
          Text("The ChatGPT plan does not accept music clips.")
        }
      }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if !hasModelChanges {
        settingsSection("Spending") {
          DJBudgetSettings(spending:station.spending,settings:station.analysisSettings,change:station.setDJPolicy)
        }
        settingsSection("DJ tools") { trackSelection }
      }
    }
  }

  private var generalPane: some View {
    VStack(alignment: .leading, spacing: 20) {
      settingsSection("Appearance") {
        Picker("Theme", selection: $appearance) {
          ForEach(RadioAppearance.allCases, id: \.self) { Text($0.rawValue) }
        }.pickerStyle(.segmented).onChange(of: appearance) { _, choice in choice.apply() }
      }
      settingsSection("Chat and history") {
        HStack {
          Text("Clear the chat and queue. Keep play history and DJ activity.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          Spacer()
          Button("New chat…") { RadioWindows.confirmNewChat(station) }.fixedSize()
        }
        Divider()
        HStack {
          Text("Erase the chat, queue, play history and DJ activity. Stop recording and remote listening.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          Spacer()
          Button("Reset station…") { reset = true }.fixedSize()
        }
      }
    }
  }

  var body: some View {
    HSplitView {
      VStack(alignment: .leading, spacing: 18) {
        HStack(spacing: 8) {
          RadioMark().frame(width: 30, height: 30)
          Text(RadioIdentity.title).font(.system(size: 17, weight: .semibold, design: .rounded))
        }.padding(.leading, 13).padding(.top, 20)
        List(selection: Binding<SettingsPane?>(get: { pane }, set: { if let choice = $0 { settingsWindow.pane = choice } })) {
          ForEach(SettingsPane.allCases, id: \.self) { item in
            Label {
              HStack(spacing: 4) {
                Text(item.rawValue).font(.system(size: 13, weight: pane == item ? .semibold : .regular))
                if item == .model && hasModelChanges {
                  Circle().fill(palette.accent).frame(width: 6, height: 6).help("Unapplied model changes")
                }
              }
            } icon: { Image(systemName: item.symbol).foregroundStyle(pane == item ? palette.accent : .secondary) }
            .tag(item).padding(.vertical, 4)
          }
        }.listStyle(.sidebar).scrollContentBackground(.hidden).accessibilityLabel("Settings categories")
      }.padding(.horizontal, 4)
        .frame(minWidth: 155, idealWidth: 164, maxWidth: 186, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.deck)
      VStack(spacing: 0) {
        ScrollView {
          VStack(alignment: .leading, spacing: 19) {
            Text(pane.rawValue).font(.system(size: 23, weight: .semibold)).tracking(-0.5)
              .accessibilityAddTraits(.isHeader)
            switch pane {
            case .playback: playbackPane; generalPane
            case .library: libraryPane
            case .model: if appliedModel != nil { modelPane }
            }
          }.frame(maxWidth: 610, alignment: .leading)
            .padding(.horizontal, 22).padding(.vertical, 22)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }.id(pane).frame(maxWidth: .infinity, maxHeight: .infinity)
        if pane == .model && hasModelChanges {
          Divider()
          HStack {
            Text("Model changes").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Revert") { loadActiveModel() }.keyboardShortcut(.cancelAction)
            Button("Apply") {
              if changesAccount && station.analysisModel != nil { confirmAccountSwitch = true }
              else { applyModel() }
            }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
              .disabled(authRequest != nil || modelRequest != nil || (access == .account && (!connected || (isPlan && model.isEmpty))))
          }.padding(.horizontal, 18).padding(.vertical, 10)
        }
      }.frame(minWidth: 345, maxWidth: .infinity, maxHeight: .infinity)
        .background(scheme == .dark ? Color(red: 0.105, green: 0.118, blue: 0.134) : Color(red: 0.978, green: 0.981, blue: 0.985))
    }
      .frame(minWidth: RadioSettingsWindow.minimum.width, idealWidth: 710, maxWidth: .infinity,
             minHeight: RadioSettingsWindow.minimum.height, idealHeight: 480, maxHeight: .infinity)
      .onReceive(station.$audio.map(\.routeStatus).removeDuplicates()) { outputStatus = $0 }
      .onReceive(station.$audio.map(\.playbackRoute).removeDuplicates()) { playbackRoute = $0 }
      .onReceive(station.$device.removeDuplicates()) { route = $0 }
      .onReceive(station.$waitingForAirPlay.removeDuplicates()) { waitingForAirPlay = $0 }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
        if station.waitingForAirPlay { station.checkAirPlaySelection() }
      }
      .onReceive(station.$libraryStatus.removeDuplicates()) { libraryStatus = $0 }
      .onReceive(station.$indexing.removeDuplicates()) { readingLibrary = $0 }
      .onReceive(station.$connectionProgress.map { $0 != nil }.removeDuplicates()) { analysingLibrary = $0 }
      .tint(RadioPalette(scheme: scheme).accent)
      .onAppear {
        refreshOutputs()
        deviceWatch = RadioDeviceObservation(queue: .main) { _ in refreshOutputs() }
      }
      .onChange(of: pane, initial: true) { _, selected in
        if selected == .model && appliedModel == nil { loadActiveModel() }
      }
      .alert("Stop analysis and change accounts?", isPresented: $confirmAccountSwitch) {
        Button("Cancel", role: .cancel) {}
        Button("Stop and apply") { applyModel() }
      } message: {
        Text("Analysis is running on your current account. Completed work will be kept.")
      }
      .onDisappear {
        deviceWatch = nil
        authRequest?.cancel()
        clearAccountModels()
      }
      .alert("Your ChatGPT plan is connected", isPresented: $showPlanWelcome) {
        Button("Got it") {}
      } message: {
        Text(
          "Choose a model and click Apply to use this plan for music selection. You can review usage and set limits in ChatGPT Settings."
        )
      }
      .confirmationDialog(
        "Erase the chat, DJ plan, queue, play history, set timelines and activity? This also stops recording and remote listening. Exported PDFs, library notes and pairings stay.", isPresented: $reset
      ) {
        Button("Clear station", role: .destructive) { station.resetSession() }
      }
  }
}

private struct DJBudgetSettings: View {
  @ObservedObject var spending: DJSpending
  let settings: AnalysisSettings
  let change: (DJSpending.Policy) -> Void
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if spending.priced {
        HStack {
          Text("DJ budget").font(.body.weight(.medium))
          Spacer(minLength:4)
          Picker("DJ budget", selection: Binding(get: { spending.policy }, set: change)) {
            ForEach(DJSpending.Policy.allCases, id: \.self) { policy in
              Text(policy == .manual ? "By request" : policy.label).tag(policy)
            }
          }.labelsHidden().frame(maxWidth:166)
        }
      } else {
        SettingsSwitch(title:"Local playback only",isOn:Binding(get:{spending.policy == .local},
          set:{change($0 ? .local : .discovery)}))
      }
      if spending.policy == .local {
        Text("Play by title, artist or genre. DJ chat and research are off.").foregroundStyle(.secondary)
      } else if spending.metered, let limit = spending.policy.limit {
        ProgressView(value:min(limit,spending.spent),total:limit).controlSize(.small)
          .accessibilityLabel("Estimated spending over the last hour")
        Text(spending.status).monospacedDigit()
        if let renewal = spending.renewal { Text(renewal) }
        Text("Chat, track choices and research share this budget. Each charge drops off after an hour. Local playback continues if funds run low.")
          .foregroundStyle(.secondary)
        Text("Estimated cost. Provider charges may differ.").font(.caption).foregroundStyle(.secondary)
      } else {
        Text(spending.priced ? "No hourly budget. Approve background research in chat." :
          "No pricing is available for this model or account. Approve background research in chat.")
          .foregroundStyle(.secondary)
        Divider()
        DJLimits(settings:settings)
      }
    }.font(.callout).fixedSize(horizontal: false, vertical: true)
  }
}

private struct DJLimits: View {
  @ObservedObject var settings: AnalysisSettings
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Requests per message")
        Spacer()
        TextField("12", text: $settings.requests)
          .multilineTextAlignment(.trailing).frame(width: 64)
          .onSubmit { normalize() }
          .onDisappear { normalize() }
      }
      Text("Set the maximum model calls for each message you send (2–200). Queue refills use up to 8 calls each.")
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
  }
  private func normalize() {
    settings.requests = String(min(200, max(2, Int(settings.requests) ?? 12)))
  }
}

private struct PassageScanControl: View {
  @ObservedObject var scan: PassageScan
  var body: some View {
    HStack {
      VStack(alignment:.leading,spacing:4) {
        Text("Index musical passages")
        Text(scan.status).font(.caption).foregroundStyle(.secondary)
        if scan.readyTracks > 0 {
          Text("\(scan.readyTracks) tracks with searchable stems").font(.caption).foregroundStyle(.secondary)
            .help("The DJ can search prepared parts by instrument, tempo and key. Levels are measured on this Mac when requested.")
        }
      }
      Spacer()
      Toggle("Index musical passages",isOn:$scan.enabled).labelsHidden().toggleStyle(.switch)
        .help("Analyse local audio in the background. Switching off pauses analysis and keeps saved results.")
    }
  }
}
