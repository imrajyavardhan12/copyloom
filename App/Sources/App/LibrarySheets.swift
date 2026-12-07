import ClipDomain
import ClipTransforms
import LibraryFeature
import SwiftUI

enum LibrarySheet: Identifiable, Hashable {
  case newCollection
  case renameCollection(UUID)
  case newSmart
  case renameSmart(UUID)
  case newSnippet(initialBody: String, isCode: Bool)
  case editSnippet(Snippet)
  case transformPalette

  var id: String {
    switch self {
    case .newCollection: "new-collection"
    case .renameCollection(let id): "rename-collection-\(id.uuidString)"
    case .newSmart: "new-smart"
    case .renameSmart(let id): "rename-smart-\(id.uuidString)"
    case .newSnippet: "new-snippet"
    case .editSnippet(let snippet): "edit-snippet-\(snippet.id.uuidString)"
    case .transformPalette: "transform-palette"
    }
  }
}

struct TransformPaletteSheet: View {
  let model: LibraryModel
  @State private var filter = ""
  @State private var selectedIndex = 0
  @FocusState private var filterFocused: Bool
  @Environment(\.dismiss) private var dismiss

  private var filtered: [any ClipTransform] {
    guard let clip = model.selectedClip else { return [] }
    let all = model.transforms(for: clip)
    let trimmed = filter.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return all }
    return all.filter { $0.title.localizedCaseInsensitiveContains(trimmed) }
  }

  var body: some View {
    let items = filtered
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Image(systemName: "wand.and.stars")
          .foregroundStyle(.secondary)
        TextField("Transform selected clip…", text: $filter)
          .textFieldStyle(.plain)
          .focused($filterFocused)
          .onSubmit { runSelected(items) }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

      if items.isEmpty {
        Text("No matching transforms")
          .font(.callout)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(.vertical, 16)
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            VStack(spacing: 2) {
              ForEach(Array(items.enumerated()), id: \.element.id) { index, transform in
                Button {
                  model.previewTransform(id: transform.id)
                  dismiss()
                } label: {
                  HStack {
                    Text(transform.title)
                      .font(.system(size: 13))
                      .foregroundStyle(.primary)
                    Spacer()
                    if index == selectedIndex {
                      Text("↩")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    }
                  }
                  .padding(.horizontal, 10)
                  .padding(.vertical, 7)
                  .background(
                    index == selectedIndex ? Color.accentColor.opacity(0.16) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                  )
                  .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .id(index)
              }
            }
          }
          .frame(maxHeight: 240)
          .onChange(of: selectedIndex) { _, target in
            proxy.scrollTo(target)
          }
        }
      }

      HStack {
        KeycapHint(keys: "↑↓", label: "Select")
        KeycapHint(keys: "↩", label: "Preview")
        Spacer()
        Button("Close") { dismiss() }
          .keyboardShortcut(.cancelAction)
          .buttonStyle(.borderless)
      }
      .font(.caption)
      .foregroundStyle(.secondary)
    }
    .padding(14)
    .frame(width: 340)
    .onAppear { filterFocused = true }
    .onChange(of: filter) { _, _ in selectedIndex = 0 }
    .onKeyPress(.upArrow) {
      guard !items.isEmpty else { return .ignored }
      selectedIndex = max(selectedIndex - 1, 0)
      return .handled
    }
    .onKeyPress(.downArrow) {
      guard !items.isEmpty else { return .ignored }
      selectedIndex = min(selectedIndex + 1, items.count - 1)
      return .handled
    }
  }

  private func runSelected(_ items: [any ClipTransform]) {
    guard items.indices.contains(selectedIndex) else { return }
    model.previewTransform(id: items[selectedIndex].id)
    dismiss()
  }
}

struct FormSheet: View {
  let title: String
  @Binding var name: String
  let save: () -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(title)
        .font(.headline)
      TextField("Name", text: $name)
        .textFieldStyle(.roundedBorder)
        .onSubmit(commit)
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Save") { commit() }
          .keyboardShortcut(.defaultAction)
          .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(20)
    .frame(width: 320)
  }

  private func commit() {
    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    save()
  }
}

