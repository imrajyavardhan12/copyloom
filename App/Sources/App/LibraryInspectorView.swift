import AppKit
import ClipDomain
import ClipTransforms
import LibraryFeature
import QuickLookThumbnailing
import QuickPasteFeature
import SwiftUI

private nonisolated final class SendableThumbnailRequest: @unchecked Sendable {
  let request: QLThumbnailGenerator.Request

  init(_ request: QLThumbnailGenerator.Request) {
    self.request = request
  }
}

struct InspectorView: View {
  @Environment(PasteQueueModel.self) private var pasteQueue: PasteQueueModel?
  let model: LibraryModel
  let highlightTerms: [String]
  let minuteClock: MinuteClock
  var onSaveAsSnippet: (@MainActor (ClipSummary) -> Void)? = nil
  var onEditSnippet: (@MainActor (Snippet) -> Void)? = nil
  var onDeleteSnippet: (@MainActor (Snippet) -> Void)? = nil
  @State private var copyError = false
  @State private var snippetCopyError: String?
  /// Identity of the clip whose async inspector state below is populated.
  /// Gating reads on `loadedClipID == clip.id` prevents flashing a prior clip's
  /// code, thumbnail, image, or OCR text on selection changes.
  @State private var loadedClipID: UUID?
  @State private var previewImage: NSImage?
  @State private var previewFailed = false
  @State private var attachmentInfo: ClipAttachment?
  @State private var ocrText: String?
  @State private var copiedTag: String?
  @State private var copiedResetTask: Task<Void, Never>?
  @State private var highlightedCodeText: AttributedString?
  @State private var detectedCodeLanguage: CodeLanguage?
  @State private var fileThumbnail: NSImage?
  @State private var fileExists = false
  @State private var fileSize: Int64?
  @State private var fileFallbackIcon: NSImage?

  /// Longest text rendered inline. A clip can be megabytes; laying all of it
  /// out would stall the window. Copy always uses the full text.
  private static let textPreviewLimit = 20_000
  /// Above this size the character/line statistics are skipped (they are
  /// O(n) and not worth a stall).
  private static let statisticsLimit = 200_000

