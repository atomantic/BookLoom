#if os(macOS)
import SwiftUI
import SwiftData

struct DesktopLibraryView: View {
    @State private var selectedBookID: PersistentIdentifier?
    @State private var searchText = ""
    @State private var filter: LibraryBookFilter = .all

    var body: some View {
        DesktopLibraryShelfView(searchText: $searchText, filter: $filter, selectedBookID: $selectedBookID)
    }
}

private struct DesktopLibraryShelfView: View {
    @Environment(\.modelContext) private var context
    @Environment(MemberIdentity.self) private var memberIdentity
    @Environment(ActiveClubStore.self) private var activeClubStore
    @Environment(GoodreadsImportInbox.self) private var goodreadsInbox
    @Query(sort: \BookClub.createdAt, order: .reverse) private var clubs: [BookClub]
    @Query private var filteredBooks: [LibraryBook]
    @Query private var selectedBooks: [LibraryBook]
    private let showsAllBooks: Bool

    @Binding var searchText: String
    @Binding var filter: LibraryBookFilter
    @Binding var selectedBookID: PersistentIdentifier?
    @State private var presentedSidebar: DesktopLibrarySidebar?
    @State private var pendingDeleteBook: LibraryBook?
    @State private var mutationError: LibraryMutationError?

    init(searchText: Binding<String>, filter: Binding<LibraryBookFilter>, selectedBookID: Binding<PersistentIdentifier?>) {
        _searchText = searchText
        _filter = filter
        _selectedBookID = selectedBookID
        let query = LibraryShelfQuery(filter: filter.wrappedValue, searchText: searchText.wrappedValue)
        let descriptor = query.fetchDescriptor
        _filteredBooks = Query(descriptor)
        showsAllBooks = descriptor.predicate == nil

        // Keep the selected detail live even when it falls outside the active query.
        if let id = selectedBookID.wrappedValue {
            _selectedBooks = Query(filter: #Predicate { $0.persistentModelID == id })
        } else {
            _selectedBooks = Query(filter: #Predicate { _ in false })
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            librarySidebar
                .frame(minWidth: 240, idealWidth: 340, maxWidth: 420)
                .background(BookLoomStyle.ink.opacity(0.035))

            Divider()

            Group {
                if let selectedBook {
                    LibraryBookDetailView(
                        book: selectedBook,
                        activeClub: activeClub,
                        onAddToClub: { addToClub(selectedBook) },
                        onDelete: { pendingDeleteBook = selectedBook }
                    )
                        .id(selectedBook.persistentModelID)
                } else {
                    LibraryBookEmptyState(onAddBook: { presentedSidebar = .addBook })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Fill (not exceed) the detail column. Without this the HStack reports
        // its content's *ideal* width — the 240–420pt sidebar plus the detail's
        // ~1180pt grid ideal — and NavigationSplitView sizes the column to that
        // ideal, overflowing a narrower window and clipping both edges instead
        // of letting the adaptive grid reflow to fewer columns.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .bookLoomScreenBackground()
        .navigationTitle("Shelf")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    presentedSidebar = .addBook
                } label: {
                    Label("Add Book", systemImage: "plus")
                }
            }
            ToolbarItem(placement: .automatic) {
                Button {
                    refreshShelf()
                } label: {
                    Label("Refresh Shelf", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            ToolbarItem(placement: .automatic) {
                Button(role: .destructive) {
                    if let selectedBook {
                        pendingDeleteBook = selectedBook
                    }
                } label: {
                    Label("Delete Book", systemImage: "trash")
                }
                .disabled(selectedBook == nil)
            }
        }
        .bookLoomTrailingSidebar(
            item: $presentedSidebar,
            width: 860,
            onDismiss: { presentedSidebar = nil }
        ) { sidebar in
            switch sidebar {
            case .addBook:
                AddBookComposerView(
                    mode: addBookComposerMode,
                    onCancel: { presentedSidebar = nil }
                ) { draft, action, choice in
                    let book = try saveNewBook(draft, action: action, choice: choice)
                    selectedBookID = book.persistentModelID
                }
            }
        }
        .confirmationDialog(
            pendingDeleteBook.map { "Delete \($0.displayTitle)?" } ?? "Delete book?",
            isPresented: .presence(of: $pendingDeleteBook),
            titleVisibility: .visible
        ) {
            Button("Delete from Shelf", role: .destructive) {
                confirmDeleteBook()
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteBook = nil
            }
        } message: {
            Text("This removes the book and its private shelf notes from this device and iCloud.")
        }
        .alert("Shelf Change Failed", isPresented: .presence(of: $mutationError)) {
            Button("OK") { mutationError = nil }
        } message: {
            Text(mutationError?.localizedDescription ?? "The Shelf change couldn't be saved.")
        }
        .onAppear {
            refreshShelf()
            if selectedBookID == nil {
                selectedBookID = filteredBooks.first?.persistentModelID
            }
        }
    }

    private var librarySidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            Group {
                if showsAllBooks {
                    LibrarySummaryHeader(books: filteredBooks, importCount: goodreadsInbox.pending.count)
                } else {
                    LibraryFullShelfSummary(importCount: goodreadsInbox.pending.count)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)

            LibrarySearchField(
                text: $searchText,
                placeholder: "Search personal shelf",
                clearAccessibilityLabel: "Clear shelf search"
            )
                .padding(.horizontal, 14)

            Picker("Shelf filter", selection: $filter) {
                ForEach(LibraryBookFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)

            if !goodreadsInbox.pending.isEmpty {
                PendingShelfSection(
                    pending: goodreadsInbox.pending,
                    onAddToLibrary: savePendingImportToLibrary,
                    onAddToClub: { goodreadsInbox.present($0.url) },
                    onRemove: { goodreadsInbox.remove($0.url) }
                )
                .padding(.horizontal, 14)
            }

            List(selection: $selectedBookID) {
                ForEach(filteredBooks) { book in
                    LibraryBookSidebarRow(book: book)
                        .tag(book.persistentModelID)
                        .contextMenu {
                            Button(role: .destructive) {
                                pendingDeleteBook = book
                            } label: {
                                Label("Delete from Shelf", systemImage: "trash")
                            }
                        }
                }
                .onDelete(perform: deleteBooks)
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
    }

    private var selectedBook: LibraryBook? {
        selectedBooks.first ?? filteredBooks.first
    }

    private var activeClub: BookClub? {
        activeClubStore.resolveActiveClub(from: clubs.filter { !SchemaPrimeDataCleanup.isSchemaPrime($0) })
    }

    private var addBookComposerMode: AddBookComposerMode {
        activeClub.map { .club(name: $0.name) } ?? .library
    }

    private func refreshShelf() {
        goodreadsInbox.refresh()
        goodreadsInbox.prefetchAll()
    }

    private func savePendingImportToLibrary(_ item: SharedImportInbox.PendingImport) {
        guard let candidate = item.resolvedCandidate else { return }
        do {
            let book: LibraryBook?
            if try LibraryMutationService.existingBook(matching: item, context: context) == nil {
                book = try LibraryMutationService.savePendingImport(item, context: context)
            } else {
                // Fills in whatever the Shelf copy is missing.
                book = try LibraryMutationService.saveGoodreadsImport(
                    pendingItem: item,
                    candidate: candidate,
                    saveToShelf: true,
                    destinationClubs: [],
                    asRead: false,
                    memberID: memberIdentity.memberID,
                    memberName: memberIdentity.name,
                    context: context
                )
            }
            goodreadsInbox.remove(item.url)
            selectedBookID = book?.persistentModelID
        } catch {
            presentMutationError(error)
        }
    }

    private func deleteBooks(_ offsets: IndexSet) {
        let visibleBooks = filteredBooks
        performDelete(offsets.map { visibleBooks[$0] })
    }

    private func confirmDeleteBook() {
        guard let book = pendingDeleteBook else { return }
        pendingDeleteBook = nil
        performDelete([book])
    }

    private func performDelete(_ books: [LibraryBook]) {
        let idsToDelete = Set(books.map { $0.persistentModelID })
        let nextSelection = filteredBooks
            .first { !idsToDelete.contains($0.persistentModelID) }?
            .persistentModelID
        do {
            try LibraryMutationService.delete(books, context: context)
            selectedBookID = nextSelection
        } catch {
            presentMutationError(error)
        }
    }

    private func addToClub(_ book: LibraryBook) -> ShelfClubAddOutcome {
        .adding(
            book,
            to: activeClub,
            memberID: memberIdentity.memberID,
            memberName: memberIdentity.name,
            context: context
        )
    }

    private func saveNewBook(
        _ draft: AddBookDraft,
        action: AddBookComposerAction,
        choice: AddBookShelfChoice
    ) throws -> LibraryBook {
        try LibraryMutationService.addBook(
            from: draft,
            action: action,
            activeClub: activeClub,
            memberID: memberIdentity.memberID,
            memberName: memberIdentity.name,
            context: context,
            existingChoice: choice
        )
    }

    private func presentMutationError(_ error: Error) {
        mutationError = error as? LibraryMutationError
            ?? LibraryMutationError(operation: "save your Shelf changes", underlying: error)
    }
}

private enum DesktopLibrarySidebar: String, Identifiable {
    case addBook

    var id: String { rawValue }
}

private struct LibraryFullShelfSummary: View {
    @Query private var books: [LibraryBook]
    let importCount: Int

    var body: some View {
        LibrarySummaryHeader(books: books, importCount: importCount)
    }
}

private struct LibrarySummaryHeader: View {
    let books: [LibraryBook]
    let importCount: Int

    var body: some View {
        let counts = LibraryShelfCounts(books: books)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                BrandBadge(size: 42)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Personal Shelf")
                        .font(.headline.bold())
                        .foregroundStyle(BookLoomStyle.ink)
                    Text("\(counts.total ?? 0) books · \(counts.owned) owned")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], spacing: 8) {
                LibraryStatTile(value: "\(counts.read)", label: "read", systemImage: "checkmark.seal.fill")
                LibraryStatTile(value: "\(counts.owned)", label: "owned", systemImage: "books.vertical.fill")
                LibraryStatTile(value: "\(counts.wishlist)", label: "wishlist", systemImage: "star.fill")
                LibraryStatTile(value: "\(counts.signed ?? 0)", label: "signed", systemImage: "signature")
                LibraryStatTile(value: "\(counts.loaned)", label: "loaned", systemImage: "arrowshape.turn.up.right.fill")
                LibraryStatTile(value: "\(counts.gifts ?? 0)", label: "gifts", systemImage: "gift.fill")
                LibraryStatTile(value: "\(importCount)", label: "imports", systemImage: "tray.full.fill")
            }
        }
        .bookLoomCard(padding: 12)
    }
}

private struct LibraryStatTile: View {
    let value: String
    let label: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: systemImage)
                .foregroundStyle(BookLoomStyle.indigo)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 0) {
                Text(value)
                    .font(.headline.bold())
                    .foregroundStyle(BookLoomStyle.ink)
                Text(label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(BookLoomStyle.indigo.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct PendingShelfSection: View {
    let pending: [SharedImportInbox.PendingImport]
    let onAddToLibrary: (SharedImportInbox.PendingImport) -> Void
    let onAddToClub: (SharedImportInbox.PendingImport) -> Void
    let onRemove: (SharedImportInbox.PendingImport) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "Imports", detail: "\(pending.count)")

            ForEach(pending.prefix(3)) { item in
                PendingShelfRow(
                    item: item,
                    onAddToLibrary: { onAddToLibrary(item) },
                    onAddToClub: { onAddToClub(item) },
                    onRemove: { onRemove(item) }
                )
            }
        }
        .bookLoomCard(padding: 10)
    }
}

private struct PendingShelfRow: View {
    let item: SharedImportInbox.PendingImport
    let onAddToLibrary: () -> Void
    let onAddToClub: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            BookCoverTile(
                title: item.displayTitle ?? "Book",
                author: item.displayAuthor ?? "",
                coverURL: item.coverURL,
                width: 38,
                height: 54
            )

            VStack(alignment: .leading, spacing: 6) {
                if item.hasResolvedMetadata {
                    summary
                } else {
                    // The sheet fetches the details itself.
                    Button(action: onAddToClub) { summary.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .bookLoomPointerCursor()
                }

                HStack(spacing: 6) {
                    Button(action: onAddToLibrary) {
                        Label("Save to Shelf", systemImage: "books.vertical.fill")
                    }
                    .disabled(item.resolvedCandidate == nil)
                    Button(action: onAddToClub) {
                        Label("Add to Club", systemImage: "person.2.fill")
                    }
                    Button(role: .destructive, action: onRemove) {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Discard import")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .labelStyle(.iconOnly)
            }

            Spacer(minLength: 0)
        }
        .padding(8)
        .background(BookLoomStyle.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.displayTitle ?? item.url.lastPathComponent)
                .font(.caption.weight(.semibold))
                .foregroundStyle(BookLoomStyle.ink)
                .lineLimit(2)
            if let author = item.displayAuthor {
                Text(author)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !item.hasResolvedMetadata {
                ImportDetailsStatusText(url: item.url)
            }
        }
    }
}

private struct LibraryBookSidebarRow: View {
    @Bindable var book: LibraryBook

    var body: some View {
        HStack(spacing: 10) {
            BookCoverTile(
                title: book.displayTitle,
                author: book.displayAuthor,
                coverURL: book.coverImageURL,
                width: 44,
                height: 62
            )

            VStack(alignment: .leading, spacing: 5) {
                Text(book.displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(BookLoomStyle.ink)
                    .lineLimit(2)
                if !book.displayAuthor.isEmpty {
                    Text(book.displayAuthor)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                LibraryBadgeLine(badges: book.ownershipBadges)
            }
        }
        .padding(.vertical, 4)
    }
}

#endif