struct SmartSheet: View {
  let model: LibraryModel
  @Binding var name: String
  @Binding var query: String
  let done: () -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("New Smart Collection")
        .font(.headline)
      Text(
        "A saved search, re-run every time it opens. Examples: app:Safari, type:image, is:pinned."
      )
      .font(.callout)
      .foregroundStyle(.secondary)
      TextField("Name", text: $name)
        .textFieldStyle(.roundedBorder)
      TextField("Query", text: $query)
        .textFieldStyle(.roundedBorder)
        .font(.system(.body, design: .monospaced))
      if let error = model.errorMessage {
        Text(error)
          .font(.caption)
          .foregroundStyle(.red)
      }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Save") {
          Task {
            await model.saveSmartQuery(name: name, queryText: query)
            if model.errorMessage == nil { done() }
          }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(
          name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(20)
    .frame(width: 380)
  }
}

struct SnippetSheet: View {
  let model: LibraryModel
  let editingID: UUID?
  @State private var title: String
  @State private var keyword: String
  @State private var snippetBody: String
  @State private var isCode: Bool
  @State private var isSaving = false
  let done: @MainActor () -> Void
  @Environment(\.dismiss) private var dismiss

  init(
    model: LibraryModel,
    editingID: UUID? = nil,
    title: String = "",
    keyword: String = "",
    body: String = "",
    isCode: Bool = false,
    done: @escaping @MainActor () -> Void
  ) {
    self.model = model
    self.editingID = editingID
    self._title = State(initialValue: title)
    self._keyword = State(initialValue: keyword)
    self._snippetBody = State(initialValue: body)
    self._isCode = State(initialValue: isCode)
    self.done = done
  }

  private var validationHint: String? {
    if title.trimmingCharacters(in: .whitespacesAndNewlines).count > Snippet.maxTitleLength {
      return "Title is too long (maximum \(Snippet.maxTitleLength) characters)"
    }
    if snippetBody.utf8.count > Snippet.maxBodyBytes {
      return "Snippet exceeds the 256 KB size limit"
    }
    if (Snippet.normalizeKeyword(keyword)?.utf8.count ?? 0) > Snippet.maxKeywordLength {
      return "Keyword is too long (maximum \(Snippet.maxKeywordLength) bytes)"
    }
    return nil
  }

  private var canSave: Bool {
    !isSaving
      && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !snippetBody.isEmpty
      && validationHint == nil
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(editingID == nil ? "New Snippet" : "Edit Snippet")
        .font(.headline)
      TextField("Title", text: $title)
        .textFieldStyle(.roundedBorder)
      HStack(spacing: 10) {
        TextField("Keyword (optional, e.g. ;sig)", text: $keyword)
          .textFieldStyle(.roundedBorder)
          .font(.system(.body, design: .monospaced))
        Toggle("Code", isOn: $isCode)
          .toggleStyle(.checkbox)
      }
      VStack(alignment: .leading, spacing: 6) {
        Text("Template")
          .font(.caption)
          .foregroundStyle(.secondary)
        TextEditor(text: $snippetBody)
          .font(.system(.body, design: isCode ? .monospaced : .default))
          .frame(minHeight: 130, maxHeight: 220)
          .padding(6)
          .background(
            Color.primary.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
          )
          .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .strokeBorder(ClipStyle.hairline, lineWidth: 1)
          }
        FlowLayout {
          Text("Insert:")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, 2)
          ForEach(SnippetRenderer.supportedTokens, id: \.self) { token in
            Button(token) {
              snippetBody.append(token)
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.06), in: Capsule())
          }
        }
      }
      if let error = validationHint ?? model.snippetFormError {
        Text(error)
          .font(.caption)
          .foregroundStyle(.red)
      }
      HStack {
        Text("⌘↩ to save")
          .font(.caption)
          .foregroundStyle(.secondary)
        Spacer()
        Button("Cancel") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Save") {
          guard canSave else { return }
          isSaving = true
          Task {
            let ok: Bool
            if let editingID {
              ok = await model.updateSnippet(
                id: editingID, title: title, keyword: keyword, body: snippetBody, isCode: isCode)
            } else {
              ok = await model.createSnippet(
                title: title, keyword: keyword, body: snippetBody, isCode: isCode)
            }
            isSaving = false
            if ok { done() }
          }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.return, modifiers: .command)
        .help("Save snippet (⌘↩)")
        .disabled(!canSave)
      }
    }
    .padding(20)
    .frame(width: 440)
    .onAppear { model.clearSnippetFormError() }
  }
}