  var body: some View {
    if model.isShowingSnippets {
      if let snippet = model.selectedSnippet {
        snippetInspector(for: snippet)
      } else {
        ContentUnavailableView(
          "No snippet selected",
          systemImage: "text.insert",
          description: Text("Select a snippet to preview or edit it.")
        )
      }
    } else if let clip = model.selectedClip {
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          header(for: clip)
          ocrBanner(for: clip)
          contentPreview(for: clip)
          details(for: clip)
          TagEditor(model: model, clip: clip)
          Divider()
          // The clipboard surface's primary action (ADR 0009 trial).
          if model.acceptsDelivery, let target = model.pasteTargetName {
            Button {
              Task { await model.activateSelected() }
            } label: {
              Label("Paste to \(target)", systemImage: "return")
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .help("Return. ⌘Return copies only.")
          }
          actionBar(for: clip)
          transformResult
          if copyError {
            Text("Copy failed.")
              .font(.caption)
              .foregroundStyle(.red)
          }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .task(id: model.inspectorObservationRevision) {
        await model.observeSelectedOCRStatus()
      }
      .task(id: clip.id) { @MainActor in
        guard !Task.isCancelled, model.selectedID == clip.id else { return }
        loadedClipID = nil
        previewImage = nil
        previewFailed = false
        attachmentInfo = nil
        ocrText = nil
        copiedTag = nil
        copyError = false
        highlightedCodeText = nil
        detectedCodeLanguage = nil
        fileThumbnail = nil
        fileExists = false
        fileSize = nil
        fileFallbackIcon = nil
        if clip.kind == .code {
          let previewText = String(clip.text.prefix(Self.textPreviewLimit))
          let limit = Self.textPreviewLimit
          let highlightTask = Task.detached(priority: .userInitiated) {
            let result = LightweightCodeHighlighter().highlight(previewText, maxCharacters: limit)
            guard !Task.isCancelled else { return (nil as AttributedString?, nil as CodeLanguage?) }
            let styled: AttributedString? =
              result.spans.isEmpty ? nil : highlightedCode(previewText, result: result)
            return (styled, result.language)
          }
          let (styled, language) = await withTaskCancellationHandler {
            await highlightTask.value
          } onCancel: {
            highlightTask.cancel()
          }
          guard !Task.isCancelled, model.selectedID == clip.id else { return }
          highlightedCodeText = styled
          detectedCodeLanguage = language
          loadedClipID = clip.id
          return
        }
        if clip.kind == .file {
          let path = Self.filePath(for: clip)
          let probeTask = Task.detached(priority: .userInitiated) {
            let exists = FileManager.default.fileExists(atPath: path)
            let size =
              exists
              ? (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64)
              : nil
            return (exists, size)
          }
          let (exists, size) = await withTaskCancellationHandler {
            await probeTask.value
          } onCancel: {
            probeTask.cancel()
          }
          guard !Task.isCancelled, model.selectedID == clip.id else { return }
          fileExists = exists
          fileSize = size
          fileFallbackIcon = exists ? NSWorkspace.shared.icon(forFile: path) : nil
          loadedClipID = clip.id
          guard exists else { return }
          let scale = NSScreen.main?.backingScaleFactor ?? 2
          let cgImage = await Self.generateFileThumbnail(at: path, scale: scale)
          guard !Task.isCancelled, model.selectedID == clip.id else { return }
          fileThumbnail = cgImage.map { NSImage(cgImage: $0, size: .zero) }
          return
        }
        guard clip.kind == .image else {
          loadedClipID = clip.id
          return
        }
        let image = await model.loadPreview(for: clip)
        guard !Task.isCancelled, model.selectedID == clip.id else { return }
        let info = try? await model.attachmentMeta(for: clip.id)
        let recognized = await model.ocrText(for: clip.id)
        guard !Task.isCancelled, model.selectedID == clip.id else { return }
        previewImage = image
        previewFailed = image == nil
        attachmentInfo = info
        ocrText = recognized
        loadedClipID = clip.id
      }
      .onChange(of: model.selectedOCRStatus) { _, status in
        guard clip.kind == .image else { return }
        if status == .indexed {
          Task {
            let recognized = await model.ocrText(for: clip.id)
            if model.selectedID == clip.id { ocrText = recognized }
          }
        } else if status == .withheld {
          ocrText = nil
        }
      }
    } else {
      ContentUnavailableView(
        "No selection",
        systemImage: "sidebar.right",
        description: Text("Select a clip to preview it.")
      )
    }
  }

  // MARK: - Header

  private func header(for clip: ClipSummary) -> some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(clip.kind.displayName)
          .font(.system(size: 17, weight: .semibold))
        HStack(spacing: 5) {
          SourceAppLabel(source: clip.source, iconSize: 14, trailingSeparator: true)
          ClipAgeText(date: clip.lastSeenAt, style: .spoken, clock: minuteClock)
        }
        .font(.system(size: 12.5))
        .foregroundStyle(.secondary)
      }
      Spacer()
      toggleButton(
        on: "star.fill", off: "star", isOn: clip.isFavorite, tint: .primary,
        label: clip.isFavorite ? "Remove from Favorites" : "Add to Favorites"
      ) { Task { await model.toggleFavorite(id: clip.id) } }
      toggleButton(
        on: "pin.fill", off: "pin", isOn: clip.isPinned, tint: .primary,
        label: clip.isPinned ? "Unpin" : "Pin"
      ) { Task { await model.togglePin(id: clip.id) } }
    }
  }

  private func toggleButton(
    on: String, off: String, isOn: Bool, tint: Color, label: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: isOn ? on : off)
        .foregroundStyle(isOn ? tint : Color.secondary)
        .frame(width: 28, height: 28)
        .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .help(label)
    .accessibilityLabel(label)
    .accessibilityAddTraits(isOn ? [.isSelected] : [])
  }

  // MARK: - Content

  @ViewBuilder
  private func contentPreview(for clip: ClipSummary) -> some View {
    switch clip.kind {
    case .image:
      imagePreview(for: clip)
    case .color:
      colorPreview(for: clip)
    case .file:
      fileCard(for: clip)
    case .link:
      linkCard(for: clip)
    case .text:
      textCard(clip.text, monospaced: false)
    case .code:
      codeCard(for: clip)
    }
  }

  private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    content()
      .padding(14)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        Color.primary.opacity(0.04),
        in: RoundedRectangle(cornerRadius: ClipStyle.cardRadius, style: .continuous)
      )
  }

  private static func isTruncated(_ text: String) -> Bool {
    guard
      let cutoff = text.index(text.startIndex, offsetBy: textPreviewLimit, limitedBy: text.endIndex)
    else {
      return false
    }
    return cutoff < text.endIndex
  }

  private func textCard(_ text: String, monospaced: Bool) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      card {
        HighlightedText(text: String(text.prefix(Self.textPreviewLimit)), terms: highlightTerms)
          .font(.system(.body, design: monospaced ? .monospaced : .default))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      if Self.isTruncated(text) {
        Text("Showing the first 20,000 characters. Copy uses the full text.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }

  private func codeCard(for clip: ClipSummary) -> some View {
    let previewText = String(clip.text.prefix(Self.textPreviewLimit))
    return VStack(alignment: .leading, spacing: 6) {
      card {
        if loadedClipID == clip.id, let styled = highlightedCodeText {
          Text(
            highlightTerms.isEmpty
              ? styled
              : applyingSearchHighlights(
                to: styled, plainText: previewText, terms: highlightTerms)
          )
          .font(.system(.body, design: .monospaced))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
        } else {
          HighlightedText(text: previewText, terms: highlightTerms)
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      if Self.isTruncated(clip.text) {
        Text("Showing the first 20,000 characters. Copy uses the full text.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder
  private func linkCard(for clip: ClipSummary) -> some View {
    let trimmed = clip.text.trimmingCharacters(in: .whitespacesAndNewlines)
    if let url = URL(string: trimmed),
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
      let host = components.host, !host.isEmpty
    {
      let pathText = components.path == "/" ? "" : components.path
      let cleanURL: String? = {
        guard components.query != nil || components.fragment != nil else { return nil }
        var stripped = components
        stripped.query = nil
        stripped.fragment = nil
        return stripped.string
      }()
      VStack(alignment: .leading, spacing: 8) {
        card {
          VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
              HStack(spacing: 3) {
                Image(systemName: scheme == "https" ? "lock.fill" : "globe")
                  .font(.system(size: 9.5))
                Text(scheme.uppercased())
                  .font(.system(size: 10, weight: .semibold))
              }
              .foregroundStyle(.secondary)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.primary.opacity(0.06), in: Capsule())

              HighlightedText(text: host, terms: highlightTerms)
                .font(.system(size: 13.5, weight: .semibold))
                .lineLimit(1)
              Spacer(minLength: 4)
              Button {
                copyInline(host, tag: "host")
              } label: {
                Image(systemName: copiedTag == "host" ? "checkmark" : "doc.on.doc")
                  .font(.system(size: 11))
                  .foregroundStyle(copiedTag == "host" ? Color.green : Color.secondary)
              }
              .buttonStyle(.borderless)
              .help("Copy host")
              .accessibilityLabel("Copy host")
            }

            if !pathText.isEmpty {
              HighlightedText(text: pathText, terms: highlightTerms)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .textSelection(.enabled)
            }

            HighlightedText(
              text: String(trimmed.prefix(Self.textPreviewLimit)), terms: highlightTerms
            )
            .font(.system(size: 12))
            .foregroundStyle(.primary.opacity(0.85))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        HStack(spacing: 14) {
          Button {
            NSWorkspace.shared.open(url)
          } label: {
            Label("Open in Browser", systemImage: "arrow.up.right.square")
          }
          .buttonStyle(.link)

          if let cleanURL {
            Button {
              copyInline(cleanURL, tag: "clean-url")
            } label: {
              Label(
                copiedTag == "clean-url" ? "Copied Clean URL" : "Copy Without Query",
                systemImage: copiedTag == "clean-url" ? "checkmark" : "link")
            }
            .buttonStyle(.link)
          }
        }
      }
    } else {
      textCard(clip.text, monospaced: false)
    }
  }

  @ViewBuilder
  private func colorPreview(for clip: ClipSummary) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      if let components = ClipColorComponents(text: clip.text) {
        let swatch = Color(
          .sRGB, red: components.red, green: components.green, blue: components.blue,
          opacity: components.alpha)
        let foreground: Color = components.prefersLightForeground ? .white : .black
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(swatch)
          .frame(height: 96)
          .overlay(alignment: .bottomLeading) {
            Text("Aa · \(components.hex.uppercased())")
              .font(.system(size: 12.5, weight: .medium, design: .monospaced))
              .foregroundStyle(foreground.opacity(0.9))
              .padding(10)
          }
          .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
          }
          .accessibilityLabel("Color swatch")

        VStack(alignment: .leading, spacing: 6) {
          colorCopyRow(label: "HEX", value: components.hex)
          colorCopyRow(label: "RGB", value: components.rgb)
          colorCopyRow(label: "HSL", value: components.hsl)
        }
      } else {
        card {
          Text(clip.text)
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)
        }
      }
    }
  }

  private func colorCopyRow(label: String, value: String) -> some View {
    let copied = copiedTag == label
    return Button {
      copyInline(value, tag: label)
    } label: {
      HStack(spacing: 8) {
        Text(label)
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(.secondary)
          .frame(width: 28, alignment: .leading)
        Text(value)
          .font(.system(size: 12.5, design: .monospaced))
          .foregroundStyle(.primary)
          .lineLimit(1)
        Spacer()
        Image(systemName: copied ? "checkmark" : "doc.on.doc")
          .font(.system(size: 11))
          .foregroundStyle(copied ? Color.green : Color.secondary)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(
        Color.primary.opacity(0.04),
        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("Copy \(label)")
  }

  /// Generates a QuickLook thumbnail off the main actor, returning a `Sendable`
  /// `CGImage` so `QLThumbnailRepresentation` never crosses actor boundaries
  /// (required by Swift 6 on macOS 15 SDKs where QuickLook types are non-Sendable).
  private nonisolated static func generateFileThumbnail(
    at path: String, scale: CGFloat
  ) async -> CGImage? {
    guard !Task.isCancelled else { return nil }
    let box = SendableThumbnailRequest(
      QLThumbnailGenerator.Request(
        fileAt: URL(fileURLWithPath: path),
        size: CGSize(width: 240, height: 160),
        scale: scale,
        representationTypes: .thumbnail)
    )
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        QLThumbnailGenerator.shared.generateBestRepresentation(for: box.request) { rep, _ in
          continuation.resume(returning: rep?.cgImage)
        }
      }
    } onCancel: {
      QLThumbnailGenerator.shared.cancel(box.request)
    }
  }

  private static func filePath(for clip: ClipSummary) -> String {
    let firstLine =
      (clip.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? clip.text)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if let url = URL(string: firstLine), url.isFileURL {
      return url.path
    }
    return (firstLine as NSString).expandingTildeInPath
  }

  private func fileCard(for clip: ClipSummary) -> some View {
    let isLoaded = loadedClipID == clip.id
    let path = Self.filePath(for: clip)
    let exists = isLoaded && fileExists
    let thumbnail = isLoaded ? fileThumbnail : nil
    let fallbackIcon = isLoaded ? fileFallbackIcon : nil
    let size = isLoaded ? fileSize : nil
    return VStack(alignment: .leading, spacing: 8) {
      card {
        VStack(alignment: .leading, spacing: 10) {
          if let thumbnail {
            Image(nsImage: thumbnail)
              .resizable()
              .scaledToFit()
              .frame(maxWidth: .infinity, maxHeight: 160)
              .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
              .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
              }
              .accessibilityLabel("File preview")
          }
          HStack(alignment: .top, spacing: 10) {
            if let fallbackIcon, thumbnail == nil {
              Image(nsImage: fallbackIcon)
                .resizable()
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
              HStack(spacing: 6) {
                HighlightedText(text: ClipSnippet.rowTitle(for: clip), terms: highlightTerms)
                  .font(.system(size: 13.5, weight: .medium))
                if let size {
                  Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
              }
              HighlightedText(text: clip.text, terms: highlightTerms)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
          }
        }
      }
      Button {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
      } label: {
        Label("Reveal in Finder", systemImage: "folder")
      }
      .buttonStyle(.link)
      .disabled(!exists)
    }
  }

  @ViewBuilder
  private func imagePreview(for clip: ClipSummary) -> some View {
    let isLoaded = loadedClipID == clip.id
    let image = isLoaded ? previewImage : nil
    let failed = isLoaded && previewFailed
    let recognized = isLoaded ? ocrText : nil
    VStack(alignment: .leading, spacing: 10) {
      if let image {
        Image(nsImage: image)
          .resizable()
          .scaledToFit()
          .frame(maxHeight: 380)
          .background { CheckerboardBackdrop() }
          .clipShape(RoundedRectangle(cornerRadius: ClipStyle.cardRadius, style: .continuous))
          .overlay {
            RoundedRectangle(cornerRadius: ClipStyle.cardRadius, style: .continuous)
              .strokeBorder(ClipStyle.hairline, lineWidth: 1)
          }
          .frame(maxWidth: .infinity)
          .accessibilityLabel("Image preview")
      } else {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(Color.secondary.opacity(0.1))
          .frame(height: 180)
          .overlay {
            if failed {
              Label("Preview unavailable", systemImage: "photo.badge.exclamationmark")
                .font(.callout)
                .foregroundStyle(.secondary)
            } else {
              ProgressView()
                .controlSize(.small)
            }
          }
      }
      if let recognized {
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text("Text in Image")
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(.secondary)
            Spacer()
            Button {
              copyInline(recognized, tag: "ocr")
            } label: {
              Label(
                copiedTag == "ocr" ? "Copied" : "Copy Text",
                systemImage: copiedTag == "ocr" ? "checkmark" : "doc.on.doc"
              )
              .font(.caption)
            }
            .buttonStyle(.link)
          }
          card {
            HighlightedText(text: String(recognized.prefix(4_000)), terms: highlightTerms)
              .font(.system(size: 12.5))
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }
    }
  }

  private func copyInline(_ text: String, tag: String) {
    copyError = false
    do {
      try PasteboardClipCopier { _ in nil }.copyText(text, sourceBundleID: nil)
      copiedTag = tag
      copiedResetTask?.cancel()
      copiedResetTask = Task {
        try? await Task.sleep(for: .seconds(1.2))
        if !Task.isCancelled, copiedTag == tag { copiedTag = nil }
      }
    } catch {
      copyError = true
    }
  }

  // MARK: - Details

  private func details(for clip: ClipSummary) -> some View {
    VStack(spacing: 10) {
      metadataRow("Captured", clip.createdAt.formatted(date: .abbreviated, time: .shortened))
      if clip.copyCount > 1 {
        metadataRow("Copied", "\(clip.copyCount) times")
        metadataRow(
          "Last copied", clip.lastSeenAt.formatted(date: .abbreviated, time: .shortened))
      }
      switch clip.kind {
      case .image:
        if loadedClipID == clip.id, let info = attachmentInfo {
          metadataRow("Dimensions", "\(info.width) × \(info.height)")
          metadataRow(
            "Size",
            ByteCountFormatter.string(fromByteCount: Int64(info.byteCount), countStyle: .file))
        }
      case .text, .code:
        if clip.text.utf8.count <= Self.statisticsLimit {
          metadataRow("Characters", "\(clip.text.count)")
          if clip.kind == .code {
            if loadedClipID == clip.id, let language = detectedCodeLanguage {
              metadataRow("Language", language.displayName)
            }
            metadataRow(
              "Lines", "\(clip.text.split(separator: "\n", omittingEmptySubsequences: false).count)"
            )
          }
        }
      case .link, .color, .file:
        EmptyView()
      }
    }
  }

  private func actionBar(for clip: ClipSummary) -> some View {
    HStack(spacing: 10) {
      copyButton(for: clip, prominent: !(model.acceptsDelivery && model.pasteTargetName != nil))
      transformMenu(for: clip)
      if let pasteQueue {
        Button {
          pasteQueue.add(clip.id)
        } label: {
          Label("Add to Queue", systemImage: "text.badge.plus")
        }
        .buttonStyle(.borderless)
        .help("Add to the Paste Queue; ⌃⌥V pastes queued clips in order")
        // The only feedback a click gets: the queue count changes in place.
        if pasteQueue.count > 0 {
          Text("\(pasteQueue.count) queued")
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundStyle(.secondary)
        }
      }
      if clip.kind != .image, let onSaveAsSnippet {
        Button {
          onSaveAsSnippet(clip)
        } label: {
          Label("Save as Snippet", systemImage: "text.insert")
        }
        .buttonStyle(.borderless)
        .disabled(clip.text.utf8.count > Snippet.maxBodyBytes)
      }
      Spacer()
      Button(role: .destructive) {
        Task { await model.scheduleDelete(id: clip.id) }
      } label: {
        Label("Delete", systemImage: "trash")
      }
      .buttonStyle(.borderless)
      .foregroundStyle(.red.opacity(0.85))
    }
  }

  private func snippetInspector(for snippet: Snippet) -> some View {
    let tokens = SnippetRenderer.dynamicTokens(in: snippet.body)
    return ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        HStack(spacing: 12) {
          VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
              Text(snippet.title)
                .font(.system(size: 17, weight: .semibold))
              if let keyword = snippet.keyword {
                Text(keyword)
                  .font(.system(size: 11.5, design: .monospaced))
                  .foregroundStyle(.secondary)
                  .padding(.horizontal, 7)
                  .padding(.vertical, 2)
                  .background(Color.primary.opacity(0.06), in: Capsule())
              }
            }
            HStack(spacing: 5) {
              Text(snippet.isCode ? "Code Snippet" : "Snippet")
              Text("·")
              ClipAgeText(
                date: snippet.lastUsedAt ?? snippet.updatedAt, style: .spoken, clock: minuteClock)
            }
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
          }
          Spacer()
        }

        VStack(alignment: .leading, spacing: 6) {
          card {
            HighlightedText(
              text: String(snippet.body.prefix(Self.textPreviewLimit)), terms: highlightTerms
            )
            .font(.system(.body, design: snippet.isCode ? .monospaced : .default))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          if Self.isTruncated(snippet.body) {
            Text("Showing the first 20,000 characters. Copy uses the full template.")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          if !tokens.isEmpty {
            Text("Expands \(tokens.joined(separator: ", ")) on paste or copy.")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }

        VStack(spacing: 10) {
          metadataRow("Created", snippet.createdAt.formatted(date: .abbreviated, time: .shortened))
          if snippet.updatedAt != snippet.createdAt {
            metadataRow(
              "Updated", snippet.updatedAt.formatted(date: .abbreviated, time: .shortened))
          }
          if snippet.useCount > 0 {
            metadataRow("Used", "\(snippet.useCount) \(snippet.useCount == 1 ? "time" : "times")")
          }
        }

        Divider()

        if model.acceptsDelivery, let target = model.pasteTargetName {
          Button {
            Task { await model.activateSelected() }
          } label: {
            Label("Paste to \(target)", systemImage: "return")
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.large)
          .help("Return. ⌘Return copies only.")
        }

        HStack(spacing: 10) {
          snippetCopyButton(
            for: snippet, prominent: !(model.acceptsDelivery && model.pasteTargetName != nil))
          if let onEditSnippet {
            Button {
              onEditSnippet(snippet)
            } label: {
              Label("Edit…", systemImage: "pencil")
            }
            .buttonStyle(.borderless)
          }
          Spacer()
          Button(role: .destructive) {
            if let onDeleteSnippet {
              onDeleteSnippet(snippet)
            } else {
              Task { await model.deleteSnippet(id: snippet.id) }
            }
          } label: {
            Label("Delete", systemImage: "trash")
          }
          .buttonStyle(.borderless)
          .foregroundStyle(.red.opacity(0.85))
        }

        if let message = snippetCopyError ?? (copyError ? "Copy failed." : nil) {
          Text(message)
            .font(.caption)
            .foregroundStyle(.red)
        }
      }
      .padding(20)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .task(id: snippet.id) {
      copiedTag = nil
      copyError = false
      snippetCopyError = nil
    }
  }

  @ViewBuilder
  private func snippetCopyButton(for snippet: Snippet, prominent: Bool) -> some View {
    let button = Button {
      let result = model.renderSnippet(snippet)
      switch result {
      case .rendered(let text):
        snippetCopyError = nil
        copyInline(text, tag: "snippet-copy")
        if !copyError {
          Task { await model.recordSnippetUse(id: snippet.id) }
        }
      case .empty, .protectedClipboard, .outputTooLarge:
        snippetCopyError = LibraryModel.renderFailureMessage(for: result)
      }
    } label: {
      Label(
        copiedTag == "snippet-copy" ? "Copied" : "Copy",
        systemImage: copiedTag == "snippet-copy" ? "checkmark" : "doc.on.doc"
      )
    }
    if prominent {
      button.buttonStyle(.borderedProminent)
    } else {
      button.buttonStyle(.bordered)
    }
  }

  @ViewBuilder
  private func copyButton(for clip: ClipSummary, prominent: Bool) -> some View {
    let button = Button {
      Task { await copyClip(clip) }
    } label: {
      Label("Copy", systemImage: "doc.on.doc")
    }
    if prominent {
      button.buttonStyle(.borderedProminent)
    } else {
      button.buttonStyle(.bordered)
    }
  }

  /// Transform actions (M3 slice 5). Choosing one only previews the result;
  /// copying or saving is a separate, explicit step.
  @ViewBuilder
  private func transformMenu(for clip: ClipSummary) -> some View {
    let available = model.transforms(for: clip)
    if !available.isEmpty {
      Menu {
        ForEach(available, id: \.id) { transform in
          Button(transform.title) { model.previewTransform(id: transform.id) }
        }
      } label: {
        Label("Transform", systemImage: "wand.and.stars")
      }
      .menuStyle(.borderlessButton)
      .fixedSize()
      .help("Transform clip text (⌘K)")
      .accessibilityLabel("Transform clip text")
    }
  }

  /// Largest result shown inline; the full result is still what Copy and
  /// Save use.
  private static let previewCharacterLimit = 4_000

  @ViewBuilder
  private var transformResult: some View {
    if let preview = model.transformPreview {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text(preview.title)
            .font(.callout)
            .bold()
          Spacer()
          Button("Dismiss") { model.dismissTransformPreview() }
            .buttonStyle(.link)
        }
        Text(String(preview.output.prefix(Self.previewCharacterLimit)))
          .font(.system(.callout, design: .monospaced))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(8)
          .background(
            Color.secondary.opacity(0.12),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        if preview.output.count > Self.previewCharacterLimit {
          Text("Preview truncated. Copy and Save use the full result.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        HStack {
          Button("Copy result") { copyTransformResult(preview) }
          Button("Save as clip") { Task { await model.saveTransformPreview() } }
        }
        if let message = model.transformMessage {
          Text(message)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      .accessibilityElement(children: .contain)
      .accessibilityLabel("Transform result: \(preview.title)")
    } else if let message = model.transformMessage {
      Text(message)
        .font(.caption)
        .foregroundStyle(.red)
    }
  }

  private func copyTransformResult(_ preview: TransformPreview) {
    copyError = false
    do {
      try PasteboardClipCopier { _ in nil }.copyText(preview.output, sourceBundleID: nil)
    } catch {
      copyError = true
    }
  }

  /// Quarantine UX (M3 slice 4): a withheld image keeps its pixels but its
  /// text never enters the index, so the inspector says so and offers the
  /// one-tap delete. Pending shows an indexing note; indexed needs none.
  @ViewBuilder
  private func ocrBanner(for clip: ClipSummary) -> some View {
    if clip.kind == .image {
      if model.isOCRStatusUnavailable {
        Label("Image text status unavailable", systemImage: "exclamationmark.triangle")
          .font(.caption)
          .foregroundStyle(.secondary)
          .help("Select another clip, then return to this image to retry.")
      }
      switch model.selectedOCRStatus {
      case .withheld:
        HStack(spacing: 8) {
          Image(systemName: "eye.slash.fill")
            .foregroundStyle(.orange)
          VStack(alignment: .leading, spacing: 2) {
            Text("Image text withheld")
              .font(.callout)
              .bold()
            Text("Not searchable. The image stays until you delete it.")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button("Delete", role: .destructive) {
            Task { await model.delete(id: clip.id) }
          }
          .buttonStyle(.link)
        }
        .padding(10)
        .background(
          Color.orange.opacity(0.12),
          in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .accessibilityLabel("Image text withheld, not searchable")
      case .pending:
        HStack(spacing: 6) {
          ProgressView()
            .controlSize(.small)
          Text("Indexing image text…")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .accessibilityLabel("Indexing image text")
      case .indexed, nil:
        EmptyView()
      }
    }
  }

  private func metadataRow(_ label: String, _ value: String) -> some View {
    HStack {
      Text(label)
        .foregroundStyle(.secondary)
      Spacer()
      Text(value)
        .textSelection(.enabled)
    }
    .font(.system(size: 12.5))
  }

  private func copyClip(_ clip: ClipSummary) async {
    copyError = false
    do {
      try await PasteboardClipCopier { await model.image(for: $0) }.copy(clip)
    } catch {
      copyError = true
    }
  }
}
