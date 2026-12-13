import AppKit
import CoreGraphics
import Foundation
import ImageIO

/// Преобразования координат между экраном редактора (с полями, вписыванием, зумом и панорамированием)
/// и нормализованными координатами исходного изображения `[0, 1]` (начало слева сверху, x вправо, y вниз).
enum ReportGeometry {
    static func isCanvasDrag(_ translation: CGSize) -> Bool {
        hypot(translation.width, translation.height) >= 4
    }

    /// Ограничивает значение конечным отрезком `[0, 1]`.
    static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    static func clampPoint(_ x: Double, _ y: Double) -> [Double] {
        [clamp(x), clamp(y)]
    }

    /// Точная пиксельная координата (как в контракте: 0.42 * 1920 = 806.4, 0.35 * 1080 = 378.0).
    static func pixelCoordinate(normalized: [Double], widthPx: Int, heightPx: Int) -> CGPoint {
        guard normalized.count == 2, widthPx > 0, heightPx > 0 else { return .zero }
        return CGPoint(x: clamp(normalized[0]) * Double(widthPx),
                       y: clamp(normalized[1]) * Double(heightPx))
    }

    /// Индекс пикселя для выборки: `floor`, ограниченный `[0, size - 1]`.
    static func pixelIndex(normalized: [Double], widthPx: Int, heightPx: Int) -> (x: Int, y: Int) {
        guard normalized.count == 2, widthPx > 0, heightPx > 0 else { return (0, 0) }
        let px = min(max(Int(floor(clamp(normalized[0]) * Double(widthPx))), 0), widthPx - 1)
        let py = min(max(Int(floor(clamp(normalized[1]) * Double(heightPx))), 0), heightPx - 1)
        return (px, py)
    }

