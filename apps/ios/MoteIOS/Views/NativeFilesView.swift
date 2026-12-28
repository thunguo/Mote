import SwiftUI

#if os(iOS)
private enum FileSortOption { case name, date, size }

private enum MacFolder: String, CaseIterable {
    case home = "~"
    case desktop = "~/Desktop"
    case downloads = "~/Downloads"
    case documents = "~/Documents"

    var title: String {
        switch self {
        case .home: return L10n.t("主目录", "Home")
        case .desktop: return L10n.desktopDir
        case .downloads: return L10n.downloadsDir
        case .documents: return L10n.documentsDir
        }
    }
}

public struct NativeFilesView: View {
    @ObservedObject var session: MoteClientSession
    @State private var searchText = ""
    @State private var sortOption: FileSortOption = .name
    @State private var homePath = ""
    @State private var requestingHome = false
    @FocusState private var searching: Bool

    public init(session: MoteClientSession) {
        self.session = session
    }

    private var ready: Bool {
        guard case .connected = session.connectionState else { return false }
        return !session.verifyingRoute && session.selectedTab == .files
    }

    private var sortedAndFilteredEntries: [FfiFileEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = query.isEmpty ? session.fileEntries :
            session.fileEntries.filter { $0.name.localizedStandardContains(query) }
        return entries.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            switch sortOption {
            case .date where a.modifiedUnix != b.modifiedUnix: return a.modifiedUnix > b.modifiedUnix
            case .size where a.sizeBytes != b.sizeBytes: return a.sizeBytes > b.sizeBytes
            default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }

    private var activeShortcut: MacFolder? {
        let path = session.currentDirPath
        if path.isEmpty || path == "~" { return .home }
        return MacFolder.allCases.first { folder in
            path == folder.rawValue || (!homePath.isEmpty && path == homePath + folder.rawValue.dropFirst())
        }
    }

    private var directoryTitle: String {
        activeShortcut?.title ?? URL(fileURLWithPath: session.currentDirPath).lastPathComponent
    }

    // Resolve the actual home path on the Mac. Its account name and volume
    // need not match the phone or the standard macOS home directory layout.
    private var breadcrumbs: [(label: String, path: String)] {
        let current = session.currentDirPath
        let inHome = !homePath.isEmpty && current.hasPrefix(homePath + "/")
        var path = inHome ? homePath : ""
        let suffix = current.dropFirst(path.count)
        return suffix.split(separator: "/").map { name in
            path += "/" + name
            return (String(name), path)
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        searchField.id("fileSearch")
                        pathBar.padding(.top, 21)
                        HStack(spacing: 10) {
                            Text(directoryTitle)
                                .font(.subheadline.bold())
                                .foregroundStyle(MoteUI.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .accessibilityAddTraits(.isHeader)
                            if session.isLoadingFiles || !ready { ProgressView().controlSize(.small) }
                        }
                        .padding(.leading, 3)
                        .padding(.top, 29)
                        .padding(.bottom, 12)
                        directoryContents
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 22)
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable { refresh() }
                .onChange(of: session.currentDirPath) { _, _ in
                    searchText = ""
                    proxy.scrollTo("fileSearch", anchor: .top)
                }
            }
        }
        .foregroundStyle(MoteUI.ink)
        .background(MoteUI.background.ignoresSafeArea())
        .onChange(of: ready, initial: true) { _, connected in
            if !connected {
                searching = false
            } else if session.fileEntries.isEmpty || session.isLoadingFiles {
                openDirectory(session.currentDirPath)
            }
        }
        .onChange(of: session.isLoadingFiles) { _, loading in
            if !loading && requestingHome {
                requestingHome = false
                if session.filesError == nil { homePath = session.currentDirPath }
            }
        }
        .fullScreenCover(item: $session.activeFilePreview) { preview in
            FilePreviewScreen(preview: preview)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if activeShortcut == nil && !session.parentDirPath.isEmpty {
                Button { openDirectory(session.parentDirPath) } label: {
                    Image(systemName: "chevron.backward")
                        .font(.title3.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .padding(.leading, -12)
                .accessibilityLabel(L10n.t("上一级目录", "Parent Folder"))
            }
            Text(L10n.tabFiles)
                .font(.system(size: 30, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Menu {
                Picker(L10n.sortBy, selection: $sortOption) {
                    Label(L10n.sortName, systemImage: "textformat.abc").tag(FileSortOption.name)
                    Label(L10n.sortDate, systemImage: "clock").tag(FileSortOption.date)
                    Label(L10n.sortSize, systemImage: "arrow.up.arrow.down.circle").tag(FileSortOption.size)
                }
                if !session.parentDirPath.isEmpty {
                    Button { openDirectory(session.parentDirPath) } label: {
                        Label(L10n.t("上一级目录", "Parent Folder"), systemImage: "arrow.up")
                    }
                    .disabled(!ready)
                }
                Button(action: refresh) {
                    Label(L10n.t("刷新", "Refresh"), systemImage: "arrow.clockwise")
                }
                .disabled(!ready)
            } label: {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(L10n.t("排序和目录操作", "Sort and Folder Actions"))
            .onChange(of: sortOption) { _, _ in MoteHaptics.selection() }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 26)
    }

    private var searchField: some View {
        let placeholder = L10n.t("筛选当前目录", "Filter current folder")
        return HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(MoteUI.secondary)
                .accessibilityHidden(true)
            TextField(placeholder, text: $searchText,
                      prompt: Text(placeholder).foregroundStyle(MoteUI.secondary))
                .font(.subheadline)
                .focused($searching)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit { searching = false }
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(MoteUI.secondary)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(L10n.t("清除筛选", "Clear Filter"))
            }
        }
        .padding(.leading, 15)
        .padding(.trailing, 5)
        .frame(minHeight: 46)
        .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 16))
        .contentShape(Rectangle())
        .onTapGesture { searching = true }
    }

    @ViewBuilder
    private var pathBar: some View {
        if activeShortcut != nil || breadcrumbs.isEmpty {
            HStack(spacing: 7) {
                ForEach(MacFolder.allCases, id: \.rawValue) { folder in
                    let active = activeShortcut == folder
                    Button { openDirectory(folder.rawValue) } label: {
                        Text(folder.title)
                            .font(.subheadline.bold())
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                            .foregroundStyle(active ? MoteUI.teal : MoteUI.ink)
                            .padding(.horizontal, 4)
                            .frame(maxWidth: .infinity, minHeight: 39)
                            .background(active ? MoteUI.mint : MoteUI.surface, in: RoundedRectangle(cornerRadius: 17))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .buttonStyle(MoteTactileButtonStyle(pressedScale: 0.94))
                }
            }
            .disabled(!ready)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button { openDirectory("~") } label: {
                        Image(systemName: "house")
                            .frame(width: 44, height: 39)
                            .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 16))
                    }
                    .accessibilityLabel(MacFolder.home.title)
                    ForEach(breadcrumbs, id: \.path) { crumb in
                        let current = crumb.path == session.currentDirPath
                        Image(systemName: "chevron.forward")
                            .font(.caption2)
                            .foregroundStyle(MoteUI.secondary)
                        Button { openDirectory(crumb.path) } label: {
                            Text(crumb.label)
                                .lineLimit(1)
                                .foregroundStyle(current ? MoteUI.teal : MoteUI.ink)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 39)
                                .background(current ? MoteUI.mint : MoteUI.surface, in: RoundedRectangle(cornerRadius: 16))
                        }
                    }
                }
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
                .buttonStyle(MoteTactileButtonStyle())
            }
            .defaultScrollAnchor(.trailing)
            .id(session.currentDirPath)
            .disabled(!ready)
        }
    }

    @ViewBuilder
    private var directoryContents: some View {
        let entries = sortedAndFilteredEntries
        if let error = session.filesError {
            ContentUnavailableView {
                Label(L10n.cannotOpenFolder, systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button(L10n.t("重试", "Retry"), action: refresh).disabled(!ready)
            }
        } else if session.isLoadingFiles && entries.isEmpty {
            Text(L10n.loadingFiles).font(.subheadline).foregroundStyle(MoteUI.secondary)
        } else if entries.isEmpty {
            if searchText.isEmpty {
                ContentUnavailableView(L10n.emptyFolder, systemImage: "folder", description: Text(session.currentDirPath))
            } else {
                ContentUnavailableView.search(text: searchText)
            }
        } else {
            LazyVStack(spacing: 0) {
                ForEach(entries, id: \.path) { entry in
                    fileRow(entry)
                        .overlay(alignment: .bottom) {
                            if entry.path != entries.last?.path {
                                MoteUI.line.frame(height: 0.75).padding(.leading, 49)
                            }
                        }
                }
            }
            .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 18))
            .disabled(!ready || session.isLoadingFiles)
        }
    }

    private func fileRow(_ entry: FfiFileEntry) -> some View {
        Button {
            if entry.isDir {
                openDirectory(entry.path)
            } else if ready {
                searching = false
                session.previewFile(entry.path)
            }
        } label: {
            HStack(spacing: 0) {
                Image(systemName: icon(for: entry))
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(MoteUI.teal)
                    .frame(width: 49)
                VStack(alignment: .leading, spacing: 10) {
                    Text(entry.name)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(MoteUI.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(metadata(for: entry))
                        .font(.caption)
                        .foregroundStyle(MoteUI.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MoteUI.secondary.opacity(0.7))
                    .padding(.trailing, 17)
            }
            .padding(.vertical, 9)
            .frame(minHeight: 72)
            .contentShape(Rectangle())
        }
        .buttonStyle(MoteTactileButtonStyle())
    }

    private func openDirectory(_ path: String) {
        guard ready else { return }
        searching = false
        requestingHome = path == "~" || path.isEmpty
        session.listDirectory(requestingHome ? "~" : path)
    }

    private func refresh() {
        MoteHaptics.soft()
        openDirectory(session.currentDirPath)
    }

    private func icon(for entry: FfiFileEntry) -> String {
        if entry.isDir { return "folder" }
        switch (entry.name as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "webp", "gif", "heic", "heif": return "photo"
        case "swift", "rs", "ts", "tsx", "js", "py", "json", "toml", "yaml", "yml": return "chevron.left.forwardslash.chevron.right"
        case "md", "txt", "log", "csv": return "doc.text"
        case "pdf": return "doc.richtext"
        case "zip", "tar", "gz", "dmg": return "archivebox"
        default: return "doc"
        }
    }

    private func metadata(for entry: FfiFileEntry) -> String {
        if entry.isDir { return L10n.t("文件夹", "Folder") }
        let size = ByteCountFormatter.string(fromByteCount: Int64(clamping: entry.sizeBytes), countStyle: .file)
        guard entry.modifiedUnix > 0 else { return size }
        let date = Date(timeIntervalSince1970: TimeInterval(entry.modifiedUnix))
        let calendar = Calendar.current
        let timestamp: String
        if calendar.isDateInToday(date) || calendar.isDateInYesterday(date) {
            let day = calendar.isDateInToday(date) ? L10n.t("今天", "Today") : L10n.t("昨天", "Yesterday")
            timestamp = day + " " + date.formatted(date: .omitted, time: .shortened)
        } else if calendar.isDate(date, equalTo: Date(), toGranularity: .year) {
            timestamp = date.formatted(.dateTime.month().day())
        } else {
            timestamp = date.formatted(date: .abbreviated, time: .omitted)
        }
        return "\(size) · \(timestamp)"
    }
}

private struct FilePreviewScreen: View {
    let preview: FilePreviewModel
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var showDetails = false

    private var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(preview.content.count), countStyle: .file)
    }

    private var fileExtension: String { (preview.fileName as NSString).pathExtension.lowercased() }

    private var isImage: Bool {
        preview.mimeType.hasPrefix("image/") || ["heic", "heif", "tif", "tiff", "bmp"].contains(fileExtension)
    }

    private var text: String? {
        let data = preview.content
        guard !data.contains(0) else { return nil }
        if let content = String(data: data, encoding: .utf8) { return content }
        // The byte limit can split the final UTF-8 scalar. Never replace bytes
        // in the middle or put replacement characters on the clipboard.
        if preview.truncated {
            for count in 1...3 where data.count > count {
                if let prefix = String(data: data.dropLast(count), encoding: .utf8) { return prefix }
            }
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(L10n.t("返回文件", "Back to Files"))
                Text(preview.fileName)
                    .font(.system(size: 18, weight: .bold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(L10n.done) { dismiss() }
                    .font(.subheadline.bold())
                    .foregroundStyle(MoteUI.teal)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .padding(.trailing, 20)
            }
            .padding(.leading, 5)
            .padding(.bottom, 6)
            MoteUI.line.frame(height: 0.75)

            if !preview.error.isEmpty {
                ContentUnavailableView(L10n.previewFailed, systemImage: "exclamationmark.triangle",
                                       description: Text(preview.error))
            } else if isImage, let image = UIImage(data: preview.content) {
                let width = Int(image.size.width * image.scale)
                let height = Int(image.size.height * image.scale)
                metadata("\(width) × \(height) px · \(formattedSize)")
                ZoomableFileImage(image: image)
            } else if !isImage, let text {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Button { showDetails.toggle() } label: {
                            metadata(L10n.t("文本预览     ·     只读", "Text Preview     ·     Read Only"))
                        }
                        .accessibilityHint(L10n.t("查看行数与大小", "Show line count and size"))
                        if showDetails {
                            let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
                            Text("\(L10n.linesCount(lines)) · \(formattedSize)")
                                .font(.caption)
                                .foregroundStyle(MoteUI.secondary)
                                .padding(.horizontal, 20)
                                .padding(.top, 6)
                        }
                        document(text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.top, 39)
                            .padding(.bottom, 24)
                    }
                }
                copyButton(text)
            } else {
                ContentUnavailableView(
                    isImage ? L10n.previewFailed : L10n.binaryFile,
                    systemImage: isImage ? "photo" : "doc",
                    description: Text(preview.truncated ? L10n.truncatedBanner(formattedSize) :
                                        "\(formattedSize) · \(L10n.binaryFileDesc)")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(MoteUI.ink)
        .background(MoteUI.surface.ignoresSafeArea())
    }

    private func metadata(_ label: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
            if preview.truncated { Text(L10n.truncatedBanner(formattedSize)) }
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(MoteUI.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 23)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func document(_ text: String) -> some View {
        if ["md", "markdown", "txt"].contains(fileExtension) {
            let parts = text.split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            if let heading = parts.first, !heading.isEmpty, heading.count <= 80 {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: String(heading))
                        .font(.system(size: 19, weight: .bold))
                    if parts.count > 1 {
                        let body = parts[1]
                        let skipBlank = body.first?.isNewline == true
                        Text(verbatim: String(body.dropFirst(skipBlank ? 1 : 0)))
                            .font(.subheadline)
                            .lineSpacing(15)
                            .padding(.top, skipBlank ? 44 : 14)
                    }
                }
            } else {
                Text(verbatim: text).font(.subheadline).lineSpacing(15)
            }
        } else {
            Text(verbatim: text).font(.system(.footnote, design: .monospaced)).lineSpacing(4)
        }
    }

    private func copyButton(_ text: String) -> some View {
        Button {
            UIPasteboard.general.string = text
            MoteHaptics.success()
            copied = true
        } label: {
            Text(copied ? L10n.copiedText : L10n.t("复制文本", "Copy Text"))
                .font(.callout.bold())
                .foregroundStyle(MoteUI.teal)
                .frame(maxWidth: .infinity, minHeight: 54)
                .background(MoteUI.mint, in: RoundedRectangle(cornerRadius: 17))
        }
        .buttonStyle(MoteTactileButtonStyle())
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 42)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled { copied = false }
        }
    }
}

private struct ZoomableFileImage: View {
    let image: UIImage
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        GeometryReader { geometry in
            let fit = min(geometry.size.width / max(1, image.size.width),
                          geometry.size.height / max(1, image.size.height))
            let scale = fit * min(5, max(1, zoom * pinch))
            ScrollView([.horizontal, .vertical]) {
                Image(uiImage: image)
                    .resizable()
                    .frame(width: image.size.width * scale, height: image.size.height * scale)
                    .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                    .onTapGesture(count: 2) { zoom = zoom > 1 ? 1 : 2.2 }
                    .simultaneousGesture(
                        MagnifyGesture()
                            .updating($pinch) { value, state, _ in state = value.magnification }
                            .onEnded { zoom = min(5, max(1, zoom * $0.magnification)) }
                    )
            }
            .defaultScrollAnchor(.center)
        }
        .padding(20)
    }
}
#endif
