import CoreImage
import UIKit
import Vision

/// Cena inteligente: o Neural Engine (Vision) acha a pessoa, os rostos e os olhos; a cor e a textura acham a pele (só dentro
/// da pessoa: madeira e areia não contam), o céu e as áreas lisas. Cada parte recebe o seu tratamento:
/// pele limpa e quase sem grão (a textura da pele fica), céu liso, parede lisa um pouco mais limpa, olhos mais nítidos.
/// Cabelo, tecido, folha e o resto ficam como sempre. Tudo numa cópia pequena (768 px): ~30 ms no Neural Engine.
extension Developer {
    struct SceneParts {
        /// Tamanho da cena: r = pele, g = céu, b = área lisa (0…1, já com borda suave)
        let mask: CIImage
        /// Tamanho da cena: 1 nos olhos (nil sem rosto)
        let eyes: CIImage?
        let skinShare: Float
        let skyShare: Float
        let flatShare: Float
        let faces: Int
        /// O Vision respondeu (no simulador pode não ter Neural Engine: aí só céu e áreas lisas)
        let neural: Bool

        /// Quanto do grão do filme sai em cada lugar: pele ¾, céu 60%, liso 35%
        var grainCut: CIImage {
            mask.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.75, y: 0.6, z: 0.35, w: 0),
                "inputGVector": CIVector(x: 0.75, y: 0.6, z: 0.35, w: 0),
                "inputBVector": CIVector(x: 0.75, y: 0.6, z: 0.35, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ]).cropped(to: mask.extent)
        }
    }

    private static let partsKernel = kernel("revelaParts")
    private static let detailKernel = kernel("revelaDetail")

    /// Último resultado do Revelar de novo (a mesma cena com outro filme/grão não roda o Vision de novo).
    /// Referência fraca: cena liberada nunca é confundida com outra no mesmo endereço
    private final class PartsCache {
        weak var scene: CIImage?
        var key = ""
        var parts: SceneParts?
    }
    private static let partsCache = PartsCache()
    private static let partsLock = NSLock()

    static func cachedSceneParts(_ image: CIImage, source: CIImage, key: String) -> SceneParts? {
        partsLock.lock()
        if partsCache.scene === source, partsCache.key == key, let parts = partsCache.parts {
            partsLock.unlock()
            return parts
        }
        partsLock.unlock()
        let parts = sceneParts(image)
        partsLock.lock()
        partsCache.scene = source
        partsCache.key = key
        partsCache.parts = parts
        partsLock.unlock()
        return parts
    }

    static func sceneParts(_ scene: CIImage) -> SceneParts? {
        let e = scene.extent
        guard e.width >= 64, e.height >= 64, e.width.isFinite, let partsKernel, let detailKernel else { return nil }
        let t0 = CFAbsoluteTimeGetCurrent()
        let k = min(1, 768 / max(e.width, e.height))
        let sr = CGRect(x: 0, y: 0, width: (e.width * k).rounded(), height: (e.height * k).rounded())
        let shrunk = materialize(scene.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
            .cropped(to: sr), extent: sr)
        // Brilho normalizado (meio da cena em ~0,18): a cor e a textura têm a mesma régua em foto clara ou escura
        let mean = areaMean(shrunk, sr)
        let gain = CGFloat(min(16, max(0.25, 0.18 / max(mean, 1e-4))))
        let small = shrunk.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ]).cropped(to: sr)

        // Neural Engine: pessoa (máscara) e rostos (olhos)
        var person: CIImage?
        var eyeSpots: [(CGPoint, CGFloat)] = []
        var faces = 0
        var neural = false
        if let cg = gpu.createCGImage(small, from: sr, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) {
            let handler = VNImageRequestHandler(cgImage: cg, orientation: .up)
            let segmentation = VNGeneratePersonSegmentationRequest()
            segmentation.qualityLevel = .balanced
            segmentation.outputPixelFormat = kCVPixelFormatType_OneComponent8
            if (try? handler.perform([segmentation])) != nil, let buffer = segmentation.results?.first?.pixelBuffer {
                neural = true
                let m = CIImage(cvPixelBuffer: buffer)
                let mw = m.extent.width, mh = m.extent.height
                if mw > 0, mh > 0 {
                    person = m.transformed(by: CGAffineTransform(scaleX: sr.width / mw, y: sr.height / mh))
                        .clampedToExtent().cropped(to: sr)
                }
            }
            let landmarks = VNDetectFaceLandmarksRequest()
            if (try? handler.perform([landmarks])) != nil {
                neural = true
                let size = CGSize(width: sr.width, height: sr.height)
                for face in landmarks.results ?? [] {
                    faces += 1
                    let faceWidth = face.boundingBox.width * sr.width
                    for region in [face.landmarks?.leftEye, face.landmarks?.rightEye].compactMap({ $0 }) {
                        // Pontos do Vision: origem embaixo à esquerda, igual ao Core Image
                        let points = region.pointsInImage(imageSize: size)
                        guard !points.isEmpty else { continue }
                        let cx = points.map(\.x).reduce(0, +) / CGFloat(points.count)
                        let cy = points.map(\.y).reduce(0, +) / CGFloat(points.count)
                        let spread = points.map { hypot($0.x - cx, $0.y - cy) }.max() ?? 0
                        eyeSpots.append((CGPoint(x: cx, y: cy), max(spread * 1.6, faceWidth * 0.12)))
                    }
                }
            }
        }
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: sr)
        let soft = small.clampedToExtent().applyingGaussianBlur(sigma: 1.2).cropped(to: sr)
        let texture = (detailKernel.apply(extent: sr, arguments: [small, soft]) ?? black)
            .clampedToExtent().applyingGaussianBlur(sigma: 3).cropped(to: sr)
        guard let raw = partsKernel.apply(extent: sr, arguments: [small, texture, person ?? black,
                                                                  CIVector(x: 0, y: 0, z: sr.width, w: sr.height)]) else { return nil }
        let feathered = materialize(raw.clampedToExtent().applyingGaussianBlur(sigma: 2).cropped(to: sr), extent: sr)
        let share = channelMeans(feathered, sr)

        func toScene(_ img: CIImage) -> CIImage {
            img.clampedToExtent().samplingLinear()
                .transformed(by: CGAffineTransform(scaleX: e.width / sr.width, y: e.height / sr.height)
                    .concatenating(CGAffineTransform(translationX: e.minX, y: e.minY)))
                .cropped(to: e)
        }
        var eyes: CIImage?
        for (center, radius) in eyeSpots {
            guard let spot = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: center.x, y: center.y), "inputRadius0": radius * 0.5, "inputRadius1": radius,
                "inputColor0": CIColor(red: 1, green: 1, blue: 1), "inputColor1": CIColor(red: 0, green: 0, blue: 0),
            ])?.outputImage?.cropped(to: sr) else { continue }
            eyes = eyes.map { spot.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $0]).cropped(to: sr) } ?? spot
        }
        let parts = SceneParts(mask: toScene(feathered), eyes: eyes.map { toScene(materialize($0, extent: sr)) },
                               skinShare: share.0, skyShare: share.1, flatShare: share.2, faces: faces, neural: neural)
        dlog("Cena inteligente: pele \(Int(share.0 * 100))% · céu \(Int(share.1 * 100))% · liso \(Int(share.2 * 100))% · " +
             "rostos \(faces) · Neural Engine \(neural ? "sim" : "não"): \(Diagnostics.ms(since: t0))")
        return parts
    }

    /// Cada parte com o seu tratamento. O ruído medido na própria foto decide o quanto limpar: foto de sol quase não muda
    static func smartTreat(_ image: CIImage, parts: SceneParts) -> CIImage {
        let e = image.extent
        var out = image
        func weighted(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CIImage {
            parts.mask.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: r, y: g, z: b, w: 0), "inputGVector": CIVector(x: r, y: g, z: b, w: 0),
                "inputBVector": CIVector(x: r, y: g, z: b, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ]).cropped(to: e)
        }
        if parts.skinShare + parts.skyShare + parts.flatShare > 0.003 {
            let noise = measuredNoise(image)
            // Quanto limpar pelo ruído medido: foto limpa (0,0003–0,0011 no laboratório) não perde detalhe fino nenhum.
            // A cópia pequena não vê o detalhe de 1 px: sem esse freio, "liso" apagava a textura fina da foto de dia
            let x = min(max((noise - 0.0012) / (0.004 - 0.0012), 0), 1)
            let q = CGFloat(x * x * (3 - 2 * x))
            dlog(String(format: "Cena inteligente: ruído %.4f · limpeza %.2f", noise, Double(q)))
            if q > 0.02 {
                // Pele e liso: tira o chuvisco abaixo do ruído medido; poro, barba e sobrancelha passam
                let clean = lumaDenoise(image, strength: 1.0, noise: noise)
                out = clean.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: weighted(0.85 * q, 0, 0.5 * q)]).cropped(to: e)
            }
            if parts.skyShare > 0.003 {
                // Céu: brilho e cor bem limpos (céu não tem detalhe fino que valha o chuvisco)
                let sky = nightDenoise(lumaDenoise(image, strength: 1.6, noise: noise), strength: 0.5)
                out = sky.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: weighted(0, 0.35 + 0.65 * q, 0)]).cropped(to: e)
            }
        }
        if let eyes = parts.eyes {
            let radius = 1.0 * min(1.5, max(1, max(e.width, e.height) / 4032))
            let sharp = out.applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: radius, kCIInputIntensityKey: 0.35])
                .cropped(to: e)
            out = sharp.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: eyes])
                .cropped(to: e)
        }
        return out
    }

    private static func areaMean(_ image: CIImage, _ rect: CGRect) -> Float {
        let m = channelMeans(image, rect)
        return 0.2126 * m.0 + 0.7152 * m.1 + 0.0722 * m.2
    }

    private static func channelMeans(_ image: CIImage, _ rect: CGRect) -> (Float, Float, Float) {
        let avg = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
        var px = [Float](repeating: 0, count: 4)
        gpu.render(avg, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf,
                       colorSpace: nil)
        return (px[0].isFinite ? px[0] : 0, px[1].isFinite ? px[1] : 0, px[2].isFinite ? px[2] : 0)
    }
}
