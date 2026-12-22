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
