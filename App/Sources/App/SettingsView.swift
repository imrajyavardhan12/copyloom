import AppKit
import LoginItemFeature
import SwiftUI

struct SettingsView: View {
  enum Tab: Hashable {
    case general, ignoredApps, history, permissions
  }

  @Bindable var model: AppModel
  @State private var tab: Tab
  @State private var newBundleID = ""
  @State private var showingAppPicker = false
  /// The switch's own position. It follows the model, and is set back to
  /// macOS's answer after every click, so a change that fails springs back:
  /// a Binding computed from the model alone can't, since the model hasn't
  /// changed. Synced when the General tab appears, so building the Settings
  /// scene never reads the login item.
  @State private var opensAtLoginSwitch = false

  init(model: AppModel, tab: Tab = .general) {
    self.model = model
    _tab = State(initialValue: tab)
  }

  var body: some View {
    TabView(selection: $tab) {
      generalTab
        .tabItem { Label("General", systemImage: "gearshape") }
        .tag(Tab.general)
      ignoredAppsTab
        .tabItem { Label("Ignored Apps", systemImage: "eye.slash") }
        .tag(Tab.ignoredApps)
      historyTab
        .tabItem { Label("History", systemImage: "clock") }
        .tag(Tab.history)
      permissionsTab
        .tabItem { Label("Permissions", systemImage: "lock.shield") }
        .tag(Tab.permissions)
    }
    .frame(width: 520, height: 420)
  }

  // MARK: - General

  private var openAtLogin: OpenAtLoginModel { model.openAtLogin }

  private var openAtLoginDetail: String {
    switch openAtLogin.state {
    case .on:
      "Copyloom starts in the menu bar when you log in. It is also listed in System Settings → General → Login Items."
    case .needsApproval:
      "Copyloom isn’t allowed to open at login. Allow it in System Settings → General → Login Items."
    case .off: "Copyloom starts only when you open it."
    case .unavailable:
      "Only the installed copy opens at login. A Debug build would start beside it, and both would claim the same shortcuts."
    }
  }

  private var openAtLoginFailure: String? {
    switch openAtLogin.failure {
    case .couldNotTurnOn:
      "macOS didn’t add the login item. Try again, or check System Settings → General → Login Items."
    case .couldNotTurnOff:
      "macOS didn’t remove the login item. Try again, or switch it off in System Settings → General → Login Items."
    case nil: nil
    }
  }

