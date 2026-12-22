import Foundation
import AVFoundation
import CoreImage
import CoreGraphics

enum VideoFilter: String, CaseIterable, Identifiable {
    case none = "Оригинал"
    case vivid = "Яркий"
    case mono = "Ч/Б"
    case warm = "Тёплый"
    case cool = "Холодный"
    case fade = "Плёнка"

    var id: String { rawValue }

    func apply(to image: CIImage) -> CIImage {
        switch self {
        case .none:
            return image
        case .vivid:
            guard let f = CIFilter(name: "CIColorControls") else { return image }
            f.setValue(image, forKey: kCIInputImageKey)
            f.setValue(1.35, forKey: kCIInputSaturationKey)
            f.setValue(1.08, forKey: kCIInputContrastKey)
            return f.outputImage ?? image
        case .mono:
            guard let f = CIFilter(name: "CIPhotoEffectMono") else { return image }
            f.setValue(image, forKey: kCIInputImageKey)
            return f.outputImage ?? image
        case .warm:
            guard let f = CIFilter(name: "CITemperatureAndTint") else { return image }
            f.setValue(image, forKey: kCIInputImageKey)
            f.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
            f.setValue(CIVector(x: 4800, y: 0), forKey: "inputTargetNeutral")
            return f.outputImage ?? image
        case .cool:
            guard let f = CIFilter(name: "CITemperatureAndTint") else { return image }
            f.setValue(image, forKey: kCIInputImageKey)
            f.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
            f.setValue(CIVector(x: 8200, y: 0), forKey: "inputTargetNeutral")
            return f.outputImage ?? image
        case .fade:
            guard let f = CIFilter(name: "CIPhotoEffectFade") else { return image }
            f.setValue(image, forKey: kCIInputImageKey)
            return f.outputImage ?? image
        }
    }
}

enum TransitionType: String, CaseIterable, Identifiable {
    case none = "Нет"
    case fade = "Fade"
    case dissolve = "Dissolve"
    case slideLeft = "Slide ←"
    case slideRight = "Slide →"

    var id: String { rawValue }
}

struct ColorCorrection: Equatable {
    var exposure: Double = 0.0     // -2.0 ... 2.0 (EV)
    var brightness: Double = 0.0   // -0.5 ... 0.5
    var contrast: Double = 1.0     // 0.5 ... 1.5
    var saturation: Double = 1.0   // 0.0 ... 2.0
    var temperature: Double = 0.0  // -1.0 (холодный) ... 1.0 (тёплый)
    var vignette: Double = 0.0     // 0.0 ... 1.0
    var sharpen: Double = 0.0      // 0.0 ... 1.0

    var isDefault: Bool {
        abs(exposure) < 0.001 &&
        abs(brightness) < 0.001 &&
        abs(contrast - 1.0) < 0.001 &&
        abs(saturation - 1.0) < 0.001 &&
        abs(temperature) < 0.001 &&
        vignette < 0.001 &&
        sharpen < 0.001
    }

    func apply(to image: CIImage) -> CIImage {
        var result = image

        if abs(exposure) > 0.001, let f = CIFilter(name: "CIExposureAdjust") {
            f.setValue(result, forKey: kCIInputImageKey)
            f.setValue(exposure, forKey: kCIInputEVKey)
            result = f.outputImage ?? result
        }

        if abs(brightness) > 0.001 || abs(contrast - 1.0) > 0.001 || abs(saturation - 1.0) > 0.001,
           let f = CIFilter(name: "CIColorControls") {
            f.setValue(result, forKey: kCIInputImageKey)
            f.setValue(brightness, forKey: kCIInputBrightnessKey)
            f.setValue(contrast, forKey: kCIInputContrastKey)
            f.setValue(saturation, forKey: kCIInputSaturationKey)
            result = f.outputImage ?? result
        }

        if abs(temperature) > 0.001, let f = CIFilter(name: "CITemperatureAndTint") {
            f.setValue(result, forKey: kCIInputImageKey)
            f.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
            let targetTemp = 6500.0 - temperature * 1800.0
            f.setValue(CIVector(x: targetTemp, y: 0), forKey: "inputTargetNeutral")
            result = f.outputImage ?? result
        }

        if vignette > 0.001, let f = CIFilter(name: "CIVignette") {
            f.setValue(result, forKey: kCIInputImageKey)
            f.setValue(vignette * 1.5, forKey: kCIInputIntensityKey)
            f.setValue(1.6, forKey: kCIInputRadiusKey)
            result = f.outputImage ?? result
        }

        if sharpen > 0.001, let f = CIFilter(name: "CISharpenLuminance") {
            f.setValue(result, forKey: kCIInputImageKey)
            f.setValue(sharpen * 0.8, forKey: kCIInputSharpnessKey)
            result = f.outputImage ?? result
        }

        return result
    }
}

struct TimelineClip: Identifiable, Equatable {
    var id: UUID
    let url: URL
    var sourceStart: Double
    var sourceEnd: Double
    var speed: Double = 1.0
    var volume: Float = 1.0
    var filter: VideoFilter = .none
    var colorCorrection: ColorCorrection = ColorCorrection()
    var zoom: Double = 1.0
    var transitionOut: TransitionType = .none
    var transitionDuration: Double = 0.5

    var sourceDuration: Double { max(0.1, sourceEnd - sourceStart) }
    var timelineDuration: Double { sourceDuration / max(0.25, min(4.0, speed)) }
}

struct TextOverlayItem: Identifiable, Equatable {
    let id: UUID = UUID()
    var text: String
    var startTime: Double
    var duration: Double
    var fontSize: Double = 46
    var yPosition: Double = 0.2 // 0 = низ, 1 = верх в координатах CIImage
}

enum ExportPresetOption: String, CaseIterable, Identifiable {
    case p1080 = "1080p"
    case p4k = "4K"

    var id: String { rawValue }

    var renderSize: CGSize {
        switch self {
        case .p1080: return CGSize(width: 1080, height: 1920)
        case .p4k: return CGSize(width: 2160, height: 3840)
        }
    }
}

enum ExportFrameRate: Int, CaseIterable, Identifiable {
    case fps30 = 30
    case fps60 = 60
    case fps120 = 120

    var id: Int { rawValue }
    var label: String { "\(rawValue) fps" }
}
