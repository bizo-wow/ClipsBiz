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
            let outMoved = from.transformed(by: CGAffineTransform(translationX: -w * eased, y: 0))
            let inMoved = to.transformed(by: CGAffineTransform(translationX: w * (1.0 - eased), y: 0))
            return inMoved.composited(over: outMoved.composited(over: blackBG)).cropped(to: bounds)

        case .slideRight:
            let eased = progress * progress * (3.0 - 2.0 * progress)
            let w = bounds.width
            let outMoved = from.transformed(by: CGAffineTransform(translationX: w * eased, y: 0))
            let inMoved = to.transformed(by: CGAffineTransform(translationX: -w * (1.0 - eased), y: 0))
            return inMoved.composited(over: outMoved.composited(over: blackBG)).cropped(to: bounds)
        }
    }

    private func applyingOpacity(_ opacity: Double, to image: CIImage) -> CIImage {
        let clamped = max(0.0, min(1.0, opacity))
        guard clamped < 0.999, let f = CIFilter(name: "CIColorMatrix") else { return image }
        f.setValue(image, forKey: kCIInputImageKey)
        f.setValue(CIVector(x: 0, y: 0, z: 0, w: CGFloat(clamped)), forKey: "inputAVector")
        return f.outputImage ?? image
    }

    private func textImage(for item: TextOverlayItem, canvasSize: CGSize) -> CIImage {
        let key = "\(item.id.uuidString)|\(item.text)|\(item.fontSize)|\(Int(canvasSize.width))"
        if let cached = textCache[key] { return cached }

        let scaleFactor = canvasSize.width / 1080.0
        let font = UIFont.boldSystemFont(ofSize: CGFloat(item.fontSize) * scaleFactor)
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.9)
        shadow.shadowBlurRadius = 8 * scaleFactor
        shadow.shadowOffset = CGSize(width: 0, height: 3 * scaleFactor)

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.white,
            .shadow: shadow,
            .paragraphStyle: paragraph
        ]

        let maxWidth = canvasSize.width * 0.88
        let nsText = item.text as NSString
        let bounding = nsText.boundingRect(
            with: CGSize(width: maxWidth, height: canvasSize.height * 0.4),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs,
            context: nil
        )
        let pad: CGFloat = 16 * scaleFactor
        let imgSize = CGSize(width: ceil(bounding.width) + pad * 2, height: ceil(bounding.height) + pad * 2)

        let renderer = UIGraphicsImageRenderer(size: imgSize)
        let uiImage = renderer.image { _ in
            nsText.draw(
                in: CGRect(x: pad, y: pad, width: bounding.width, height: bounding.height),
                withAttributes: attrs
            )
        }
        let ci = CIImage(image: uiImage) ?? CIImage.empty()
        if textCache.count > 40 { textCache.removeAll() }
        textCache[key] = ci
        return ci
    }
}

// MARK: - Основной видеодвижок

@MainActor
final class VideoEngine: ObservableObject {
    @Published var clips: [TimelineClip] = []
    @Published var selectedClipID: UUID?
    @Published var textOverlays: [TextOverlayItem] = []
    @Published var audioURL: URL?
    @Published var audioVolume: Float = 0.6

    let player = AVPlayer()
    @Published var currentTime: Double = 0
    @Published var totalDuration: Double = 0
    @Published var isPlaying = false
    @Published var isExporting = false
    @Published var exportProgress: Double = 0
    @Published var statusMessage: String?

    nonisolated(unsafe) private var timeObserver: Any?

    init() {
        setupTimeObserver()
    }