    /// Прямоугольник вписанного изображения в области просмотра (без зума и смещения), система SwiftUI (y вниз).
    static func fittedRect(imageSize: CGSize, viewportSize: CGSize, padding: CGFloat = 24) -> CGRect {
        let availW = max(viewportSize.width - padding * 2, 1)
        let availH = max(viewportSize.height - padding * 2, 1)
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGRect(x: padding, y: padding, width: availW, height: availH)
        }
        let scale = min(availW / imageSize.width, availH / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: (viewportSize.width - w) / 2,
            y: (viewportSize.height - h) / 2,
            width: w,
            height: h
        )
    }

    /// Итоговый прямоугольник изображения на холсте с учётом зума (вокруг центра области) и смещения `pan`.
    static func displayedRect(
        imageSize: CGSize,
        viewportSize: CGSize,
        zoom: CGFloat,
        pan: CGSize,
        padding: CGFloat = 24
    ) -> CGRect {
        let base = fittedRect(imageSize: imageSize, viewportSize: viewportSize, padding: padding)
        let clampedZoom = max(zoom, 0.1)
        let w = base.width * clampedZoom
        let h = base.height * clampedZoom
        let cx = base.midX + pan.width
        let cy = base.midY + pan.height
        return CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
    }

    /// Обратное преобразование: точка на холсте (SwiftUI, y вниз) -> нормализованная точка `[0, 1]`.
    static func viewToNormalized(
        viewPoint: CGPoint,
        imageSize: CGSize,
        viewportSize: CGSize,
        zoom: CGFloat,
        pan: CGSize,
        padding: CGFloat = 24
    ) -> [Double] {
        let rect = displayedRect(imageSize: imageSize, viewportSize: viewportSize, zoom: zoom, pan: pan, padding: padding)
        guard rect.width > 0, rect.height > 0 else { return [0, 0] }
        let nx = Double((viewPoint.x - rect.minX) / rect.width)
        let ny = Double((viewPoint.y - rect.minY) / rect.height)
        return clampPoint(nx, ny)
    }

    /// Прямое преобразование: нормализованная точка `[0, 1]` -> точка на холсте (SwiftUI, y вниз).
    static func normalizedToView(
        normalized: [Double],
        imageSize: CGSize,
        viewportSize: CGSize,
        zoom: CGFloat,
        pan: CGSize,
        padding: CGFloat = 24
    ) -> CGPoint {
        guard normalized.count == 2 else { return .zero }
        let rect = displayedRect(imageSize: imageSize, viewportSize: viewportSize, zoom: zoom, pan: pan, padding: padding)
        return CGPoint(
            x: rect.minX + CGFloat(clamp(normalized[0])) * rect.width,
            y: rect.minY + CGFloat(clamp(normalized[1])) * rect.height
        )
    }

    /// Нормализует два угла прямоугольника в порядок `[topLeft, bottomRight]`.
    static func normalizedRectCorners(_ a: [Double], _ b: [Double]) -> [[Double]] {
        let minX = clamp(min(a[0], b[0]))
        let minY = clamp(min(a[1], b[1]))
        let maxX = clamp(max(a[0], b[0]))
        let maxY = clamp(max(a[1], b[1]))
        return [[minX, minY], [maxX, maxY]]
    }

    /// Смещение всех точек аннотации на `(dx, dy)` с сохранением границ `[0, 1]`.
    static func translated(points: [[Double]], dx: Double, dy: Double) -> [[Double]] {
        guard !points.isEmpty else { return points }
        var minX = 1.0, maxX = 0.0, minY = 1.0, maxY = 0.0
        for p in points where p.count == 2 {
            minX = min(minX, p[0]); maxX = max(maxX, p[0])
            minY = min(minY, p[1]); maxY = max(maxY, p[1])
        }
        let clampedDx = min(max(dx, -minX), 1.0 - maxX)
        let clampedDy = min(max(dy, -minY), 1.0 - maxY)
        return points.map { p in
            guard p.count == 2 else { return p }
            return [clamp(p[0] + clampedDx), clamp(p[1] + clampedDy)]
        }
    }

    /// Якорная точка номера пометки в нормализованных координатах.
    static func badgeAnchor(for annotation: ReportAnnotation) -> [Double] {
        guard let first = annotation.points.first, first.count == 2 else { return [0, 0] }
        switch annotation.type {
        case .point, .rect, .freehand:
            return first
        case .arrow:
            return annotation.points.last ?? first
        }
    }

    /// Поиск аннотации под курсором (в координатах холста) для выбора и перетаскивания.
    static func hitTest(
        viewPoint: CGPoint,
        annotations: [ReportAnnotation],
        imageSize: CGSize,
        viewportSize: CGSize,
        zoom: CGFloat,
        pan: CGSize,
        padding: CGFloat = 24,
        tolerance: CGFloat = 18
    ) -> ReportAnnotation? {
        for ann in annotations.reversed() {
            let anchor = normalizedToView(normalized: badgeAnchor(for: ann), imageSize: imageSize,
                                          viewportSize: viewportSize, zoom: zoom, pan: pan, padding: padding)
            if hypot(viewPoint.x - anchor.x, viewPoint.y - anchor.y) <= tolerance {
                return ann
            }
            switch ann.type {
            case .point:
                break
            case .rect:
                guard ann.points.count == 2 else { continue }
                let p0 = normalizedToView(normalized: ann.points[0], imageSize: imageSize,
                                          viewportSize: viewportSize, zoom: zoom, pan: pan, padding: padding)
                let p1 = normalizedToView(normalized: ann.points[1], imageSize: imageSize,
                                          viewportSize: viewportSize, zoom: zoom, pan: pan, padding: padding)
                let r = CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y),
                               width: abs(p1.x - p0.x), height: abs(p1.y - p0.y))
                if r.insetBy(dx: -8, dy: -8).contains(viewPoint) { return ann }
            case .arrow:
                guard ann.points.count == 2 else { continue }
                let p0 = normalizedToView(normalized: ann.points[0], imageSize: imageSize,
                                          viewportSize: viewportSize, zoom: zoom, pan: pan, padding: padding)
                let p1 = normalizedToView(normalized: ann.points[1], imageSize: imageSize,
                                          viewportSize: viewportSize, zoom: zoom, pan: pan, padding: padding)
                if distanceToSegment(viewPoint, p0, p1) <= tolerance { return ann }
            case .freehand:
                let pts = ann.points.map {
                    normalizedToView(normalized: $0, imageSize: imageSize,
                                     viewportSize: viewportSize, zoom: zoom, pan: pan, padding: padding)
                }
                for (start, end) in zip(pts, pts.dropFirst()) {
                    if distanceToSegment(viewPoint, start, end) <= tolerance { return ann }
                }
            }
        }
        return nil
    }

    private static func distanceToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 0.0001 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        let proj = CGPoint(x: a.x + t * dx, y: a.y + t * dy)
        return hypot(p.x - proj.x, p.y - proj.y)
    }
}

