import SwiftUI
import SwiftData
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

private enum ManualCoverPickResult: Sendable {
    case readFailed
    case processingFailed
    case processed(Data)
}

/// Cross-platform "Upload Cover" / "Reset Cover" controls for a book entry
/// whose cover URL is editable. Uses PhotosPicker on iOS (no Files-app
/// detour, no photos-library permission required) and a `fileImporter`
/// sheet on macOS.
struct ManualCoverPicker: View {
    let identifier: String
    /// Current cover URL string on the entry, used to detect whether a
    /// manual cover is already in place so we can offer "Reset" instead of
    /// just "Upload".
    let currentCoverURL: String
    let onCoverChange: (String) -> Void

    @Environment(\.modelContext) private var context
    @State private var isProcessing = false
    @State private var errorMessage: String?
    #if os(iOS)
    @State private var photoSelection: PhotosPickerItem?
    #else
    @State private var showingFilePicker = false
    #endif

    private var hasManualCover: Bool {
        guard let url = URL(string: currentCoverURL.trimmed) else { return false }
        return BookCoverCache.isManualCoverURL(url)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                uploadButton
                if hasManualCover {
                    resetButton
                }
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(BookLoomStyle.coral)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        #if os(iOS)
        .onChange(of: photoSelection) { _, newItem in
            guard let newItem else { return }
            handlePhotoPick(newItem)
        }
        #else
        .fileImporter(
            isPresented: $showingFilePicker,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            handleFileImport(result)
        }
        #endif
    }

    private var uploadButton: some View {
        // Resolve the label's values here, in the view's main-actor context,
        // rather than inside the picker's @Sendable label closure — reading the
        // main-actor-isolated state from that closure is rejected under strict
        // concurrency. The closure then only captures Sendable String values.
        let title = uploadTitle
        let symbol = isProcessing
            ? "hourglass"
            : (hasManualCover ? "photo.on.rectangle" : "photo.badge.plus")
        let processing = isProcessing
        #if os(iOS)
        return PhotosPicker(
            selection: $photoSelection,
            matching: .images,
            photoLibrary: .shared()
        ) {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.semibold))
        }
        .buttonStyle(.bordered)
        .disabled(processing)
        #else
        return Button {
            showingFilePicker = true
        } label: {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.semibold))
        }
        .buttonStyle(.bordered)
        .disabled(processing)
        #endif
    }

    private var uploadTitle: String {
        if isProcessing {
            return "Saving..."
        }
        return hasManualCover ? "Replace Cover" : "Upload Cover"
    }

    private var resetButton: some View {
        Button(role: .destructive) {
            resetManualCover()
        } label: {
            Label("Reset Cover", systemImage: "arrow.uturn.backward.circle")
                .font(.caption.weight(.semibold))
        }
        .buttonStyle(.bordered)
        .disabled(isProcessing)
    }

    #if os(iOS)
    private func handlePhotoPick(_ item: PhotosPickerItem) {
        isProcessing = true
        errorMessage = nil
        Task {
            let bytes = try? await item.loadTransferable(type: Data.self)
            await applyPickedBytes(bytes)
            photoSelection = nil
        }
    }
    #else
    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let pickedURL = urls.first else { return }
            isProcessing = true
            errorMessage = nil
            Task {
                let processed = await Task.detached(priority: .userInitiated) {
                    Self.readAndCompressSecurityScoped(pickedURL)
                }.value
                await applyPickResult(processed)
            }
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

    private nonisolated static func readAndCompressSecurityScoped(_ url: URL) -> ManualCoverPickResult {
        let didStart = url.startAccessingSecurityScopedResource()
        defer {
            if didStart { url.stopAccessingSecurityScopedResource() }
        }
        guard let bytes = try? Data(contentsOf: url) else { return .readFailed }
        guard let processed = ManualCoverProcessing.compress(bytes) else { return .processingFailed }
        return .processed(processed)
    }
    #endif

    private func applyPickedBytes(_ bytes: Data?) async {
        guard let raw = bytes else {
            await applyPickResult(.readFailed)
            return
        }
        let processed = await Task.detached(priority: .userInitiated) {
            ManualCoverProcessing.compress(raw)
        }.value
        guard let processed else {
            await applyPickResult(.processingFailed)
            return
        }
        await applyPickResult(.processed(processed))
    }

    private func applyPickResult(_ result: ManualCoverPickResult) async {
        switch result {
        case .readFailed:
            errorMessage = "Couldn't read that image. Try a different file."
            isProcessing = false
            return
        case .processingFailed:
            errorMessage = "Image is too large or unsupported. Pick a smaller image."
            isProcessing = false
            return
        case .processed(let processed):
            BookCoverCache.beginUpload(identifier: identifier)
            defer { BookCoverCache.endUpload(identifier: identifier, in: context) }
            let stored = await BookCoverCache.shared.storeManual(data: processed, identifier: identifier)
            isProcessing = false
            guard let stored else {
                errorMessage = "Couldn't save the cover. Free up some storage and try again."
                return
            }
            onCoverChange(stored.absoluteString)
        }
    }

    private func resetManualCover() {
        // The owner removes the file once the change is saved and nothing
        // else (a club or Shelf copy) still references it.
        onCoverChange("")
        errorMessage = nil
    }
}
