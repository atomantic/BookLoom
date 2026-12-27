import SwiftUI

struct BookCoverTile: View {
    let title: String
    let author: String
    var coverURL: URL? = nil
    var width: CGFloat = 58
    var height: CGFloat = 78

    private var thumbnail = CoverThumbnail(maxPixelSize: 400)

    init(title: String, author: String, coverURL: URL? = nil, width: CGFloat = 58, height: CGFloat = 78) {
        self.title = title
        self.author = author
        self.coverURL = coverURL
        self.width = width
        self.height = height
    }

    var body: some View {
        let coverImage = thumbnail.image(for: coverURL)
        ZStack(alignment: .bottomLeading) {
            if let coverImage {
                coverImage
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder
                VStack(alignment: .leading, spacing: 4) {
                    Text(initials)
                        .font(.system(size: width > 80 ? 26 : 18, weight: .bold, design: .serif))
                        .foregroundStyle(.white)
                        .minimumScaleFactor(0.8)
                        .lineLimit(1)
                    if !author.isEmpty {
                        Text(author)
                            .font(.system(size: width > 80 ? 9 : 7, weight: .medium))
                            .minimumScaleFactor(0.8)
                            .lineLimit(2)
                            .foregroundStyle(.white.opacity(0.78))
                    }
                }
                .padding(width > 80 ? 12 : 8)
                // The cover art is a fixed-size thumbnail; cap Dynamic Type so the
                // placeholder text can't overflow the frame at accessibility sizes.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.white.opacity(0.35), lineWidth: 1)
        }
        .shadow(color: BookLoomStyle.ink.opacity(0.12), radius: 6, y: 3)
        .accessibilityLabel(title.isEmpty ? "Untitled book" : title)
        .task(id: coverURL) {
            await thumbnail.load(for: coverURL)
        }
    }

    private var placeholder: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(
                LinearGradient(
                    colors: coverColors,
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(.black.opacity(0.10))
                    .frame(width: 6)
            }
    }

    private var initials: String {
        let words = title
            .split(separator: " ")
            .prefix(2)
            .compactMap(\.first)
        let result = String(words).uppercased()
        return result.isEmpty ? "PL" : result
    }

    private var coverColors: [Color] {
        let palettes: [[Color]] = [
            [BookLoomStyle.indigo, BookLoomStyle.plum],
            [BookLoomStyle.sage, BookLoomStyle.indigo],
            [BookLoomStyle.coral, BookLoomStyle.gold],
            [BookLoomStyle.plum, BookLoomStyle.coral]
        ]
        let index = abs(title.hashValue) % palettes.count
        return palettes[index]
    }
}

struct BookCoverZoomView: View {
    let title: String
    let author: String
    var coverURL: URL? = nil
    let onDismiss: () -> Void

    private var thumbnail = CoverThumbnail(maxPixelSize: 900)

    init(title: String, author: String, coverURL: URL? = nil, onDismiss: @escaping () -> Void) {
        self.title = title
        self.author = author
        self.coverURL = coverURL
        self.onDismiss = onDismiss
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topTrailing) {
                Color.black
                    .ignoresSafeArea()

                VStack(spacing: 18) {
                    Spacer(minLength: 28)

                    enlargedCover(in: proxy.size)

                    VStack(spacing: 4) {
                        Text(title.isEmpty ? "Untitled book" : title)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)

                        if !author.isEmpty {
                            Text(author)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white.opacity(0.74))
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                        }
                    }
                    .padding(.horizontal, 24)

                    Spacer(minLength: 28)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close cover")
                .padding(18)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onDismiss)
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 560)
        #endif
        .accessibilityLabel("Enlarged cover for \(title.isEmpty ? "Untitled book" : title)")
        .task(id: coverURL) {
            await thumbnail.load(for: coverURL)
        }
    }

    @ViewBuilder
    private func enlargedCover(in size: CGSize) -> some View {
        let availableWidth = max(size.width - 48, 180)
        let availableHeight = max(size.height - 160, 240)
        let coverWidth = min(availableWidth, availableHeight * 0.68, 440)
        let coverHeight = min(availableHeight, coverWidth * 1.48)

        if let coverImage = thumbnail.image(for: coverURL) {
            coverFrame(
                coverImage
                    .resizable()
                    .scaledToFit(),
                width: coverWidth,
                height: coverHeight
            )
        } else {
            placeholderCover(width: coverWidth, height: coverHeight)
        }
    }

    private func coverFrame<Content: View>(_ content: Content, width: CGFloat, height: CGFloat) -> some View {
        content
            .frame(maxWidth: width, maxHeight: height)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(.white.opacity(0.24), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.46), radius: 24, y: 14)
            .accessibilityHidden(true)
    }

    private func placeholderCover(width: CGFloat, height: CGFloat) -> some View {
        BookCoverTile(
            title: title,
            author: author,
            coverURL: nil,
            width: width,
            height: height
        )
        .shadow(color: .black.opacity(0.46), radius: 24, y: 14)
        .accessibilityHidden(true)
    }
}

/// Keep the thumbnail for a mounted view even if the shared cache evicts it.
@MainActor
private struct CoverThumbnail: DynamicProperty {
    let maxPixelSize: CGFloat
    @State private var loaded: (url: URL, image: Image)?

    func image(for url: URL?) -> Image? {
        guard let url else { return nil }
        if let loaded, loaded.url == url { return loaded.image }
        return BookCoverCache.shared.cachedThumbnail(for: url, maxPixelSize: maxPixelSize)
            .map { Image(decorative: $0, scale: 1) }
    }

    func load(for url: URL?) async {
        guard let url else {
            loaded = nil
            return
        }
        // Memory hits render synchronously and never enter the async cache path.
        if let image = image(for: url) {
            loaded = (url, image)
            return
        }
        let image = await BookCoverCache.shared.thumbnail(for: url, maxPixelSize: maxPixelSize)
        guard !Task.isCancelled else { return }
        loaded = image.map { (url, Image(decorative: $0, scale: 1)) }
    }
}
