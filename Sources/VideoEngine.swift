import Foundation
import Combine
import AVFoundation
import CoreMedia
import CoreVideo
import CoreImage
import UIKit
import Photos

// MARK: - Данные инструкции для кастомного композитора

struct SegmentRenderInfo {
    let trackID: CMPersistentTrackID
    let preferredTransform: CGAffineTransform
    let filter: VideoFilter
    let colorCorrection: ColorCorrection
    let zoom: Double
}

struct SegmentLayout {
    let start: CMTime
    let end: CMTime
    let overlapIn: CMTime
    let overlapOut: CMTime
}

final class ClipCutInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing: Bool = false
    let containsTweening: Bool = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid

    let outgoing: SegmentRenderInfo
    let incoming: SegmentRenderInfo?
    let transition: TransitionType
    let textOverlays: [TextOverlayItem]
    let renderSize: CGSize

    init(
        timeRange: CMTimeRange,
        outgoing: SegmentRenderInfo,
        incoming: SegmentRenderInfo? = nil,
        transition: TransitionType = .none,
        textOverlays: [TextOverlayItem],
        renderSize: CGSize
    ) {
        self.timeRange = timeRange
        self.outgoing = outgoing
        self.incoming = incoming
        self.transition = transition
        self.textOverlays = textOverlays
        self.renderSize = renderSize
        if let incoming {
            self.requiredSourceTrackIDs = [
                NSNumber(value: outgoing.trackID),
                NSNumber(value: incoming.trackID)
            ]
        } else {
            self.requiredSourceTrackIDs = [NSNumber(value: outgoing.trackID)]
        }
        super.init()
    }
}

// MARK: - Двухдорожечный GPU-композитор (фильтры, цветокоррекция, переходы, текст)

final class ClipCutCompositor: NSObject, AVVideoCompositing {
    private let renderQueue = DispatchQueue(label: "com.local.clipcut.compositor", qos: .userInteractive)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var textCache: [String: CIImage] = [:]

    var sourcePixelBufferAttributes: [String: Any]? {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }

