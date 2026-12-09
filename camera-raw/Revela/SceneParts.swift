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
        /// Onde há pele/liso e onde há céu (com margem, na cena): a limpeza só é calculada aí (48 MP inteiros estouravam
        /// a memória da GPU no laboratório)
        let cleanRect: CGRect?
        let skyRect: CGRect?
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
        // Em dois passos: amostragem simples até 2× o tamanho final, depois Lanczos. O Lanczos direto de 48–50 MP para 768 px
        // pedia a foto inteira de uma vez à GPU (sem memória no laboratório: a foto de 50 MP falhava)
        let k1 = min(1, 2 * k)
        let mid = CGRect(x: 0, y: 0, width: (e.width * k1).rounded(), height: (e.height * k1).rounded())
        let coarse = materialize(scene.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
                .concatenating(CGAffineTransform(scaleX: k1, y: k1)), highQualityDownsample: false)
            .cropped(to: mid), extent: mid)
        let shrunk = materialize(coarse.clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k / k1, kCIInputAspectRatioKey: 1])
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
        // Partes na CPU (768 px, ~7 MB): quanto de cada uma e o retângulo de cada uma
        let w = Int(sr.width), h = Int(sr.height)
        var px = [Float](repeating: 0, count: w * h * 4)
        gpu.render(feathered, toBitmap: &px, rowBytes: w * 16, bounds: sr, format: .RGBAf, colorSpace: nil)
        var sum: (Float, Float, Float) = (0, 0, 0)
        var cleanBox = (minX: w, minY: h, maxX: -1, maxY: -1), skyBox = (minX: w, minY: h, maxX: -1, maxY: -1)
        let topFirst = firstBitmapRowIsTop
        for row in 0..<h {
            let y = topFirst ? h - 1 - row : row
            for x in 0..<w {
                let i = (row * w + x) * 4
                let r = px[i].isFinite ? px[i] : 0, g = px[i + 1].isFinite ? px[i + 1] : 0, b = px[i + 2].isFinite ? px[i + 2] : 0
                sum.0 += r; sum.1 += g; sum.2 += b
                if r > 0.03 || b > 0.03 {
                    cleanBox = (min(cleanBox.minX, x), min(cleanBox.minY, y), max(cleanBox.maxX, x), max(cleanBox.maxY, y))
                }
                if g > 0.03 {
                    skyBox = (min(skyBox.minX, x), min(skyBox.minY, y), max(skyBox.maxX, x), max(skyBox.maxY, y))
                }
            }
        }
        let count = Float(max(w * h, 1))
        let share = (sum.0 / count, sum.1 / count, sum.2 / count)
        func sceneRect(_ box: (minX: Int, minY: Int, maxX: Int, maxY: Int)) -> CGRect? {
            guard box.maxX >= box.minX, box.maxY >= box.minY else { return nil }
            let sx = e.width / sr.width, sy = e.height / sr.height, margin: CGFloat = 48
            return CGRect(x: e.minX + CGFloat(box.minX) * sx - margin, y: e.minY + CGFloat(box.minY) * sy - margin,
                          width: CGFloat(box.maxX - box.minX + 1) * sx + 2 * margin,
                          height: CGFloat(box.maxY - box.minY + 1) * sy + 2 * margin).integral.intersection(e)
        }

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
                               skinShare: share.0, skyShare: share.1, flatShare: share.2,
                               cleanRect: sceneRect(cleanBox), skyRect: sceneRect(skyBox), faces: faces, neural: neural)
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
        // Quanto limpar pelo ruído medido: foto limpa ou pouco ruidosa (até 0,0027 no laboratório) não perde detalhe fino.
        // A cópia pequena não vê o detalhe de 1 px: sem esse freio, "liso" apagava a textura fina da foto de dia
        var noise: Float = 0, q: CGFloat = 0
        if parts.skinShare + parts.flatShare > 0.003 {
            noise = measuredNoise(image)
            let x = min(max((noise - 0.0025) / (0.006 - 0.0025), 0), 1)
            q = CGFloat(x * x * (3 - 2 * x))
            dlog(String(format: "Cena inteligente: ruído %.4f · limpeza %.2f", noise, Double(q)))
        }
        // Céu: o ruído medido no PRÓPRIO céu (liso, a medida é limpa) decide (o centro da foto, com água e árvore, dizia
        // "limpa" com o céu chuviscado). Céu pouco ruidoso fica como está: o laboratório da FOTO (céu 0,0027) perdia detalhe
        var skyNoise: Float = 0, qs: CGFloat = 0
        let skyRect = parts.skyShare > 0.003 ? parts.skyRect.flatMap { $0.isEmpty ? nil : $0 } : nil
        if let skyRect {
            skyNoise = measuredNoise(image.cropped(to: skyRect))
            let xs = min(max((skyNoise - 0.0015) / (0.004 - 0.0015), 0), 1)
            qs = CGFloat(xs * xs * (3 - 2 * xs))
            dlog(String(format: "Cena inteligente: ruído do céu %.4f · limpeza %.2f", skyNoise, Double(qs)))
        }
        guard q > 0.02 || qs > 0.02 else { return eyesSharpened(out, parts: parts) }
        // Foto gravada uma vez antes de limpar: a cadeia que veio antes (a NOITE inteira) não é refeita em cada passo,
        // e a GPU não junta tudo num render só (estourava a memória na noite de 18 pontas)
        let source = materialize(image, extent: e)
        out = source
        if q > 0.02, let rect = parts.cleanRect, !rect.isEmpty {
            // Pele e liso: tira o chuvisco abaixo do ruído medido; poro, barba e sobrancelha passam. Só no retângulo da parte
            let clean = lumaDenoise(source.cropped(to: rect), strength: 1.0, noise: noise).cropped(to: rect).composited(over: out).cropped(to: e)
            out = clean.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: weighted(0.85 * q, 0, 0.5 * q)]).cropped(to: e)
        }
        if qs > 0.02, let skyRect {
            let cleaned = nightDenoise(lumaDenoise(source.cropped(to: skyRect), strength: 1.3, noise: skyNoise), strength: 0.4)
            let sky = cleaned.cropped(to: skyRect).composited(over: out).cropped(to: e)
            out = sky.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: weighted(0, qs, 0)]).cropped(to: e)
        }
        return eyesSharpened(out, parts: parts)
    }

    private static func eyesSharpened(_ image: CIImage, parts: SceneParts) -> CIImage {
        let e = image.extent
        var out = image
        if let eyes = parts.eyes {
            let radius = 1.0 * min(1.5, max(1, max(e.width, e.height) / 4032))
            let sharp = out.applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: radius, kCIInputIntensityKey: 0.35])
                .cropped(to: e)
            out = sharp.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: eyes])
                .cropped(to: e)
        }
        return out
    }

    /// O `render(toBitmap:)` grava a linha de cima primeiro? (Core Image tem a origem embaixo; testado uma vez)
    private static let firstBitmapRowIsTop: Bool = {
        let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: CGRect(x: 0, y: 1, width: 1, height: 1))
        let probe = white.composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1)))
        var px = [Float](repeating: 0, count: 8)
        gpu.render(probe, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 2), format: .RGBAf, colorSpace: nil)
        return px[0] > 0.5
    }()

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
