import AppKit
import QuickLookThumbnailing

/// Finder thumbnails for .turmite documents: the machine, actually run —
/// a budgeted engine run of the document's rule and initial condition,
/// rendered like the Library's cards.
final class ThumbnailProvider: QLThumbnailProvider {
    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        do {
            let pixelSide = Int(
                min(request.maximumSize.width, request.maximumSize.height) * request.scale)
            let output = try ExperimentRender.render(
                fileURL: request.fileURL, maxSide: max(64, pixelSide), budgetSeconds: 0.25)
            let image = output.image
            let background = output.background
            // Scale-factor fit inside the request box (correct for
            // non-square boxes), then clamp to minimumSize — the reply's
            // contract — letterboxing the draw on the paper background.
            let fit = min(
                request.maximumSize.width / CGFloat(image.width),
                request.maximumSize.height / CGFloat(image.height))
            let drawSize = CGSize(
                width: CGFloat(image.width) * fit, height: CGFloat(image.height) * fit)
            let size = CGSize(
                width: min(max(drawSize.width, request.minimumSize.width), request.maximumSize.width),
                height: min(max(drawSize.height, request.minimumSize.height), request.maximumSize.height))
            handler(
                QLThumbnailReply(contextSize: size) {
                    guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
                    ctx.setFillColor(CGColor(srgbRed: CGFloat(background.x), green: CGFloat(background.y),
                        blue: CGFloat(background.z), alpha: 1))
                    ctx.fill(CGRect(origin: .zero, size: size))
                    ctx.interpolationQuality = .none
                    ctx.draw(
                        image,
                        in: CGRect(
                            x: (size.width - drawSize.width) / 2,
                            y: (size.height - drawSize.height) / 2,
                            width: drawSize.width, height: drawSize.height))
                    return true
                }, nil)
        } catch {
            handler(nil, error)
        }
    }
}
