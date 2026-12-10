import Cocoa
import VisionKit

/// Seam for on-device Live Text inside `EditorWindow`, so unit tests and
/// previews can swap in inert or fake implementations without invoking VisionKit.
@MainActor
protocol EditorLiveText: AnyObject {
    var isSupported: Bool { get }
    var overlayView: NSView { get }
    func attach(to contentView: NSView, image: NSImage)
    func setEnabled(_ enabled: Bool)
    func stop()
}

/// On-device VisionKit Live Text overlay for `EditorWindow`.
@MainActor
final class VisionKitLiveText: NSObject, EditorLiveText, ImageAnalysisOverlayViewDelegate {
    private let analysisOverlay = ImageAnalysisOverlayView()
    private let analyzer: ImageAnalyzer
    private weak var targetContentView: NSView?
    private var analysisTask: Task<Void, Never>?
    private var isEnabled = false

    var isSupported: Bool { ImageAnalyzer.isSupported }
    var overlayView: NSView { analysisOverlay }

    init(analyzer: ImageAnalyzer = ImageAnalyzer()) {
        self.analyzer = analyzer
        super.init()
        analysisOverlay.delegate = self
        analysisOverlay.preferredInteractionTypes = []
        analysisOverlay.isHidden = true
    }

    deinit {
        analysisTask?.cancel()
    }

    func attach(to contentView: NSView, image: NSImage) {
        targetContentView = contentView
        analysisOverlay.setContentsRectNeedsUpdate()
        guard isSupported else { return }

        analysisTask?.cancel()
        let analyzer = self.analyzer
        let configuration = ImageAnalyzer.Configuration([.text])
        let runAnalysis: @MainActor () async throws -> ImageAnalysis
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            runAnalysis = { try await analyzer.analyze(cgImage, orientation: .up, configuration: configuration) }
        } else {
            runAnalysis = { try await analyzer.analyze(image, orientation: .up, configuration: configuration) }
        }
        analysisTask = Task { [weak self] in
            do {
                let analysis = try await runAnalysis()
                guard !Task.isCancelled, let self else { return }
                self.analysisOverlay.analysis = analysis
                self.analysisOverlay.setContentsRectNeedsUpdate()
            } catch is CancellationError {
                return
            } catch {
                Log.capture.error("Live Text analysis failed (code \((error as NSError).code)): \(error.localizedDescription)")
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        let active = enabled && isSupported
        isEnabled = active
        if active {
            analysisOverlay.isHidden = false
            analysisOverlay.preferredInteractionTypes = .automaticTextOnly
            analysisOverlay.setContentsRectNeedsUpdate()
        } else {
            analysisOverlay.resetSelection()
            analysisOverlay.selectableItemsHighlighted = false
            analysisOverlay.preferredInteractionTypes = []
            analysisOverlay.isHidden = true
        }
    }

    func stop() {
        analysisTask?.cancel()
        analysisTask = nil
        setEnabled(false)
        analysisOverlay.analysis = nil
    }

    // MARK: - ImageAnalysisOverlayViewDelegate

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    func contentView(for overlayView: ImageAnalysisOverlayView) -> NSView? {
        targetContentView
    }

    func overlayView(
        _ overlayView: ImageAnalysisOverlayView,
        shouldBeginAt point: CGPoint,
        forAnalysisType analysisType: ImageAnalysisOverlayView.InteractionTypes
    ) -> Bool {
        isEnabled
    }
}