    deinit {
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
        }
    }

    private func setupTimeObserver() {
        let interval = CMTime(seconds: 1.0 / 30.0, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentTime = max(0, time.seconds)
                if self.totalDuration > 0 && self.currentTime >= self.totalDuration - 0.05 && self.isPlaying {
                    self.player.pause()
                    self.isPlaying = false
                }
            }
        }
    }

    var selectedClipIndex: Int? {
        guard let id = selectedClipID else { return nil }
        return clips.firstIndex(where: { $0.id == id })
    }

    var selectedClip: TimelineClip? {
        guard let idx = selectedClipIndex else { return nil }
        return clips[idx]
    }

    /// Точный расчёт меток времени и перекрытий переходов в CMTime (без разрывов между инструкциями)
    func timelineLayoutCM() -> [SegmentLayout] {
        var result: [SegmentLayout] = []
        var cursor = CMTime.zero
        let timescale: CMTimeScale = 600
        let minOverlap = CMTime(seconds: 0.05, preferredTimescale: timescale)

        for i in clips.indices {
            let clip = clips[i]
            let overlapIn = i > 0 ? result[i - 1].overlapOut : .zero
            let rawStart = cursor - overlapIn
            let start = rawStart > .zero ? rawStart : .zero
            let dur = CMTime(seconds: clip.timelineDuration, preferredTimescale: timescale)
            let end = start + dur

            var overlapOut = CMTime.zero
            if i < clips.count - 1 && clip.transitionOut != .none {
                let next = clips[i + 1]
                let requested = CMTime(seconds: clip.transitionDuration, preferredTimescale: timescale)
                let maxThis = CMTime(seconds: clip.timelineDuration * 0.45, preferredTimescale: timescale)
                let maxNext = CMTime(seconds: next.timelineDuration * 0.45, preferredTimescale: timescale)
                let clamped = min(requested, min(maxThis, maxNext))
                if clamped > minOverlap {
                    overlapOut = clamped
                }
            }

            result.append(SegmentLayout(start: start, end: end, overlapIn: overlapIn, overlapOut: overlapOut))
            cursor = end
        }
        return result
    }

    private func computeTotalDuration() -> Double {
        timelineLayoutCM().last?.end.seconds ?? 0
    }

    func addVideo(url: URL) async {
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            let seconds = max(0.2, duration.seconds)
            let clip = TimelineClip(id: UUID(), url: url, sourceStart: 0, sourceEnd: seconds)
            clips.append(clip)
            selectedClipID = clip.id
            await rebuildPreview(seekTo: currentTime)
        } catch {
            statusMessage = "Ошибка загрузки видео: \(error.localizedDescription)"
        }
    }

    func splitSelectedClipAtPlayhead() async {
        guard !clips.isEmpty else { return }
        let layout = timelineLayoutCM()
        for (idx, clip) in clips.enumerated() {
            let segStart = layout[idx].start.seconds
            let segEnd = layout[idx].end.seconds
            if currentTime > segStart + 0.15 && currentTime < segEnd - 0.15 {
                let offsetSource = (currentTime - segStart) * clip.speed
                let splitPoint = clip.sourceStart + offsetSource
                var left = clip
                left.sourceEnd = splitPoint
                left.transitionOut = .none
                var right = clip
                right.id = UUID()
                right.sourceStart = splitPoint
                clips.replaceSubrange(idx...idx, with: [left, right])
                selectedClipID = right.id
                await rebuildPreview(seekTo: currentTime)
                return
            }
        }
        statusMessage = "Поставь ползунок внутрь клипа (отступ минимум 0.15с от края)."
    }

    func deleteSelectedClip() async {
        guard let idx = selectedClipIndex else { return }
        clips.remove(at: idx)
        selectedClipID = clips.indices.contains(idx) ? clips[idx].id : clips.last?.id
        let newTime = min(currentTime, max(0, computeTotalDuration() - 0.05))
        await rebuildPreview(seekTo: newTime)
    }

    func updateSelected(_ transform: (inout TimelineClip) -> Void) async {
        guard let idx = selectedClipIndex else { return }
        transform(&clips[idx])
        await rebuildPreview(seekTo: currentTime)
    }

    func togglePlay() {
        guard totalDuration > 0 else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if currentTime >= totalDuration - 0.1 {
                seek(to: 0)
            }
            player.play()
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(seconds, max(0, totalDuration)))
        currentTime = clamped
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: - Сборка композиции (2 чередующиеся дорожки + переходы + аудио-кроссфейд)

    func buildComposition(
        renderSize: CGSize,
        fps: Int32
    ) async throws -> (AVMutableComposition, AVMutableVideoComposition, AVMutableAudioMix?, Double) {
        let composition = AVMutableComposition()
        guard let videoTrackA = composition.addMutableTrack(withMediaType: .video, preferredTrackID: 1),
              let videoTrackB = composition.addMutableTrack(withMediaType: .video, preferredTrackID: 2),
              let audioTrackA = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: 3),
              let audioTrackB = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: 4) else {
            throw NSError(domain: "ClipCut", code: 1, userInfo: [NSLocalizedDescriptionKey: "Не удалось создать дорожки композиции"])
        }

        let audioParamsA = AVMutableAudioMixInputParameters(track: audioTrackA)
        let audioParamsB = AVMutableAudioMixInputParameters(track: audioTrackB)
        var hasVideoB = false
        var hasAudioA = false
        var hasAudioB = false

        let layout = timelineLayoutCM()
        var renderInfos: [SegmentRenderInfo] = []
        var activeLayouts: [SegmentLayout] = []
        var activeTransitions: [TransitionType] = []

        for (i, clip) in clips.enumerated() {
            let isTrackA = (i % 2 == 0)
            let targetVideo = isTrackA ? videoTrackA : videoTrackB
            let targetAudio = isTrackA ? audioTrackA : audioTrackB
            let targetAudioParams = isTrackA ? audioParamsA : audioParamsB
            if !isTrackA { hasVideoB = true }

            let seg = layout[i]
            let asset = AVURLAsset(url: clip.url)
            guard let vTrack = try await asset.loadTracks(withMediaType: .video).first else { continue }

            let vRange = try await vTrack.load(.timeRange)
            let srcStart = CMTime(seconds: clip.sourceStart, preferredTimescale: 600)
            let requestedSrcDur = CMTime(seconds: clip.sourceDuration, preferredTimescale: 600)
            let safeSrcDur = min(requestedSrcDur, max(.zero, vRange.end - srcStart))
            guard safeSrcDur > .zero else { continue }

            let scaledDur = seg.end - seg.start
            let sourceRange = CMTimeRange(start: srcStart, duration: safeSrcDur)

            try targetVideo.insertTimeRange(sourceRange, of: vTrack, at: seg.start)
            targetVideo.scaleTimeRange(CMTimeRange(start: seg.start, duration: safeSrcDur), toDuration: scaledDur)

            if let aTrack = try? await asset.loadTracks(withMediaType: .audio).first,
               let aRange = try? await aTrack.load(.timeRange) {
                let safeAudioDur = min(safeSrcDur, max(.zero, aRange.end - srcStart))
                if safeAudioDur > .zero {
                    let audioSourceRange = CMTimeRange(start: srcStart, duration: safeAudioDur)
                    try? targetAudio.insertTimeRange(audioSourceRange, of: aTrack, at: seg.start)
                    targetAudio.scaleTimeRange(CMTimeRange(start: seg.start, duration: safeAudioDur), toDuration: scaledDur)
                    if isTrackA { hasAudioA = true } else { hasAudioB = true }

                    if seg.overlapIn > .zero {
                        let fadeInRange = CMTimeRange(start: seg.start, duration: seg.overlapIn)
                        targetAudioParams.setVolumeRamp(fromStartVolume: 0, toEndVolume: clip.volume, timeRange: fadeInRange)
                    } else {
                        targetAudioParams.setVolume(clip.volume, at: seg.start)
                    }

                    if seg.overlapOut > .zero {
                        let fadeOutStart = seg.end - seg.overlapOut
                        let fadeOutRange = CMTimeRange(start: fadeOutStart, duration: seg.overlapOut)
                        targetAudioParams.setVolumeRamp(fromStartVolume: clip.volume, toEndVolume: 0, timeRange: fadeOutRange)
                    }
                }
            }

            let transform = try await vTrack.load(.preferredTransform)
            renderInfos.append(
                SegmentRenderInfo(
                    trackID: targetVideo.trackID,
                    preferredTransform: transform,
                    filter: clip.filter,
                    colorCorrection: clip.colorCorrection,
                    zoom: clip.zoom
                )
            )
            activeLayouts.append(seg)
            activeTransitions.append(clip.transitionOut)
        }

        if !hasVideoB { composition.removeTrack(videoTrackB) }
        if !hasAudioA { composition.removeTrack(audioTrackA) }
        if !hasAudioB { composition.removeTrack(audioTrackB) }

        var allAudioParams: [AVMutableAudioMixInputParameters] = []
        if hasAudioA { allAudioParams.append(audioParamsA) }
        if hasAudioB { allAudioParams.append(audioParamsB) }

        let totalCM = activeLayouts.last?.end ?? .zero

        // Фоновая музыка
        if let musicURL = audioURL, totalCM > CMTime(seconds: 0.05, preferredTimescale: 600) {
            let musicAsset = AVURLAsset(url: musicURL)
            if let mTrack = try? await musicAsset.loadTracks(withMediaType: .audio).first,
               let bgTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: 5) {
                let mDur = (try? await musicAsset.load(.duration)) ?? .zero
                let insertDur = min(mDur, totalCM)
                if insertDur > .zero {
                    try? bgTrack.insertTimeRange(CMTimeRange(start: .zero, duration: insertDur), of: mTrack, at: .zero)
                    let mp = AVMutableAudioMixInputParameters(track: bgTrack)
                    mp.setVolume(audioVolume, at: .zero)
                    allAudioParams.append(mp)
                } else {
                    composition.removeTrack(bgTrack)
                }
            }
        }

        // Непрерывные инструкции: solo -> transition -> solo -> ...
        var instructions: [ClipCutInstruction] = []
        var instrCursor = CMTime.zero
        let minInstrDur = CMTime(value: 1, timescale: 600)

        for i in renderInfos.indices {
            let seg = activeLayouts[i]
            let soloStart = instrCursor
            let soloEnd = seg.end - seg.overlapOut

            if soloEnd > soloStart + minInstrDur {
                let range = CMTimeRange(start: soloStart, end: soloEnd)
                instructions.append(
                    ClipCutInstruction(
                        timeRange: range,
                        outgoing: renderInfos[i],
                        textOverlays: textOverlays,
                        renderSize: renderSize
                    )
                )
                instrCursor = soloEnd
            }

            if seg.overlapOut > .zero && i + 1 < renderInfos.count {
                let transStart = instrCursor
                let transEnd = seg.end
                if transEnd > transStart + minInstrDur {
                    let transRange = CMTimeRange(start: transStart, end: transEnd)
                    instructions.append(
                        ClipCutInstruction(
                            timeRange: transRange,
                            outgoing: renderInfos[i],
                            incoming: renderInfos[i + 1],
                            transition: activeTransitions[i],
                            textOverlays: textOverlays,
                            renderSize: renderSize
                        )
                    )
                    instrCursor = transEnd
                }
            }
        }

        guard !instructions.isEmpty else {
            throw NSError(domain: "ClipCut", code: 2, userInfo: [NSLocalizedDescriptionKey: "Нет доступных видеоклипов для сборки"])
        }

        let videoComp = AVMutableVideoComposition()
        videoComp.customVideoCompositorClass = ClipCutCompositor.self
        videoComp.renderSize = renderSize
        videoComp.frameDuration = CMTime(value: 1, timescale: fps)
        videoComp.instructions = instructions

        let audioMix: AVMutableAudioMix? = allAudioParams.isEmpty ? nil : {
            let mix = AVMutableAudioMix()
            mix.inputParameters = allAudioParams
            return mix
        }()

        return (composition, videoComp, audioMix, instrCursor.seconds)
    }

    func rebuildPreview(seekTo: Double = 0) async {
        totalDuration = computeTotalDuration()
        guard !clips.isEmpty else {
            player.replaceCurrentItem(with: nil)
            currentTime = 0
            isPlaying = false
            return
        }
        do {
            let previewSize = CGSize(width: 720, height: 1280)
            let (comp, vComp, mix, duration) = try await buildComposition(renderSize: previewSize, fps: 60)
            totalDuration = duration
            let item = AVPlayerItem(asset: comp)
            item.videoComposition = vComp
            item.audioMix = mix
            player.replaceCurrentItem(with: item)
            seek(to: min(seekTo, totalDuration))
        } catch {
            statusMessage = "Ошибка сборки превью: \(error.localizedDescription)"
        }
    }

    // MARK: - Экспорт через AVAssetReader + AVAssetWriter (честные 30 / 60 / 120 fps HEVC)

    func exportVideo(preset: ExportPresetOption, fps: ExportFrameRate) async {
        guard !clips.isEmpty else { return }
        isExporting = true
        exportProgress = 0
        statusMessage = nil

        do {
            let renderSize = preset.renderSize
            let (comp, vComp, mix, duration) = try await buildComposition(renderSize: renderSize, fps: Int32(fps.rawValue))
            let safeDuration = max(0.01, duration)

            let outURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ClipCut_\(preset.rawValue)_\(fps.rawValue)fps_\(Int(Date().timeIntervalSince1970)).mp4")
            try? FileManager.default.removeItem(at: outURL)

            let reader = try AVAssetReader(asset: comp)
            let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
            writer.shouldOptimizeForNetworkUse = true

            // Видео
            let videoTracks = try await comp.loadTracks(withMediaType: .video)
            let readerVideoSettings: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            let videoOutput = AVAssetReaderVideoCompositionOutput(videoTracks: videoTracks, videoSettings: readerVideoSettings)
            videoOutput.videoComposition = vComp
            videoOutput.alwaysCopiesSampleData = false
            guard reader.canAdd(videoOutput) else {
                throw NSError(domain: "ClipCut", code: 20, userInfo: [NSLocalizedDescriptionKey: "Не удалось подключить видеопоток чтения"])
            }
            reader.add(videoOutput)

            let bitrate: Int
            if preset == .p4k {
                bitrate = fps == .fps120 ? 60_000_000 : (fps == .fps60 ? 35_000_000 : 22_000_000)
            } else {
                bitrate = fps == .fps120 ? 24_000_000 : (fps == .fps60 ? 14_000_000 : 10_000_000)
            }

            let videoWriterSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: Int(renderSize.width),
                AVVideoHeightKey: Int(renderSize.height),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitrate,
                    AVVideoExpectedSourceFrameRateKey: fps.rawValue,
                    AVVideoMaxKeyFrameIntervalKey: fps.rawValue
                ]
            ]

            guard writer.canApply(outputSettings: videoWriterSettings, forMediaType: .video) else {
                throw NSError(
                    domain: "ClipCut",
                    code: 21,
                    userInfo: [NSLocalizedDescriptionKey: "Устройство не поддерживает кодирование \(preset.rawValue) \(fps.rawValue) fps HEVC. Попробуй 60 fps или 1080p."]
                )
            }

            let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoWriterSettings)
            videoInput.expectsMediaDataInRealTime = false
            guard writer.canAdd(videoInput) else {
                throw NSError(domain: "ClipCut", code: 22, userInfo: [NSLocalizedDescriptionKey: "Не удалось подключить видеопоток записи"])
            }
            writer.add(videoInput)

            // Аудио (только если в проекте есть звук)
            let audioTracks = try await comp.loadTracks(withMediaType: .audio)
            var audioOutput: AVAssetReaderAudioMixOutput?
            var audioInput: AVAssetWriterInput?

            if !audioTracks.isEmpty {
                let readerAudioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 44100,
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
                let aOut = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: readerAudioSettings)
                aOut.audioMix = mix
                aOut.alwaysCopiesSampleData = false

                let writerAudioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44100,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 192_000
                ]
                let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: writerAudioSettings)
                aIn.expectsMediaDataInRealTime = false

                if reader.canAdd(aOut) && writer.canAdd(aIn) {
                    reader.add(aOut)
                    writer.add(aIn)
                    audioOutput = aOut
                    audioInput = aIn
                }
            }

            guard writer.startWriting() else {
                throw writer.error ?? NSError(domain: "ClipCut", code: 23, userInfo: [NSLocalizedDescriptionKey: "Не удалось начать запись файла"])
            }
            guard reader.startReading() else {
                writer.cancelWriting()
                throw reader.error ?? NSError(domain: "ClipCut", code: 24, userInfo: [NSLocalizedDescriptionKey: "Не удалось начать чтение исходников"])
            }

            writer.startSession(atSourceTime: .zero)

            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let group = DispatchGroup()
                let videoQueue = DispatchQueue(label: "com.local.clipcut.export.video")
                let audioQueue = DispatchQueue(label: "com.local.clipcut.export.audio")

                var videoFinished = false
                var audioFinished = false
                var lastReportedProgress = 0.0

                group.enter()
                videoInput.requestMediaDataWhenReady(on: videoQueue) {
                    while videoInput.isReadyForMoreMediaData && !videoFinished {
                        if writer.status == .failed || reader.status == .failed {
                            videoInput.markAsFinished()
                            videoFinished = true
                            group.leave()
                            return
                        }
                        if let sample = videoOutput.copyNextSampleBuffer() {
                            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                            if !videoInput.append(sample) {
                                videoInput.markAsFinished()
                                videoFinished = true
                                group.leave()
                                return
                            }
                            let p = min(0.99, max(0.0, pts / safeDuration))
                            if p - lastReportedProgress >= 0.01 {
                                lastReportedProgress = p
                                Task { @MainActor [weak self] in
                                    self?.exportProgress = p
                                }
                            }
                        } else {
                            videoInput.markAsFinished()
                            videoFinished = true
                            group.leave()
                        }
                    }
                }

                if let aOut = audioOutput, let aIn = audioInput {
                    group.enter()
                    aIn.requestMediaDataWhenReady(on: audioQueue) {
                        while aIn.isReadyForMoreMediaData && !audioFinished {
                            if writer.status == .failed || reader.status == .failed {
                                aIn.markAsFinished()
                                audioFinished = true
                                group.leave()
                                return
                            }
                            if let sample = aOut.copyNextSampleBuffer() {
                                if !aIn.append(sample) {
                                    aIn.markAsFinished()
                                    audioFinished = true
                                    group.leave()
                                    return
                                }
                            } else {
                                aIn.markAsFinished()
                                audioFinished = true
                                group.leave()
                            }
                        }
                    }
                }

                group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                    if reader.status == .failed {
                        writer.cancelWriting()
                        continuation.resume(throwing: reader.error ?? NSError(domain: "ClipCut", code: 25, userInfo: [NSLocalizedDescriptionKey: "Сбой чтения кадров"]))
                        return
                    }
                    if writer.status == .failed {
                        reader.cancelReading()
                        continuation.resume(throwing: writer.error ?? NSError(domain: "ClipCut", code: 26, userInfo: [NSLocalizedDescriptionKey: "Сбой записи видео"]))
                        return
                    }
                    writer.finishWriting {
                        if writer.status == .completed {
                            continuation.resume(returning: ())
                        } else {
                            continuation.resume(throwing: writer.error ?? NSError(domain: "ClipCut", code: 27, userInfo: [NSLocalizedDescriptionKey: "Сбой финализации видео"]))
                        }
                    }
                }
            }

            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: outURL)
            }
            exportProgress = 1.0
            statusMessage = "Готово! \(preset.rawValue) \(fps.rawValue) fps сохранён в Фото без водяного знака."
        } catch {
            statusMessage = "Ошибка экспорта: \(error.localizedDescription)"
        }

        isExporting = false
    }
}
