import AppKit
import Foundation

/// Снимок окна, сделанный до показа редактора (через AppKit `cacheDisplay`, без системных разрешений).
struct ReportCapturedImage {
    let pngData: Data
    let widthPx: Int
    let heightPx: Int
    let widthPt: Double
    let heightPt: Double
    let backingScale: Double
    let uiScale: Double
}

enum ReportCapture {
    /// Снимает `contentView` активного окна до показа формы редактора.
    /// Не использует `CGWindowListCreateImage` / `ScreenCaptureKit`, поэтому не требует системного разрешения «Запись экрана».
    @MainActor
    static func captureWindow(_ window: NSWindow?) -> ReportCapturedImage? {
        guard let targetWindow = window ?? NSApp.keyWindow ?? NSApp.mainWindow,
              let view = targetWindow.contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        view.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }

        let backingScale = max(Double(targetWindow.backingScaleFactor), 1.0)
        let widthPx = rep.pixelsWide > 0 ? rep.pixelsWide : Int(round(Double(bounds.width) * backingScale))
        let heightPx = rep.pixelsHigh > 0 ? rep.pixelsHigh : Int(round(Double(bounds.height) * backingScale))
        return ReportCapturedImage(
            pngData: png,
            widthPx: widthPx,
            heightPx: heightPx,
            widthPt: Double(bounds.width),
            heightPt: Double(bounds.height),
            backingScale: backingScale,
            uiScale: 1.0
        )
    }

    /// Создаёт тестовый синтетический снимок заданного размера и масштаба (для изолированных тестов).
    static func makeSyntheticPNG(widthPx: Int, heightPx: Int, backingScale: Double = 2.0) -> ReportCapturedImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: widthPx,
            height: heightPx,
            bitsPerComponent: 8,
            bytesPerRow: widthPx * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.11, green: 0.12, blue: 0.16, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: widthPx, height: heightPx))
        ctx.setFillColor(CGColor(red: 0.22, green: 0.30, blue: 0.48, alpha: 1))
        ctx.fill(CGRect(x: widthPx / 8, y: heightPx / 8, width: widthPx * 3 / 4, height: heightPx * 3 / 4))
        let cgImage = ctx.makeImage()!
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let png = rep.representation(using: .png, properties: [:])!
        return ReportCapturedImage(
            pngData: png,
            widthPx: widthPx,
            heightPx: heightPx,
            widthPt: Double(widthPx) / backingScale,
            heightPt: Double(heightPx) / backingScale,
            backingScale: backingScale,
            uiScale: 1.0
        )
    }
}
