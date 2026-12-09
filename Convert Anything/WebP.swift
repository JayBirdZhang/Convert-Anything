import Accelerate
import CoreGraphics
import Foundation

/// Writes WebP images with Google's libwebp, which is built into the app (macOS can read WebP but not write it).
nonisolated enum WebP {
    /// `exif` is the photo's EXIF block (from `PhotoMetadata.exif`), put in the file next to the picture.
    static func write(_ image: CGImage, to url: URL, quality: Quality, exif: Data? = nil) throws {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw ConversionError.failed("Couldn't process this image.") }

        // Core Graphics premultiplies by alpha; WebP expects plain colors. Opaque images need no conversion.
        if image.hasAlpha {
            let converted = pixels.withUnsafeMutableBytes { buffer -> Bool in
                var vector = vImage_Buffer(data: buffer.baseAddress, height: vImagePixelCount(height),
                                           width: vImagePixelCount(width), rowBytes: width * 4)
                return vImageUnpremultiplyData_RGBA8888(&vector, &vector, vImage_Flags(kvImageNoFlags)) == kvImageNoError
            }
            guard converted else { throw ConversionError.failed("Couldn't process this image.") }
        }

        var output: UnsafeMutablePointer<UInt8>?
        let size = WebPEncodeRGBA(pixels, Int32(width), Int32(height), Int32(width * 4), Float(quality.webpQuality), &output)
        guard size > 0, let output else { throw ConversionError.failed("Couldn't write the WebP file.") }
        defer { WebPFree(output) }
        let encoded = Data(bytes: output, count: size)
        try (exif.flatMap { adding($0, to: encoded, width: width, height: height) } ?? encoded).write(to: url)
    }

    /// Any image macOS can read → WebP, with its EXIF rotation applied and scaled down for "Smaller files".
    /// The photo's EXIF, location and camera details go along, as they do for the other image formats.
    static func write(imageAt input: URL, to url: URL, quality: Quality) throws {
        let (image, properties) = try ImageConversion.decode(input, quality: quality)
        try write(image, to: url, quality: quality, exif: PhotoMetadata.exif(PhotoMetadata.carried(properties, image: image), width: image.width, height: image.height))
    }

    /// The encoded file with an EXIF chunk after the picture. libwebp has no call for it short of its separate
    /// mux library, and the container is simple: a "VP8X" header chunk that says what the file holds (libwebp
    /// writes one itself when there's transparency), then the picture's chunks, then "EXIF".
    private static func adding(_ exif: Data, to file: Data, width: Int, height: Int) -> Data? {
        guard file.count > 20, file.prefix(4) == Data("RIFF".utf8), file[8..<12] == Data("WEBP".utf8),
              exif.count < 0xFF00_0000 else { return nil }
        var body = Data(file[12...])
        if body.prefix(4) == Data("VP8X".utf8) {
            body[body.startIndex + 8] |= 0x08                    // Flags: has EXIF
        } else {
            var header = Data("VP8X".utf8)
            header.append(littleEndian: 10)
            header.append(contentsOf: [0x08, 0, 0, 0])
            header.append(littleEndian24: width - 1)
            header.append(littleEndian24: height - 1)
            body = header + body
        }
        body.append(Data("EXIF".utf8))
        body.append(littleEndian: UInt32(exif.count))
        body.append(exif)
        if exif.count % 2 == 1 { body.append(0) }
        var result = Data("RIFF".utf8)
        result.append(littleEndian: UInt32(body.count + 4))
        result.append(Data("WEBP".utf8))
        result.append(body)
        return result
    }
}

private nonisolated extension Data {
    mutating func append(littleEndian value: UInt32) {
        append(contentsOf: [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 24)])
    }

    mutating func append(littleEndian24 value: Int) {
        append(contentsOf: [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value >> 16 & 0xFF)])
    }
}