// MARK: - Экспорт PNG в исходном разрешении (очищенный оригинал + размеченная копия)

enum ReportRenderer {
    /// Размеры изображения в пикселях ПОСЛЕ применения EXIF-ориентации (по контракту HUB_INTEGRATION.md).
    static func imagePixelSize(from data: Data) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        if (5...8).contains(orientation) {
            return (h, w)
        }
        return (w, h)
    }

    /// Декодирует CGImage с применением EXIF-ориентации (начало слева сверху, x вправо, y вниз).
    static func cgImage(from data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let raw = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let orientation = (props?[kCGImagePropertyOrientation] as? Int) ?? 1
        guard orientation != 1 else { return raw }
        let maxDim = max(raw.width, raw.height)
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDim
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) ?? raw
    }

    /// Необратимое скрытие личных областей: возвращает очищенный PNG в исходном разрешении.
    static func renderRedactedPNG(imageData: Data, redactions: [ReportRedaction]) throws -> Data {
        guard !redactions.isEmpty else { return imageData }
        guard let base = cgImage(from: imageData) else {
            throw ReportAPIError.localValidation("Не удалось декодировать исходный снимок")
        }
        return try render(base: base, redactions: redactions, annotations: [])
    }

    /// Экспорт разметки в исходном разрешении с оранжевыми маркерами и контрастной обводкой.
    static func renderAnnotatedPNG(
        imageData: Data,
        annotations: [ReportAnnotation],
        redactions: [ReportRedaction] = []
    ) throws -> Data {
        guard let base = cgImage(from: imageData) else {
            throw ReportAPIError.localValidation("Не удалось декодировать исходный снимок для экспорта")
        }
        return try render(base: base, redactions: redactions, annotations: annotations)
    }

    private static func render(
        base: CGImage,
        redactions: [ReportRedaction],
        annotations: [ReportAnnotation]
    ) throws -> Data {
        let width = base.width
        let height = base.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ReportAPIError.localValidation("Не удалось создать растровый контекст")
        }

        // Рисуем исходный снимок (в CGContext y растёт вверх)
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Переходим в систему с началом слева сверху (y вниз), как в контракте.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        // 1. Необратимые маски скрытия
        for mask in redactions {
            let x0 = CGFloat(ReportGeometry.clamp(min(mask.minX, mask.maxX))) * CGFloat(width)
            let y0 = CGFloat(ReportGeometry.clamp(min(mask.minY, mask.maxY))) * CGFloat(height)
            let x1 = CGFloat(ReportGeometry.clamp(max(mask.minX, mask.maxX))) * CGFloat(width)
            let y1 = CGFloat(ReportGeometry.clamp(max(mask.minY, mask.maxY))) * CGFloat(height)
            let rect = CGRect(x: x0, y: y0, width: max(x1 - x0, 1), height: max(y1 - y0, 1)).integral
            ctx.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0))
            ctx.fill(rect)
            ctx.setStrokeColor(CGColor(red: 0.25, green: 0.25, blue: 0.30, alpha: 1.0))
            ctx.setLineWidth(max(CGFloat(width) / 600.0, 2.0))
            ctx.stroke(rect)
        }

        // Масштаб линий/маркеров пропорционально разрешению (чётко на 1× и 2×)
        let scaleFactor = max(min(CGFloat(width), CGFloat(height)) / 720.0, 1.0)
        let strokeWidth = 3.0 * scaleFactor
        let badgeRadius = 15.0 * scaleFactor
        let orangeFill = CGColor(red: 0.96, green: 0.62, blue: 0.07, alpha: 1.0)
        let darkStroke = CGColor(red: 0.10, green: 0.10, blue: 0.12, alpha: 0.95)
        let whiteStroke = CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)

        // 2. Аннотации
        for ann in annotations {
            let pts = ann.points.map { ReportGeometry.pixelCoordinate(normalized: $0, widthPx: width, heightPx: height) }
            guard !pts.isEmpty else { continue }

            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            switch ann.type {
            case .point:
                break
            case .rect:
                guard pts.count == 2 else { continue }
                let rect = CGRect(
                    x: min(pts[0].x, pts[1].x),
                    y: min(pts[0].y, pts[1].y),
                    width: abs(pts[1].x - pts[0].x),
                    height: abs(pts[1].y - pts[0].y)
                )
                ctx.setFillColor(CGColor(red: 0.96, green: 0.62, blue: 0.07, alpha: 0.12))
                ctx.fill(rect)
                ctx.setStrokeColor(darkStroke)
                ctx.setLineWidth(strokeWidth + 2 * scaleFactor)
                ctx.stroke(rect)
                ctx.setStrokeColor(orangeFill)
                ctx.setLineWidth(strokeWidth)
                ctx.stroke(rect)
            case .arrow:
                guard pts.count == 2 else { continue }
                let start = pts[0], end = pts[1]
                drawArrow(in: ctx, from: start, to: end, width: strokeWidth + 2 * scaleFactor, color: darkStroke, headLength: 14 * scaleFactor)
                drawArrow(in: ctx, from: start, to: end, width: strokeWidth, color: orangeFill, headLength: 14 * scaleFactor)
            case .freehand:
                guard pts.count >= 2 else { continue }
                for (w, c) in [(strokeWidth + 2 * scaleFactor, darkStroke), (strokeWidth, orangeFill)] {
                    ctx.beginPath()
                    ctx.move(to: pts[0])
                    for p in pts.dropFirst() { ctx.addLine(to: p) }
                    ctx.setStrokeColor(c)
                    ctx.setLineWidth(w)
                    ctx.strokePath()
                }
            }

            // Номер на оранжевом маркере с контрастной обводкой
            let anchor = ReportGeometry.pixelCoordinate(
                normalized: ReportGeometry.badgeAnchor(for: ann),
                widthPx: width,
                heightPx: height
            )
            let circleRect = CGRect(
                x: anchor.x - badgeRadius,
                y: anchor.y - badgeRadius,
                width: badgeRadius * 2,
                height: badgeRadius * 2
            )
            ctx.setFillColor(orangeFill)
            ctx.fillEllipse(in: circleRect)
            ctx.setStrokeColor(whiteStroke)
            ctx.setLineWidth(2.2 * scaleFactor)
            ctx.strokeEllipse(in: circleRect)

            // Текст номера в центре кружка (в неперевёрнутой системе для NSString.draw)
            drawBadgeNumber(ann.number, at: anchor, radius: badgeRadius, height: CGFloat(height), in: ctx)
        }

        ctx.restoreGState()

        guard let outImage = ctx.makeImage() else {
            throw ReportAPIError.localValidation("Не удалось получить итоговое изображение")
        }
        let rep = NSBitmapImageRep(cgImage: outImage)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw ReportAPIError.localValidation("Не удалось закодировать PNG")
        }
        return png
    }

    private static func drawArrow(
        in ctx: CGContext,
        from start: CGPoint,
        to end: CGPoint,
        width: CGFloat,
        color: CGColor,
        headLength: CGFloat
    ) {
        let angle = atan2(end.y - start.y, end.x - start.x)
        let spread: CGFloat = .pi / 6
        let p1 = CGPoint(x: end.x - headLength * cos(angle - spread), y: end.y - headLength * sin(angle - spread))
        let p2 = CGPoint(x: end.x - headLength * cos(angle + spread), y: end.y - headLength * sin(angle + spread))

        ctx.beginPath()
        ctx.move(to: start)
        ctx.addLine(to: end)
        ctx.move(to: p1)
        ctx.addLine(to: end)
        ctx.addLine(to: p2)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(width)
        ctx.strokePath()
    }

    private static func drawBadgeNumber(
        _ number: Int,
        at topLeftCenter: CGPoint,
        radius: CGFloat,
        height: CGFloat,
        in ctx: CGContext
    ) {
        ctx.saveGState()
        // Возвращаем обычную ориентацию для NSAttributedString
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: 0, y: -height)
        let centerY = height - topLeftCenter.y
        let font = NSFont.systemFont(ofSize: radius * 1.15, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(calibratedRed: 0.08, green: 0.08, blue: 0.10, alpha: 1.0)
        ]
        let str = NSAttributedString(string: "\(number)", attributes: attrs)
        let size = str.size()
        let drawPoint = CGPoint(x: topLeftCenter.x - size.width / 2, y: centerY - size.height / 2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        str.draw(at: drawPoint)
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
    }
}
