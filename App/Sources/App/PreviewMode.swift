#if DEBUG
  import AppKit
  import ClipArchive
  import ClipDomain
  import ClipStore
  import ClipboardCapture
  import LibraryFeature
  import QuickPasteFeature
  import SwiftUI

  /// Developer-only visual preview (`COPYLOOM_PREVIEW=1`).
  ///
  /// Runs the app against a separate database seeded with synthetic clips,
  /// renders the main surfaces to PNG in-process (no Screen Recording
  /// permission, no real history on screen), and quits. It never touches the
  /// real database, never starts clipboard capture, and does not exist in
  /// release builds.
  ///
  ///     COPYLOOM_PREVIEW=1 CopyloomDebug.app/Contents/MacOS/CopyloomDebug
  ///
  /// PNGs land in the sandbox container's temporary directory; the path is
  /// printed to stderr.
  @MainActor
  enum PreviewMode {
    static var isEnabled: Bool {
      ["1", "live", "measure"].contains(ProcessInfo.processInfo.environment["COPYLOOM_PREVIEW"])
    }

    /// `COPYLOOM_PREVIEW=measure` times Quick Paste against the Library
    /// (ADR 0009 trial) through their real windows on synthetic data, then
    /// quits. Registers no global shortcuts and never pastes.
    static var isMeasuring: Bool {
      ProcessInfo.processInfo.environment["COPYLOOM_PREVIEW"] == "measure"
    }

    /// `COPYLOOM_PREVIEW=live` seeds the synthetic store and keeps running, so the real windows
    /// (⌃⌘V, ⌃⌘L) can be inspected on fake data. `COPYLOOM_APPEARANCE=light|dark` pins the theme
    /// without touching system settings.
    static var isLive: Bool {
      ProcessInfo.processInfo.environment["COPYLOOM_PREVIEW"] == "live"
    }

    static func applyAppearanceOverride() {
      switch ProcessInfo.processInfo.environment["COPYLOOM_APPEARANCE"] {
      case "light": NSApp.appearance = NSAppearance(named: .aqua)
      case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
      default: break
      }
    }

    private static var failedHostChecks = 0
    static let dataDirectoryName = "Copyloom-Preview"

    static func launch(
      model: AppModel,
      repository: any ClipRepository,
      libraryModel: LibraryModel
    ) {
      Task { @MainActor in
        do {
          if try await repository.count() == 0 {
            try await PreviewFixtures.seed(into: repository)
          }
          applyAppearanceOverride()
          if isMeasuring {
            await PreviewMeasure.run(model: model, repository: repository, library: libraryModel)
            NSApp.terminate(nil)
            return
          }
          if isLive {
            log("preview live: ready")
            return
          }
          // Give the background OCR queue a moment to index seeded images.
          try? await Task.sleep(for: .seconds(8))
          let output = FileManager.default.temporaryDirectory
          log("preview output: \(output.path)")
          if let archive = await exportCheck(libraryModel: libraryModel, into: output) {
            await importCheck(archive: archive, into: output)
          }
          for scheme in ["light", "dark"] {
            await PreviewSnapshots.renderAll(
              scheme: scheme, model: model, repository: repository,
              libraryModel: libraryModel, into: output)
          }
          guard failedHostChecks == 0 else {
            log("preview host checks failed")
            exit(1)
          }
          log("preview done")
        } catch {
          log("preview failed")
          exit(1)
        }
        NSApp.terminate(nil)
      }
    }

    /// Runs a real export through the app's own `LibraryModel` (so through the
    /// production wiring and privacy gate), then verifies the result and
    /// checks that the planted fake credential never reached the archive.
    @discardableResult
    private static func exportCheck(libraryModel: LibraryModel, into directory: URL) async -> URL? {
      let destination = directory.appending(
        path: "PreviewExport-\(UUID().uuidString)", directoryHint: .isDirectory)
      await libraryModel.exportLibrary(to: destination)
      guard case .finished(let summary, _) = libraryModel.exportState else {
        log("export check FAILED: state \(libraryModel.exportState)")
        return nil
      }
      log(
        "export: clips=\(summary.clips) images=\(summary.attachments) "
          + "skippedSensitive=\(summary.skippedSensitive) "
          + "skippedQuarantined=\(summary.skippedQuarantinedImages) "
          + "skippedMissing=\(summary.skippedMissingAttachments)")
      do {
        let verified = try ArchiveVerifier().verify(at: destination)
        var read = 0
        try ArchiveReader(archive: verified).forEachClip { _, result in
          _ = try result.get()
          read += 1
        }
        let marker = Data(PreviewFixtures.plantedCredential.utf8)
        var leaked = false
        for path in try FileManager.default.subpathsOfDirectory(atPath: destination.path) {
          let url = destination.appending(path: path)
          guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
          else { continue }
          if try Data(contentsOf: url).range(of: marker) != nil { leaked = true }
        }
        log(
          "export verified: records=\(read) unlisted=\(verified.unlistedFiles.count) credentialInArchive=\(leaked)"
        )
      } catch {
        log("export check FAILED: verification threw \(error)")
        libraryModel.dismissExportResult()
        return nil
      }
      libraryModel.dismissExportResult()
      return destination
    }

    /// Imports the export into a throwaway database through the production
    /// import wiring (text gate, Vision image gate, merge rules), twice to
    /// show the second run adds nothing, then offers it a hostile archive
    /// carrying the planted fake credential, which the gate must refuse.
    private static func importCheck(archive: URL, into directory: URL) async {
      let scratch = directory.appending(
        path: "PreviewImport-\(UUID().uuidString)", directoryHint: .isDirectory)
      do {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let database = try AppDatabase.open(at: scratch.appending(path: "copyloom.sqlite"))
        defer {
          try? database.close()
          try? FileManager.default.removeItem(at: scratch)
        }
        let actions = LibraryImportWiring.actions(
          database: database, textGate: TextOutputGate(),
          imageGate: ImageAcceptanceGate(
            preflight: VisionImagePreflight(), configuration: CaptureConfiguration()),
          retentionDays: { 30 })
        let model = LibraryModel(
          repository: database.repository, libraryImportPlanner: actions.plan,
          libraryImporter: actions.apply)

        func run(_ folder: URL, label: String) async -> LibraryImportSummary? {
          await model.prepareImport(from: folder)
          guard case .confirming = model.importState else {
            log("import check \(label): plan FAILED, state \(model.importState)")
            model.dismissImportResult()
            return nil
          }
          await model.confirmImport()
          defer { model.dismissImportResult() }
          guard case .finished(let summary, _) = model.importState else {
            log("import check \(label): FAILED, state \(model.importState)")
            return nil
          }
          return summary
        }

        if let first = await run(archive, label: "first") {
          log(
            "import first: added=\(first.clipsAdded) present=\(first.clipsAlreadyPresent) "
              + "images=\(first.imagesQueuedForOCR) rejected=\(first.rejectedTotal) "
              + "collections=\(first.collectionsAdded) queries=\(first.queriesAdded) "
              + "retentionAtRisk=\(first.retentionAtRisk)")
        }
        if let second = await run(archive, label: "second") {
          log(
            "import second: added=\(second.clipsAdded) present=\(second.clipsAlreadyPresent) "
              + "(idempotent=\(second.clipsAdded == 0))")
        }

        let hostile = scratch.appending(path: "Hostile", directoryHint: .isDirectory)
        let writer = try ArchiveWriter(destination: hostile)
        try writer.addClip(
          ClipRecord(
            uuid: UUID(), kind: .text, createdAt: .now, lastSeenAt: .now, lastUsedAt: nil,
            copyCount: 1, useCount: 0, isPinned: false, isFavorite: false,
            representations: [
              RepresentationRecord(
                uti: ArchiveFormat.textUTI, text: PreviewFixtures.plantedCredential)
            ], sources: [], tags: []))
        try writer.finish(
          library: .empty,
          createdBy: ArchiveManifest.CreatedBy(app: "Copyloom", appVersion: "0", schemaVersion: 0))
        if let hostileResult = await run(hostile, label: "hostile") {
          let stored = try await database.repository.recent(limit: 200)
            .contains { $0.text.contains(PreviewFixtures.plantedCredential) }
          log(
            "import hostile: added=\(hostileResult.clipsAdded) refused=\(hostileResult.rejectedByPrivacy) "
              + "credentialStored=\(stored)")
        }
      } catch {
        log("import check FAILED: \(error)")
      }
    }

    static func check(_ name: String, passed: Bool) {
      log("preview check \(name): passed=\(passed)")
      if !passed { failedHostChecks += 1 }
    }

    static func log(_ message: String) {
      FileHandle.standardError.write(Data((message + "\n").utf8))
    }
  }

  @MainActor
  enum PreviewSnapshots {
    static func renderAll(
      scheme: String,
      model: AppModel,
      repository: any ClipRepository,
      libraryModel: LibraryModel,
      into directory: URL
    ) async {
      let appearance = NSAppearance(named: scheme == "dark" ? .darkAqua : .aqua)
      await renderBrandAssets(scheme: scheme, appearance: appearance, into: directory)
      libraryModel.setInspectorPresented(true)
      defer { libraryModel.setInspectorPresented(false) }

      // Library, list density, first text clip selected.
      await libraryModel.select(section: .history)
      await libraryModel.refreshCollections()
      libraryModel.setDensity(.list)
      if let first = libraryModel.items.first(where: { $0.kind == .text }) {
        libraryModel.select(id: first.id)
      }
      // As the clipboard surface (ADR 0009 trial): list with a paste target,
      // cards in the copy-only state.
      libraryModel.pasteTargetName = "TextEdit"
      await render(
        LibraryView(model: libraryModel).environment(model.pasteQueue),
        size: CGSize(width: 1100, height: 700),
        name: "library-list-\(scheme)", appearance: appearance, in: directory)

      // Library, cards density.
      libraryModel.pasteTargetName = nil
      libraryModel.setDensity(.cards)
      await render(
        LibraryView(model: libraryModel), size: CGSize(width: 1100, height: 700),
        name: "library-cards-\(scheme)", appearance: appearance, in: directory)
      libraryModel.setDensity(.list)

      // JSON clip with the transform preview open.
      await libraryModel.select(section: .code)
      if let json = libraryModel.items.first(where: { $0.text.hasPrefix("{") }) {
        libraryModel.select(id: json.id)
        libraryModel.previewTransform(id: "json.pretty")
      }
      await render(
        LibraryView(model: libraryModel), size: CGSize(width: 1100, height: 700),
        name: "library-transform-\(scheme)", appearance: appearance, in: directory)
      libraryModel.dismissTransformPreview()

      // Image clip.
      await libraryModel.select(section: .images)
      if let image = libraryModel.items.first { libraryModel.select(id: image.id) }
      await render(
        LibraryView(model: libraryModel), size: CGSize(width: 1100, height: 700),
        name: "library-image-\(scheme)", appearance: appearance, in: directory)
      if let image = libraryModel.selectedClip {
        await renderOCRStates(
          sourceImage: image, repository: repository, scheme: scheme,
          appearance: appearance, into: directory)
      }

      // Colors section.
      await libraryModel.select(section: .colors)
      if let color = libraryModel.items.first { libraryModel.select(id: color.id) }
      await render(
        LibraryView(model: libraryModel), size: CGSize(width: 1100, height: 700),
        name: "library-colors-\(scheme)", appearance: appearance, in: directory)
      await renderColorStates(scheme: scheme, appearance: appearance, into: directory)

      // Empty state.
      await libraryModel.select(section: .favorites)
      for clip in libraryModel.items { await libraryModel.toggleFavorite(id: clip.id) }
      await render(
        LibraryView(model: libraryModel), size: CGSize(width: 1100, height: 700),
        name: "library-empty-\(scheme)", appearance: appearance, in: directory)
      await libraryModel.select(section: .history)

      // Quick Paste.
      let quickPaste = QuickPasteModel(repository: repository, delivery: PreviewDelivery())
      await quickPaste.loadRecent()
      await render(
        QuickPasteView(model: quickPaste).background(PreviewGlassStandIn()),
        size: CGSize(width: 680, height: 460),
        name: "quickpaste-\(scheme)", appearance: appearance, paintsBackground: false,
        in: directory)

      // Quick Paste with two clips in the Paste Queue (render-only queue: its
      // delivery never touches the real pasteboard).
      let previewQueue = PasteQueueModel(repository: repository, delivery: PreviewQueueDelivery())
      let queuedPaste = QuickPasteModel(
        repository: repository, delivery: PreviewDelivery(), pasteQueue: previewQueue)
      await queuedPaste.loadRecent()
      queuedPaste.addSelectedToQueue()
      queuedPaste.moveSelection(by: 1)
      queuedPaste.addSelectedToQueue()
      await render(
        QuickPasteView(model: queuedPaste).background(PreviewGlassStandIn()),
        size: CGSize(width: 680, height: 460),
        name: "quickpaste-queue-\(scheme)", appearance: appearance, paintsBackground: false,
        in: directory)

      // Settings.
      await render(
        SettingsView(model: model, tab: .ignoredApps), size: CGSize(width: 520, height: 520),
        name: "settings-\(scheme)", appearance: appearance, in: directory)
      await render(
        SettingsView(model: model), size: CGSize(width: 520, height: 520),
        name: "settings-general-\(scheme)", appearance: appearance, in: directory)
    }

    /// Inspect the compiled bundle, not generator output: a missing catalog or
    /// non-template menu asset must fail preview rather than ship a blank mark.
    private static func renderBrandAssets(
      scheme: String, appearance: NSAppearance?, into directory: URL
    ) async {
      guard let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
        let appIcon = NSImage(contentsOf: iconURL),
        let menuMark = NSImage(named: "MenuBarMark"), menuMark.isTemplate,
        menuMark.size == NSSize(width: 18, height: 18)
      else {
        PreviewMode.check("brand-assets-\(scheme)", passed: false)
        return
      }
      PreviewMode.check("brand-assets-\(scheme)", passed: true)
      let view = VStack(alignment: .leading, spacing: 24) {
        Text("Copyloom").font(.title2.weight(.semibold))
        HStack(alignment: .bottom, spacing: 28) {
          ForEach([128, 64, 32, 16], id: \.self) { size in
            VStack(spacing: 10) {
              Image(nsImage: appIcon)
                .resizable()
                .frame(width: CGFloat(size), height: CGFloat(size))
              Text("\(size) pt").font(.caption).foregroundStyle(.secondary)
            }
          }
        }
        HStack(spacing: 12) {
          Image(nsImage: menuMark).renderingMode(.template)
            .foregroundStyle(.primary)
            .frame(width: 18, height: 18)
          Text("Menu bar · 18 pt").font(.callout)
        }
        Text("Paper weave · ink blue, paper white and soft mint")
          .font(.caption).foregroundStyle(.secondary)
      }
      .padding(32)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(Color(nsColor: .windowBackgroundColor))
      await render(
        view, size: CGSize(width: 640, height: 380), name: "branding-\(scheme)",
        appearance: appearance, in: directory)
    }

    /// Stable OCR presentation states in a throwaway store. The app's real
    /// OCR worker never sees this store, so pending cannot race to indexed
    /// while the snapshot is rendered. No real history or private pixels.
    private static func renderOCRStates(
      sourceImage: ClipSummary, repository: any ClipRepository, scheme: String,
      appearance: NSAppearance?, into directory: URL
    ) async {
      let scratch = directory.appending(path: "PreviewOCR-\(UUID().uuidString)")
      do {
        guard let data = try await repository.attachmentData(for: sourceImage.id),
          let meta = try await repository.attachment(for: sourceImage.id)
        else {
          PreviewMode.check("ocr-fixtures-\(scheme)", passed: false)
          return
        }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let database = try AppDatabase.open(at: scratch.appending(path: "copyloom.sqlite"))
        defer {
          try? database.close()
          try? FileManager.default.removeItem(at: scratch)
        }
        let image = try await database.repository.saveAcceptedImage(
          AcceptedImageClip(
            id: UUID(), data: data, uti: meta.uti, width: meta.width, height: meta.height,
            capturedAt: .now, source: nil))
        let model = LibraryModel(repository: database.repository)
        await model.select(section: .images)
        model.select(id: image.id)
        defer { model.setInspectorPresented(false) }
        for status in [OCRJobStatus.pending, .withheld, .indexed] {
          switch status {
          case .pending: break
          case .withheld:
            try await database.repository.markOCRWithheld(clipID: image.id, at: .now)
          case .indexed:
            try await database.repository.markOCRIndexed(
              clipID: image.id, text: "Synthetic preview image", at: .now)
          }
          model.setInspectorPresented(true)
          await render(
            LibraryView(model: model), size: CGSize(width: 1100, height: 700),
            name: "library-ocr-\(status)-\(scheme)", appearance: appearance,
            afterSnapshot: {
              guard status == .pending else { return }
              let initiallyPending = model.selectedOCRStatus == .pending
              model.setInspectorPresented(false)
              model.setInspectorPresented(true)
              do {
                try await database.repository.markOCRWithheld(clipID: image.id, at: .now)
                let completed = await waitUntil { model.selectedOCRStatus == .withheld }
                PreviewMode.check(
                  "ocr-coalesced-reopen-\(scheme)", passed: initiallyPending && completed)
              } catch {
                PreviewMode.check("ocr-coalesced-reopen-\(scheme)", passed: false)
              }
            }, in: directory)
          model.setInspectorPresented(false)
        }
      } catch {
        PreviewMode.check("ocr-fixtures-\(scheme)", passed: false)
      }
    }

    private static func renderColorStates(
      scheme: String, appearance: NSAppearance?, into directory: URL
    ) async {
      let scratch = directory.appending(path: "PreviewColors-\(UUID().uuidString)")
      do {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let database = try AppDatabase.open(at: scratch.appending(path: "copyloom.sqlite"))
        defer {
          try? database.close()
          try? FileManager.default.removeItem(at: scratch)
        }
        let fixtures = [
          ("rgb", "rgb(255, 99, 71)"), ("hsl", "hsl(262, 83%, 58%)"),
          ("hex", "#3B82F6"), ("rgba", "rgba(0, 128, 255, 0.5)"),
          ("hsla", "hsla(150, 60%, 45%, 0.5)"), ("alphahex", "#1234"),
        ]
        var ids: [String: UUID] = [:]
        for (index, fixture) in fixtures.enumerated() {
          guard TextOutputGate().kind(for: fixture.1) == .color else {
            PreviewMode.check("color-fixtures-\(scheme)", passed: false)
            return
          }
          let clip = try await database.repository.saveAcceptedText(
            AcceptedTextClip(
              id: UUID(), kind: .color, text: fixture.1,
              capturedAt: Date().addingTimeInterval(-Double(index)), source: nil))
          ids[fixture.0] = clip.id
        }
        let model = LibraryModel(repository: database.repository)
        await model.select(section: .colors)
        model.setInspectorPresented(true)
        defer { model.setInspectorPresented(false) }
        for name in ["rgb", "hsl"] {
          model.select(id: ids[name])
          await render(
            LibraryView(model: model), size: CGSize(width: 1100, height: 700),
            name: "library-color-\(name)-\(scheme)", appearance: appearance, in: directory)
        }
        model.setDensity(.cards)
        await render(
          LibraryView(model: model), size: CGSize(width: 1100, height: 700),
          name: "library-color-cards-\(scheme)", appearance: appearance, in: directory)
        PreviewMode.log("preview accessibility library-color-cards-\(scheme): ownerCheck=pending")
        let quickPaste = QuickPasteModel(
          repository: database.repository, delivery: PreviewDelivery())
        await render(
          QuickPasteView(model: quickPaste).background(PreviewGlassStandIn()),
          size: CGSize(width: 680, height: 460),
          name: "quickpaste-colors-\(scheme)", appearance: appearance,
          paintsBackground: false, in: directory)
      } catch {
        PreviewMode.check("color-fixtures-\(scheme)", passed: false)
      }
    }

    private static func waitUntil(_ condition: () -> Bool) async -> Bool {
      let deadline = ContinuousClock.now.advanced(by: .seconds(10))
      while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(20))
      }
      return condition()
    }

    private static func render<Content: View>(
      _ view: Content,
      size: CGSize,
      name: String,
      appearance: NSAppearance?,
      paintsBackground: Bool = true,
      afterSnapshot: (@MainActor () async -> Void)? = nil,
      in directory: URL
    ) async {
      let framed = view.frame(width: size.width, height: size.height)
        .environment(\.usesGlassSurface, false)
      let host = NSHostingView(
        rootView: framed.background(
          paintsBackground ? Color(nsColor: .windowBackgroundColor) : Color.clear))
      host.frame = CGRect(origin: .zero, size: size)
      let window = NSWindow(
        contentRect: host.frame, styleMask: [.titled, .fullSizeContentView],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      defer {
        window.contentView = nil
        window.close()
      }
      window.appearance = appearance
      window.contentView = host
      window.titlebarAppearsTransparent = true
      window.setFrameOrigin(CGPoint(x: -20_000, y: -20_000))
      window.orderFrontRegardless()
      // Let `.task` loaders, thumbnails and layout settle.
      try? await Task.sleep(for: .milliseconds(900))
      host.layoutSubtreeIfNeeded()
      guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
        PreviewMode.check("snapshot-\(name)", passed: false)
        return
      }
      host.cacheDisplay(in: host.bounds, to: rep)
      guard let png = rep.representation(using: .png, properties: [:]) else {
        PreviewMode.check("snapshot-\(name)", passed: false)
        return
      }
      let url = directory.appending(path: "\(name).png")
      do {
        try png.write(to: url)
        PreviewMode.log("wrote \(url.lastPathComponent)")
      } catch {
        PreviewMode.check("snapshot-\(name)", passed: false)
      }
      await afterSnapshot?()
    }
  }

  /// Offscreen snapshots cannot sample what is behind a window, so the real glass never renders
  /// here. This stands in with a wallpaper-like gradient under a material, only to show how the
  /// content reads on a translucent surface. The live look is checked in the running app.
  private struct PreviewGlassStandIn: View {
    var body: some View {
      ZStack {
        LinearGradient(
          colors: [.blue.opacity(0.55), .purple.opacity(0.45), .orange.opacity(0.4)],
          startPoint: .topLeading, endPoint: .bottomTrailing)
        Rectangle().fill(.regularMaterial)
      }
      .clipShape(RoundedRectangle(cornerRadius: QuickPasteView.cornerRadius, style: .continuous))
    }
  }

  @MainActor
  private final class PreviewDelivery: ClipDelivering {
    func deliver(_ clip: ClipSummary, mode: ClipDeliveryMode) async throws {}
  }

  private final class PreviewQueueDelivery: PasteQueueDelivering {
    func deliverQueued(_ clip: ClipSummary) async throws -> PasteQueueDeliveryResult {
      .refused(.copyloomFrontmost)
    }
  }

  /// Synthetic, obviously fake library content. Nothing here is real data.
  enum PreviewFixtures {
    private struct App {
      let bundleID: String
      let name: String
      var source: ClipSource {
        ClipSource(bundleIdentifier: bundleID, applicationName: name, provenance: .declared)
      }
    }

    private static let safari = App(bundleID: "com.apple.Safari", name: "Safari")
    private static let xcode = App(bundleID: "com.apple.dt.Xcode", name: "Xcode")
    private static let notes = App(bundleID: "com.apple.Notes", name: "Notes")
    private static let terminal = App(bundleID: "com.apple.Terminal", name: "Terminal")
    private static let figma = App(bundleID: "com.figma.Desktop", name: "Figma")
    private static let slack = App(bundleID: "com.tinyspeck.slackmacgap", name: "Slack")
    private static let finder = App(bundleID: "com.apple.finder", name: "Finder")

    /// An obviously fake credential stored directly (bypassing capture) so the
    /// export check can prove the gate re-screens stored text.
    static let plantedCredential = "DATABASE_PASSWORD=correct-horse-battery-staple"

    @MainActor
    static func seed(into repository: any ClipRepository) async throws {
      let now = Date()
      func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

      struct Seed {
        let kind: ClipKind
        let text: String
        let app: App
        let minutesAgo: Double
        var pinned = false
        var favorite = false
        var tags: [String] = []
        var collection: String?
      }

      let seeds: [Seed] = [
        Seed(
          kind: .text,
          text:
            "Reminder: review the Q4 roadmap draft before Thursday's sync with design, and flag anything that depends on the new onboarding flow.",
          app: notes, minutesAgo: 4, favorite: true, tags: ["work"], collection: "Project Atlas"),
        Seed(
          kind: .link,
          text: "https://developer.apple.com/documentation/swiftui/navigationsplitview",
          app: safari, minutesAgo: 11, pinned: true, tags: ["reference"],
          collection: "Reading list"),
        Seed(
          kind: .code,
          text:
            #"{"user":{"id":4821,"name":"Ada Lovelace","roles":["admin","editor"]},"active":true,"plan":"team","seats":12}"#,
          app: xcode, minutesAgo: 19, tags: ["work"], collection: "Project Atlas"),
        Seed(
          kind: .color, text: "#3B82F6", app: figma, minutesAgo: 27, favorite: true,
          tags: ["design"], collection: "Project Atlas"),
        Seed(
          kind: .code,
          text: """
            func greeting(for name: String) -> String {
              let trimmed = name.trimmingCharacters(in: .whitespaces)
              return trimmed.isEmpty ? "Hello!" : "Hello, \\(trimmed)!"
            }
            """, app: xcode, minutesAgo: 41, tags: ["work"]),
        Seed(
          kind: .link, text: "https://www.figma.com/file/abc123/Atlas-Design-System",
          app: figma, minutesAgo: 55, tags: ["design"], collection: "Project Atlas"),
        Seed(
          kind: .text, text: "221B Baker Street, London NW1 6XE", app: safari, minutesAgo: 73),
        Seed(
          kind: .code, text: "git log --oneline --graph --decorate -20", app: terminal,
          minutesAgo: 96, pinned: true),
        Seed(kind: .color, text: "rgb(255, 99, 71)", app: figma, minutesAgo: 130, tags: ["design"]),
        Seed(
          kind: .file, text: "/Users/demo/Documents/Roadmap-Q4.pdf", app: finder,
          minutesAgo: 160, collection: "Project Atlas"),
        Seed(
          kind: .text,
          text: """
            Standup notes
            - Shipped the export design for review
            - Blocked on API rate limits (waiting on infra)
            - Next: onboarding copy pass with Priya
            """, app: notes, minutesAgo: 190, favorite: true, tags: ["work"]),
        Seed(
          kind: .link, text: "https://swift.org/blog/swift-6-concurrency/", app: safari,
          minutesAgo: 240, tags: ["reference"], collection: "Reading list"),
        Seed(
          kind: .text, text: "Can we move the design review to 3pm? Priya is out until then.",
          app: slack, minutesAgo: 300),
        Seed(kind: .color, text: "hsl(262, 83%, 58%)", app: figma, minutesAgo: 380),
        Seed(
          kind: .code, text: "SELECT id, name FROM clips WHERE is_pinned = 1 ORDER BY id DESC;",
          app: terminal, minutesAgo: 470),
        Seed(
          kind: .text,
          text:
            "The quick brown fox jumps over the lazy dog. Pack my box with five dozen liquor jugs.",
          app: notes, minutesAgo: 600),
        Seed(kind: .text, text: plantedCredential, app: terminal, minutesAgo: 900),
      ]

      var collections: [String: UUID] = [:]
      for name in ["Project Atlas", "Reading list"] {
        collections[name] = try await repository.createCollection(name: name, at: now).id
      }

      for seed in seeds {
        let summary = try await repository.saveAcceptedText(
          AcceptedTextClip(
            id: UUID(), kind: seed.kind, text: seed.text, capturedAt: ago(seed.minutesAgo),
            source: seed.app.source))
        if seed.pinned { try await repository.setPinned(id: summary.id, isPinned: true) }
        if seed.favorite { try await repository.setFavorite(id: summary.id, isFavorite: true) }
        for tag in seed.tags { try await repository.tagClip(id: summary.id, tag: tag) }
        if let name = seed.collection, let collectionID = collections[name] {
          try await repository.addToCollection(
            collectionID: collectionID, clipID: summary.id, at: now)
        }
      }

      let images: [(String, String, NSColor, NSColor, Double)] = [
        ("Q4 Roadmap", "Atlas milestones and owners", .systemIndigo, .systemTeal, 33),
        ("Onboarding Flow", "Welcome screen v3", .systemOrange, .systemPink, 210),
        ("Revenue Dashboard", "Weekly active teams", .systemGreen, .systemBlue, 420),
      ]
      for (title, subtitle, start, end, minutes) in images {
        guard
          let data = makeImage(
            title: title, subtitle: subtitle, from: start, to: end,
            size: CGSize(width: 960, height: 600))
        else { continue }
        let summary = try await repository.saveAcceptedImage(
          AcceptedImageClip(
            id: UUID(), data: data, uti: "public.png", width: 960, height: 600,
            capturedAt: ago(minutes), source: safari.source))
        if title == "Q4 Roadmap", let collectionID = collections["Project Atlas"] {
          try await repository.addToCollection(
            collectionID: collectionID, clipID: summary.id, at: now)
        }
      }

      _ = try await repository.saveQuery(name: "Code snippets", queryText: "type:code", at: now)
      _ = try await repository.saveQuery(name: "From Safari", queryText: "app:Safari", at: now)
    }

    @MainActor
    private static func makeImage(
      title: String, subtitle: String, from start: NSColor, to end: NSColor, size: CGSize
    ) -> Data? {
      guard
        let rep = NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let context = NSGraphicsContext(bitmapImageRep: rep)
      else { return nil }
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = context
      NSGradient(starting: start, ending: end)?
        .draw(in: CGRect(origin: .zero, size: size), angle: 35)
      let titleAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 72, weight: .bold), .foregroundColor: NSColor.white,
      ]
      let subtitleAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 36, weight: .regular),
        .foregroundColor: NSColor.white.withAlphaComponent(0.85),
      ]
      NSAttributedString(string: title, attributes: titleAttributes)
        .draw(at: CGPoint(x: 64, y: size.height / 2))
      NSAttributedString(string: subtitle, attributes: subtitleAttributes)
        .draw(at: CGPoint(x: 64, y: size.height / 2 - 64))
      NSGraphicsContext.restoreGraphicsState()
      return rep.representation(using: .png, properties: [:])
    }
  }
  /// Shortcut → first usable result, and typing → updated selection, for
  /// Quick Paste and the Library as clipboard surface. Wall-clock from the
  /// call a shortcut makes to the moment the window is key with the right
  /// results loaded and the first selected. Numbers only on stderr.
  @MainActor
  enum PreviewMeasure {
    static func run(model: AppModel, repository: any ClipRepository, library: LibraryModel) async {
      let start = Date()
      var added: [UUID] = []
      for index in 0..<1_000 {
        // Three clips carry the typed term, so its results are known.
        let text = "Synthetic note \(index): " + (index % 400 == 7 ? "zebra crossing" : "filler")
        if let clip = try? await repository.saveAcceptedText(
          AcceptedTextClip(
            id: UUID(), kind: .text, text: text,
            capturedAt: start.addingTimeInterval(Double(-index - 600) * 60)))
        {
          added.append(clip.id)
        }
      }
      await measure(model: model, library: library)
      // The preview database is shared with the PNG renders: leave it as seeded.
      for id in added { try? await repository.delete(id: id, at: .now) }
      _ = try? await repository.purgeDeleted(before: .distantFuture)
    }

    private static func measure(model: AppModel, library: LibraryModel) async {
      let (quickPaste, libraryController) = model.measuredSurfaces
      guard let quickPaste, let libraryController else {
        PreviewMode.log("measure failed: surfaces unavailable")
        return
      }
      let (quickModel, panel) = quickPaste.measured
      var samples: [String: [Double]] = [:]
      var forcedFocus: [String: Int] = [:]
      // Key without app activation; activation itself needs a real shortcut press.
      var key: [String: Int] = [:]
      func record(_ name: String, _ since: ContinuousClock.Instant) {
        let elapsed = ContinuousClock.now - since
        samples[name, default: []].append(
          Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3)
      }
      for _ in 0..<13 {
        var began = ContinuousClock.now
        quickPaste.show(targetApplication: nil)
        guard
          await wait({
            // Usable: on screen, results in, the first selected.
            panel.isVisible && quickModel.items.count == 100 && quickModel.selectedIndex == 0
          })
        else { return fail("quick paste open") }
        record("quickpaste open", began)
        if panel.isKeyWindow { key["quickpaste", default: 0] += 1 }
        // Untimed: let the app's own search focus land before typing.
        await wait(for: .milliseconds(300)) { panel.firstResponder is NSTextView }
        if focusSearchIfNeeded(in: panel) { forcedFocus["quickpaste", default: 0] += 1 }
        type("zebra", into: panel)
        began = ContinuousClock.now
        guard await wait({ quickModel.items.count == 3 && quickModel.selectedIndex == 0 }) else {
          return fail("quick paste typing")
        }
        record("quickpaste typing", began)
        quickPaste.hide()

        began = ContinuousClock.now
        libraryController.summon(target: nil, canPaste: false)
        guard
          await wait({
            libraryController.measuredWindow?.isVisible == true && library.items.count == 200
              && library.selectedID == library.items.first?.id && library.section == .history
          }), let window = libraryController.measuredWindow
        else { return fail("library open") }
        record("library open", began)
        if window.isKeyWindow { key["library", default: 0] += 1 }
        await wait(for: .milliseconds(300)) { window.firstResponder is NSTextView }
        if focusSearchIfNeeded(in: window) { forcedFocus["library", default: 0] += 1 }
        type("zebra", into: window)
        began = ContinuousClock.now
        guard
          await wait({
            library.items.count == 3 && library.selectedID == library.items.first?.id
          })
        else { return fail("library typing") }
        record("library typing", began)
        began = ContinuousClock.now
        await library.search("zebra")
        record("library search call", began)
        libraryController.dismiss()
      }
      for name in [
        "quickpaste open", "library open", "quickpaste typing", "library typing",
        "library search call",
      ] {
        // The first round creates the windows: reported apart from the warm ones.
        guard let all = samples[name], let first = all.first else { continue }
        let warm = all.dropFirst().sorted()
        PreviewMode.log(
          String(
            format: "measure %@: first=%.1fms warm median=%.1fms max=%.1fms n=%d", name, first,
            warm[warm.count / 2], warm.last ?? 0, warm.count))
      }
      PreviewMode.log(
        "measure key window: quickpaste=\(key["quickpaste", default: 0])/13 library=\(key["library", default: 0])/13"
      )
      PreviewMode.log(
        "measure search focus given by the harness: quickpaste=\(forcedFocus["quickpaste", default: 0])/13 library=\(forcedFocus["library", default: 0])/13"
      )
    }

    /// True when search didn't have focus and the harness had to give it.
    private static func focusSearchIfNeeded(in window: NSWindow) -> Bool {
      guard !(window.firstResponder is NSTextView) else { return false }
      func field(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap(field(in:)).first
      }
      if let contentView = window.contentView, let field = field(in: contentView) {
        window.makeFirstResponder(field)
      }
      return true
    }

    private static func fail(_ step: String) {
      PreviewMode.log("measure failed: \(step) did not settle")
    }

    @discardableResult
    private static func wait(
      for limit: Duration = .seconds(5), _ condition: () -> Bool
    ) async -> Bool {
      let deadline = ContinuousClock.now.advanced(by: limit)
      while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(1))
      }
      return condition()
    }

    /// Typing, one character at a time, into the focused search field's
    /// editor: the path a keystroke ends in, without depending on which
    /// window macOS made key for a process started from a terminal.
    private static func type(_ text: String, into window: NSWindow) {
      guard let editor = window.firstResponder as? NSTextView else { return }
      for character in text {
        editor.insertText(String(character), replacementRange: editor.selectedRange())
      }
    }
  }
#endif
