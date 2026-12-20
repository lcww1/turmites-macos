import AppKit
import QuickLookUI

/// Spacebar Quick Look for .turmite documents: a large budgeted render
/// with the document's name and rule as the window title.
final class PreviewProvider: QLPreviewProvider, QLPreviewingController {
    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        let output = try ExperimentRender.render(
            fileURL: request.fileURL, maxSide: 1_600, budgetSeconds: 0.6)
        let image = output.image
        let title = output.title
        let size = CGSize(width: image.width, height: image.height)
        let reply = QLPreviewReply(contextSize: size, isBitmap: true) { context, reply in
            reply.title = title
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(origin: .zero, size: size))
        }
        return reply
    }
}
