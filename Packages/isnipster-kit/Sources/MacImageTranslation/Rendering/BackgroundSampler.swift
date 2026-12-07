import CoreGraphics
import Foundation
import iSnipsterCore

/// 一张最长边 768px 的 RGBA 积分图。建表一次，每个矩形只读取四个累计值。
/// 所有缓冲属于单次渲染，不跨截图缓存像素。
struct BackgroundSampler {
    private let width: Int
    private let height: Int
    private let scaleX: CGFloat
    private let scaleY: CGFloat
    private let sums: [SIMD4<UInt32>]

    init?(image: CGImage, colorSpace: CGColorSpace) throws {
        let scale = min(1, 768 / CGFloat(max(image.width, image.height)))
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        let stride = width + 1
        var table = [SIMD4<UInt32>](repeating: .zero, count: stride * (height + 1))
        for y in 0..<height {
            if y.isMultiple(of: 32) { try ImageProcessingContext.checkCancellation() }
            var row = SIMD4<UInt32>.zero
            for x in 0..<width {
                let offset = y * context.bytesPerRow + x * 4
                row = row &+ SIMD4(UInt32(pixels[offset]), UInt32(pixels[offset + 1]),
                                  UInt32(pixels[offset + 2]), UInt32(pixels[offset + 3]))
                table[(y + 1) * stride + x + 1] = table[y * stride + x + 1] &+ row
            }
        }
        self.width = width
        self.height = height
        scaleX = CGFloat(width) / CGFloat(image.width)
        scaleY = CGFloat(height) / CGFloat(image.height)
        sums = table
    }

    func averageColor(in rect: CGRect, colorSpace: CGColorSpace) -> CGColor {
        let left = max(0, min(width - 1, Int(floor(rect.minX * scaleX))))
        let right = max(left + 1, min(width, Int(ceil(rect.maxX * scaleX))))
        // 输入是 Core Graphics 左下原点，位图行从顶部开始。
        let top = max(0, min(height - 1, Int(floor(CGFloat(height) - rect.maxY * scaleY))))
        let bottom = max(top + 1, min(height, Int(ceil(CGFloat(height) - rect.minY * scaleY))))
        let stride = width + 1
        let sum = (sums[bottom * stride + right] &+ sums[top * stride + left])
            &- sums[top * stride + right] &- sums[bottom * stride + left]
        guard sum.w > 0 else { return CGColor(gray: 0.92, alpha: 1) }
        // 先求预乘颜色和 alpha 的和，再恢复不透明背景色。
        let alpha = CGFloat(sum.w)
        return CGColor(colorSpace: colorSpace, components: [CGFloat(sum.x) / alpha,
            CGFloat(sum.y) / alpha, CGFloat(sum.z) / alpha, 1]) ?? CGColor(gray: 0.92, alpha: 1)
    }
}