  private var generalTab: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 6) {
        Text("Startup")
          .font(.headline)
        Toggle("Open Copyloom at login", isOn: $opensAtLoginSwitch)
          .disabled(openAtLogin.state == .unavailable)
          .onChange(of: opensAtLoginSwitch) { _, wanted in
            guard wanted != openAtLogin.opensAtLogin else { return }
            openAtLogin.setOpensAtLogin(wanted)
            opensAtLoginSwitch = openAtLogin.opensAtLogin
            // Only the user can allow it, in System Settings.
            if wanted, openAtLogin.state == .needsApproval {
              SystemLoginItem.openLoginItemsSettings()
            }
          }
          .onChange(of: openAtLogin.opensAtLogin, initial: true) { _, now in
            opensAtLoginSwitch = now
          }
        Text(openAtLoginDetail)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        if openAtLogin.state == .needsApproval {
          Button("Open Login Items Settings") {
            SystemLoginItem.openLoginItemsSettings()
          }
          .buttonStyle(.link)
        }
        if let failure = openAtLoginFailure {
          Label(failure, systemImage: "exclamationmark.triangle.fill")
            .font(.callout)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      Spacer()
    }
    .padding(20)
    .frame(maxWidth: .infinity, alignment: .leading)
    .onAppear {
      openAtLogin.refresh()
    }
    // The user may change it in System Settings and come back.
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      openAtLogin.refresh()
    }
  }

  // MARK: - Ignored apps

  private var ignoredAppsTab: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Copies from these applications are never saved, indexed, or logged.")
        .font(.callout)
        .foregroundStyle(.secondary)

      List {
        ForEach(model.ignoredBundleIdentifiers, id: \.self) { bundleID in
          IgnoredAppRow(bundleID: bundleID) {
            model.removeIgnoredBundleID(bundleID)
          }
          .listRowSeparator(.hidden)
        }
        .onDelete { indexSet in
          for index in indexSet {
            model.removeIgnoredBundleID(model.ignoredBundleIdentifiers[index])
          }
        }
      }
      .listStyle(.inset)
      .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))

      HStack {
        TextField("Bundle identifier, such as com.example.app", text: $newBundleID)
          .textFieldStyle(.roundedBorder)
          .onSubmit(addManual)
        Button("Add") {
          addManual()
        }
        .disabled(manualCandidate.isEmpty)
        .keyboardShortcut(.defaultAction)
      }

      HStack {
        Button("Add from Running Apps…") {
          showingAppPicker = true
        }
        Spacer()
        Button("Reset to Defaults") {
          model.resetIgnoredToDefaults()
        }
      }
      .buttonStyle(.link)

      if let lastEvent = model.lastEventText {
        Text(lastEvent)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }
    }
    .padding(20)
    .sheet(isPresented: $showingAppPicker) {
      RunningAppsPicker(model: model)
    }
  }

  private var manualCandidate: String {
    newBundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  private func addManual() {
    guard !manualCandidate.isEmpty else { return }
    model.addIgnoredBundleID(manualCandidate)
    newBundleID = ""
  }

  // MARK: - History

  private var historyTab: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 6) {
        Text("History Retention")
          .font(.headline)
        Stepper(
          "Keep history \(model.retentionDays) days",
          value: Binding(
            get: { model.retentionDays },
            set: { model.updateRetentionDays($0) }
          ),
          in: 1...365
        )
        Text(
          "Pinned and favorite clips are never auto-deleted. Counts from when each clip was last copied."
        )
        .font(.callout)
        .foregroundStyle(.secondary)
      }

      Divider()

      VStack(alignment: .leading, spacing: 6) {
        Text("\(model.clipCount) clips stored locally")
          .font(.headline)
        Button("Delete Expired History Now") {
          model.deleteExpiredNow()
        }
        if let lastEvent = model.lastEventText {
          Text(lastEvent)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      Spacer()
    }
    .padding(20)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  // MARK: - Permissions

  private var permissionSymbol: String {
    switch model.postEventAccess {
    case .granted: "checkmark.circle.fill"
    case .grantedSinceLaunch: "arrow.clockwise.circle.fill"
    case .notGranted: "exclamationmark.triangle.fill"
    }
  }

  private var permissionTitle: String {
    switch model.postEventAccess {
    case .granted: "Automatic Paste Enabled"
    case .grantedSinceLaunch: "Reopen Copyloom to Finish"
    case .notGranted: "Automatic Paste Needs Permission"
    }
  }

  private var permissionDetail: String {
    switch model.postEventAccess {
    case .granted: "Enter pastes into the previous app. ⌘Enter always copies only."
    case .grantedSinceLaunch:
      "Accessibility is on. macOS applies it when Copyloom next starts: quit and reopen it. Copy works until then."
    case .notGranted: "Copy works now. Grant Accessibility so Enter can paste."
    }
  }

  private var permissionsTab: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Image(systemName: permissionSymbol)
          .foregroundStyle(model.automaticPasteEnabled ? .green : .orange)
          .font(.title2)
        VStack(alignment: .leading) {
          Text(permissionTitle)
            .font(.headline)
          Text(permissionDetail)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      }

      HStack {
        Button("Refresh Status") {
          model.refreshPermissionStatus()
        }
        Button("Open Accessibility Settings") {
          model.openAccessibilitySettings()
        }
        Button("Enable Automatic Paste…") {
          model.requestAutomaticPastePermission()
        }
        .disabled(model.postEventAccess != .notGranted)
      }
      .buttonStyle(.link)

      Divider()

      VStack(alignment: .leading, spacing: 6) {
        Text("Running App Identity")
          .font(.headline)
        Text(
          "Ad-hoc development builds change identity on every rebuild. The Accessibility entry must match this exact binary."
        )
        .font(.callout)
        .foregroundStyle(.secondary)
        Text(model.runningAppPath)
          .font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
          .lineLimit(3)
        Button("Reveal Running App in Finder") {
          model.revealRunningAppInFinder()
        }
        .buttonStyle(.link)
      }

      Spacer()
    }
    .padding(20)
    .frame(maxWidth: .infinity, alignment: .leading)
    .onAppear {
      model.refreshPermissionStatus()
    }
    // The user switches Accessibility in System Settings and comes back.
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      model.refreshPermissionStatus()
    }
  }
}

/// An ignored application: its real icon and name when it is installed, and
/// the bundle identifier (what is actually stored) as the quiet second line.
private struct IgnoredAppRow: View {
  let bundleID: String
  let remove: () -> Void

  private var location: URL? {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
  }

  private var name: String {
    guard let location else { return bundleID }
    return FileManager.default.displayName(atPath: location.path)
      .replacingOccurrences(of: ".app", with: "")
  }

  var body: some View {
    HStack(spacing: 10) {
      Group {
        if let icon = AppIconCache.icon(forBundleIdentifier: bundleID) {
          Image(nsImage: icon)
            .resizable()
        } else {
          Image(systemName: "app.dashed")
            .resizable()
            .scaledToFit()
            .padding(4)
            .foregroundStyle(.tertiary)
        }
      }
      .frame(width: 24, height: 24)
      .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 1) {
        Text(name)
          .font(.system(size: 13))
        if name != bundleID {
          Text(bundleID)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        }
      }
      Spacer()
      Button(action: remove) {
        Image(systemName: "xmark")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(.secondary)
          .frame(width: 22, height: 22)
          .contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .help("Stop ignoring \(name)")
      .accessibilityLabel("Remove \(name)")
    }
    .padding(.vertical, 2)
  }
}

private struct RunningAppsPicker: View {
  @Bindable var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @State private var candidates: [AppModel.RunningAppCandidate] = []
  @State private var query = ""

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("Add Ignored Application")
          .font(.headline)
        Spacer()
        Button("Done") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)
      }
      .padding()

      TextField("Filter running apps", text: $query)
        .textFieldStyle(.roundedBorder)
        .padding(.horizontal)

      List(filtered) { candidate in
        HStack {
          VStack(alignment: .leading) {
            Text(candidate.displayName)
            Text(candidate.bundleIdentifier)
              .font(.system(.caption, design: .monospaced))
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
          }
          Spacer()
          Button("Ignore") {
            model.addIgnoredBundleID(candidate.bundleIdentifier)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
      }
    }
    .frame(width: 480, height: 400)
    .onAppear {
      candidates = model.runningAppCandidates()
    }
  }

  private var filtered: [AppModel.RunningAppCandidate] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else { return candidates }
    return candidates.filter {
      $0.displayName.lowercased().contains(trimmed)
        || $0.bundleIdentifier.lowercased().contains(trimmed)
    }
  }
}
