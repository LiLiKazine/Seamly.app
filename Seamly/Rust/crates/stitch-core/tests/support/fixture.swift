// Host-only oracle input. Writes width, height (LE u32), then the pixels. Convert the repository's tagged PNG to the same sRGB
// premultiplied BGRA layout the Photos adapter supplies, without resampling it.
import CoreGraphics
import Foundation
import ImageIO

let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
      let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
        bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
      ) else { exit(1) }
context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
// Width and height first, little-endian u32, so the caller need not know the frame size.
var header = Data()
withUnsafeBytes(of: UInt32(image.width).littleEndian) { header.append(contentsOf: $0) }
withUnsafeBytes(of: UInt32(image.height).littleEndian) { header.append(contentsOf: $0) }
FileHandle.standardOutput.write(header)
FileHandle.standardOutput.write(Data(bytes: context.data!, count: image.height * context.bytesPerRow))