    var requiredPixelBufferAttributesForRenderContext: [String: Any] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func cancelAllPendingVideoCompositionRequests() {
        renderQueue.sync {}
    }

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        renderQueue.async { [weak self] in
            guard let self else {
                request.finish(with: NSError(domain: "ClipCut", code: -1, userInfo: nil))
                return
            }

            guard let instruction = request.videoCompositionInstruction as? ClipCutInstruction,
                  let outputBuffer = request.renderContext.newPixelBuffer() else {
                request.finish(with: NSError(
                    domain: "ClipCut",
                    code: 10,
                    userInfo: [NSLocalizedDescriptionKey: "Не удалось выделить кадр"]
                ))
                return
            }

            let targetBounds = CGRect(origin: .zero, size: instruction.renderSize)
            let blackBG = CIImage(color: .black).cropped(to: targetBounds)

            var composed = blackBG

            let outBuffer = request.sourceFrame(byTrackID: instruction.outgoing.trackID)
            let outImage = outBuffer.map {
                self.prepareFrame(buffer: $0, info: instruction.outgoing, targetSize: instruction.renderSize)
            }

            if let incoming = instruction.incoming, instruction.transition != .none {
                let inBuffer = request.sourceFrame(byTrackID: incoming.trackID)
                let inImage = inBuffer.map {
                    self.prepareFrame(buffer: $0, info: incoming, targetSize: instruction.renderSize)
                }

                let startSec = instruction.timeRange.start.seconds
                let durSec = max(0.001, instruction.timeRange.duration.seconds)
                let rawProgress = max(0.0, min(1.0, (request.compositionTime.seconds - startSec) / durSec))

                if let from = outImage, let to = inImage {
                    composed = self.applyTransition(
                        type: instruction.transition,
                        from: from,
                        to: to,
                        progress: rawProgress,
                        bounds: targetBounds
                    )
                } else {
                    composed = inImage ?? outImage ?? blackBG
                }
            } else {
                composed = outImage ?? blackBG
            }

            let currentSec = request.compositionTime.seconds
            for item in instruction.textOverlays {
                if currentSec >= item.startTime && currentSec <= item.startTime + item.duration {
                    let sprite = self.textImage(for: item, canvasSize: instruction.renderSize)
                    let x = (instruction.renderSize.width - sprite.extent.width) / 2.0
                    let y = instruction.renderSize.height * item.yPosition - sprite.extent.height / 2.0
                    let positioned = sprite.transformed(by: CGAffineTransform(translationX: x, y: y))
                    composed = positioned.composited(over: composed)
                }
            }

            let finalImage = composed.cropped(to: targetBounds)
            self.ciContext.render(finalImage, to: outputBuffer, bounds: targetBounds, colorSpace: self.colorSpace)
            request.finish(withComposedVideoFrame: outputBuffer)
        }
    }

    private func prepareFrame(buffer: CVPixelBuffer, info: SegmentRenderInfo, targetSize: CGSize) -> CIImage {
        var img = CIImage(cvPixelBuffer: buffer)
        let originShift = CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY)
        img = img.transformed(by: originShift)

        // Корректный поворот из координат AVFoundation (y-down) в Core Image (y-up)
        let rawExtent = img.extent
        let normalizedBounds = CGRect(origin: .zero, size: rawExtent.size).applying(info.preferredTransform)
        let flipIn = CGAffineTransform(translationX: 0, y: rawExtent.height).scaledBy(x: 1, y: -1)
        let shiftToZero = CGAffineTransform(translationX: -normalizedBounds.minX, y: -normalizedBounds.minY)
        let flipOut = CGAffineTransform(translationX: 0, y: normalizedBounds.height).scaledBy(x: 1, y: -1)
        let orientationTransform = flipIn
            .concatenating(info.preferredTransform)
            .concatenating(shiftToZero)
            .concatenating(flipOut)
        img = img.transformed(by: orientationTransform)

        // Aspect-fill в размер холста (для плавных slide-переходов без чёрных полос)
        let srcW = max(1, img.extent.width)
        let srcH = max(1, img.extent.height)
        let fillScale = max(targetSize.width / srcW, targetSize.height / srcH)
        let totalScale = fillScale * max(1.0, info.zoom)

        let scaledW = srcW * totalScale
        let scaledH = srcH * totalScale
        let offsetX = (targetSize.width - scaledW) / 2.0 - img.extent.minX * totalScale
        let offsetY = (targetSize.height - scaledH) / 2.0 - img.extent.minY * totalScale
        img = img.transformed(
            by: CGAffineTransform(scaleX: totalScale, y: totalScale)
                .concatenating(CGAffineTransform(translationX: offsetX, y: offsetY))
        )

        let targetBounds = CGRect(origin: .zero, size: targetSize)
        img = img.cropped(to: targetBounds)

        if info.filter != .none {
            img = info.filter.apply(to: img)
        }
        if !info.colorCorrection.isDefault {
            img = info.colorCorrection.apply(to: img)
        }

        return img.cropped(to: targetBounds)
    }

    private func applyTransition(
        type: TransitionType,
        from: CIImage,
        to: CIImage,
        progress: Double,
        bounds: CGRect
    ) -> CIImage {
        let blackBG = CIImage(color: .black).cropped(to: bounds)

        switch type {
        case .none:
            return to

        case .fade:
            if progress < 0.5 {
                let alpha = 1.0 - (progress * 2.0)
                return applyingOpacity(alpha, to: from).composited(over: blackBG)
            } else {
                let alpha = (progress - 0.5) * 2.0
                return applyingOpacity(alpha, to: to).composited(over: blackBG)
            }

        case .dissolve:
            guard let f = CIFilter(name: "CIDissolveTransition") else { return to }
            f.setValue(from, forKey: kCIInputImageKey)
            f.setValue(to, forKey: kCIInputTargetImageKey)
            f.setValue(progress, forKey: kCIInputTimeKey)
            return f.outputImage?.cropped(to: bounds) ?? to

        case .slideLeft:
            let eased = progress * progress * (3.0 - 2.0 * progress)
            let w = bounds.width
            let outMoved = from.transformed(by: CGAffineTransform(