struct TagEditor: View {
  let model: LibraryModel
  let clip: ClipSummary
  @State private var tags: [ClipTag] = []
  @State private var draft = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Tags")
        .font(.system(size: 12.5))
        .foregroundStyle(.secondary)
      FlowChips(tags: tags) { tag in
        Task { await remove(tag) }
      }
      TextField("Add tag", text: $draft)
        .textFieldStyle(.plain)
        .font(.system(size: 12.5))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .frame(maxWidth: 240)
        .help("Press Return or type a comma to add a tag")
        .onSubmit(commitDraft)
        .onChange(of: draft) { _, value in
          if value.contains(",") { commitDraft() }
        }
    }
    .task(id: clip.id) {
      tags = await model.tags(for: clip.id)
    }
  }

  private func commitDraft() {
    let names = draft.split(separator: ",").map { String($0) }
    draft = ""
    guard !names.isEmpty else { return }
    Task {
      let current = Set(tags.map(\.normalized))
      let desired = current.union(
        names.map {
          $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }.filter { !$0.isEmpty })
      await model.setTags(id: clip.id, names: Array(desired))
      tags = await model.tags(for: clip.id)
    }
  }

  private func remove(_ tag: ClipTag) async {
    await model.setTags(
      id: clip.id, names: tags.map(\.normalized).filter { $0 != tag.normalized })
    tags = await model.tags(for: clip.id)
  }
}

private struct FlowChips: View {
  let tags: [ClipTag]
  let remove: (ClipTag) -> Void

  var body: some View {
    FlowLayout {
      ForEach(tags) { tag in
        HStack(spacing: 4) {
          Text(tag.name)
          Button {
            remove(tag)
          } label: {
            Image(systemName: "xmark")
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Remove tag \(tag.name)")
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.07), in: Capsule())
      }
    }
  }
}

private struct FlowLayout: Layout {
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    layout(proposal: proposal, subviews: subviews).size
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    _ = layout(proposal: .init(width: bounds.width, height: nil), subviews: subviews)
    var point = bounds.origin
    var lineHeight: CGFloat = 0
    for subview in subviews {
      let size = subview.sizeThatFits(.unspecified)
      if point.x + size.width > bounds.maxX, point.x > bounds.minX {
        point.x = bounds.minX
        point.y += lineHeight + 6
        lineHeight = 0
      }
      subview.place(at: point, proposal: .unspecified)
      point.x += size.width + 6
      lineHeight = max(lineHeight, size.height)
    }
  }

  private func layout(proposal: ProposedViewSize, subviews: Subviews) -> (
    size: CGSize, rows: Int
  ) {
    var size = CGSize.zero
    var rowWidth: CGFloat = 0
    var rowHeight: CGFloat = 0
    var rows = 1
    let maxWidth = proposal.width ?? .infinity
    for subview in subviews {
      let child = subview.sizeThatFits(.unspecified)
      if rowWidth + child.width > maxWidth, rowWidth > 0 {
        size.width = max(size.width, rowWidth)
        size.height += rowHeight + 6
        rowWidth = 0
        rowHeight = 0
        rows += 1
      }
      rowWidth += child.width + 6
      rowHeight = max(rowHeight, child.height)
    }
    size.width = max(size.width, rowWidth)
    size.height += rowHeight
    return (size, rows)
  }
}
