import ImageIO
import SwiftUI
import UIKit

/// Page images are big (a few thousand pixels a side); decoding them whole
/// costs ~35 MB each. They are read at the size they are shown instead.
actor PageImageLoader {
    static let shared = PageImageLoader()

    private let cache = NSCache<NSString, UIImage>()

    init() {
        cache.countLimit = 24
    }

    /// The image at `url`, its longer side no more than `maxPixels`.
    func image(at url: URL, maxPixels: Int) -> UIImage? {
        let key = "\(url.path)#\(maxPixels)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard maxPixels > 0,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = UIImage(cgImage: cgImage)
        cache.setObject(image, forKey: key)
        return image
    }
}

/// One page of a score, loaded at the size it is shown.
struct PageImage: View {
    let url: URL
    /// The size it is laid out at, in points.
    let size: CGSize

    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    private var maxPixels: Int {
        Int((max(size.width, size.height) * displayScale).rounded(.up))
    }

    var body: some View {
        ZStack {
            // Sheet music stays black on white, in dark mode too.
            Color.white
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
            } else {
                ProgressView()
                    .tint(.gray)
            }
        }
        .task(id: "\(url.path)#\(maxPixels)") {
            image = await PageImageLoader.shared.image(at: url, maxPixels: maxPixels)
        }
    }
}
