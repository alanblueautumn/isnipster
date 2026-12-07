import MacShared
// 阅读路线
// 一次生成背景采样表，各文字框常数时间取色；字号测量提前收敛，最终按原分辨率合成。
// 官方参考（Core Graphics）：https://developer.apple.com/documentation/coregraphics

import CoreGraphics
import CoreText
import Foundation
import ImageTranslationFeature
import iSnipsterCore

// CoreText 类似脱离 DOM 的文字排版引擎；先测量字号，再将译文写进位图区域。
// 这里的圆角、内边距和颜色作用于导出图片，不是窗口 CSS；调整它们会直接改变最终图片。

/// 将译文直接合成到原图，而不是返回单独的翻译弹窗。
///
/// 用扩大采样区域的平均色覆盖原文，再选择深/浅色绘制译文。
/// 这是色块覆盖，不是背景修复；纹理或渐变背景可能留下可见补丁。
///
/// 渲染器是 actor：字体可复用，每次 render 使用独立采样表和输出缓冲区。
/// 整个过程只操作内存中的像素，没有文件 URL，也没有网络请求。
public actor CoreGraphicsTranslationRenderer: ImageTranslationRendering {
    private var fonts: [Int: CTFont] = [:]
    private let outputColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    public init() {}

    public func render(
        image: RasterImage,
        regions: [TranslatedTextRegion]
    ) async throws -> RasterImage {
        try ImageProcessingContext.checkCancellation()
        let width = image.cgImage.width
        let height = image.cgImage.height
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: outputColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw AppFailure.operationFailed(AppText.text("无法创建图片翻译渲染缓冲区"))
        }

        let imageBounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(image.cgImage, in: imageBounds)
        let sampling = ProcessingMeasurement("translation.backgroundSampling")
        let sampler = try BackgroundSampler(image: image.cgImage, colorSpace: outputColorSpace)
        sampling.finish(width: width, height: height, count: regions.count)

        // 每个 OCR 区域执行三步：坐标换算 -> 背景覆盖 -> 自适应字号绘制译文。
        for region in regions {
            // 用户按 Esc 关闭截图时及时停止后续区域渲染，避免后台继续占用大图缓冲。
            try ImageProcessingContext.checkCancellation()
            let rect = pixelRect(from: region.normalizedRect, width: width, height: height)
                .insetBy(dx: -4, dy: -3)
                .intersection(imageBounds)
            guard rect.width >= 4, rect.height >= 4 else { continue }

            // 不直接用文字框内部取色：里面包含深色/浅色字形，会把补丁颜色带偏。
            // 扩大采样范围后，周围真实背景占比更高；最终仍只覆盖原 OCR 矩形。
            let sampleRect = rect.insetBy(
                dx: -max(4, rect.width * 0.10),
                dy: -max(4, rect.height * 0.35)
            ).intersection(imageBounds)
            let background = sampler?.averageColor(in: sampleRect, colorSpace: outputColorSpace)
                ?? CGColor(gray: 0.92, alpha: 1)
            // 覆盖层设为不透明，避免原文字形透过背景色。
            context.setFillColor(background.copy(alpha: 1) ?? background)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil))
            context.fillPath()

            let luminance = 0.2126 * background.componentsValue(at: 0)
                + 0.7152 * background.componentsValue(at: 1)
                + 0.0722 * background.componentsValue(at: 2)
            let foreground = luminance > 0.55
                ? CGColor(gray: 0.05, alpha: 1)
                : CGColor(gray: 0.98, alpha: 1)
            drawText(region.translatedText, in: rect.insetBy(dx: 3, dy: 2), color: foreground, context: context)
        }

        try ImageProcessingContext.checkCancellation()
        guard let output = context.makeImage() else {
            throw AppFailure.operationFailed(AppText.text("无法生成图片翻译结果"))
        }
        return RasterImage(cgImage: output)
    }

    private func pixelRect(from normalized: CGRect, width: Int, height: Int) -> CGRect {
        // Vision 与 Core Graphics 都使用左下原点，因此这里无需再次翻转 Y 轴。
        CGRect(
            x: normalized.minX * CGFloat(width),
            y: normalized.minY * CGFloat(height),
            width: normalized.width * CGFloat(width),
            height: normalized.height * CGFloat(height)
        ).integral
    }

    private func font(size: CGFloat) -> CTFont {
        let key = Int((size * 4).rounded())
        if let cached = fonts[key] { return cached }
        let result = CTFontCreateWithName("Helvetica Neue" as CFString, CGFloat(key) / 4, nil)
        if fonts.count >= 128 { fonts.removeAll(keepingCapacity: true) }
        fonts[key] = result
        return result
    }

    private func drawText(_ text: String, in rect: CGRect, color: CGColor, context: CGContext) {
        guard rect.width > 0, rect.height > 0, !text.isEmpty else { return }
        let fontSize = fittingFontSize(for: text, in: rect)
        // 创建 CoreText 字体供位图排版使用；SwiftUI Font、AppKit NSFont 与 CTFont 属于不同 API 层。
        let font = self.font(size: fontSize)
        let attributed = NSAttributedString(
            string: text,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ]
        )
        // CoreText 根据带字体/颜色的文本创建排版器；后续用指定宽高求换行并生成绘制 frame。
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let path = CGPath(rect: rect, transform: nil)
        let frame = CTFramesetterCreateFrame(
            framesetter,
            // Core Foundation 的范围用整数位置/长度；文字排版处通常对应 UTF-16，不要直接用 Swift Character 数替换。
            CFRange(location: 0, length: attributed.length),
            path,
            nil
        )
        // 把排版后的字形绘入当前 CGContext；位置由 CoreText frame 的路径和上下文坐标变换共同决定。
        CTFrameDraw(frame, context)
    }

    private func fittingFontSize(for text: String, in rect: CGRect) -> CGFloat {
        let upperBound = min(max(rect.height * 0.72, 11), 34)
        // 常见短文本一次测量即可；长文本收敛到半像素，不固定执行 7 轮。
        if fits(text, size: upperBound, in: rect) { return upperBound }
        var low: CGFloat = 8
        var high = upperBound
        while high - low > 0.5 {
            let candidate = (low + high) / 2
            if fits(text, size: candidate, in: rect) { low = candidate }
            else { high = candidate }
        }
        return low
    }

    private func fits(_ text: String, size: CGFloat, in rect: CGRect) -> Bool {
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font(size: size)
        ])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        var fitted = CFRange()
        let measured = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: attributed.length), nil,
            CGSize(width: rect.width, height: CGFloat.greatestFiniteMagnitude), &fitted)
        return fitted.length == attributed.length && measured.height <= rect.height
    }

}

private extension CGColor {
    func componentsValue(at index: Int) -> CGFloat {
        guard let components else { return 0.5 }
        if numberOfComponents == 2 {
            return components[0]
        }
        return components[min(index, numberOfComponents - 1)]
    }
}
