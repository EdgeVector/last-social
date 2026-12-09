import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A synthetic JPEG made on this phone. The Photo key is the SHA-256 of these
/// bytes. GPS and other EXIF (JPEG APP1) are not in the file.
struct PhotoDraft: Sendable {
    var jpeg: Data
    var sha256: String
    var width: Int
    var height: Int

    static let thumbnailLimit = 64 * 1024

    static func make() throws -> PhotoDraft {
        let width = 32
        let height = 24
        let rendered = try render(width: width, height: height)
        let jpeg = stripApp1(rendered)
        guard jpeg.count >= 4, jpeg[0] == 0xFF, jpeg[1] == 0xD8 else {
            throw PhoneError("the synthetic photo is not a JPEG")
        }
        guard jpeg.count <= thumbnailLimit else {
            throw PhoneError("the synthetic photo is larger than 64 KiB")
        }
        if jpeg.range(of: Data("Exif\u{0}\u{0}".utf8)) != nil {
            throw PhoneError("the synthetic photo still carries EXIF")
        }
        let digest = SHA256.hash(data: jpeg).map { String(format: "%02x", $0) }.joined()
        return PhotoDraft(jpeg: jpeg, sha256: digest, width: width, height: height)
    }

    /// The social/Photo fields M1 writes. GPS is absent, not stored as zero.
    func recordFields(takenAt: String) -> [String: any Sendable] {
        [
            "photo_taken_at": takenAt,
            "photo_caption": "",
            "image_width_pixels": width,
            "image_height_pixels": height,
            "file_media_type": "image/jpeg",
            "file_size_bytes": jpeg.count,
            "camera_make": "",
            "camera_model": "",
        ]
    }

    private static func render(width: Int, height: Int) throws -> Data {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw PhoneError("could not draw the synthetic photo")
        }
        context.setFillColor(red: 0.18, green: 0.45, blue: 0.78, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else {
            throw PhoneError("could not draw the synthetic photo")
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil
        ) else {
            throw PhoneError("could not encode the synthetic photo")
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw PhoneError("could not encode the synthetic photo")
        }
        return data as Data
    }

    /// Drop JPEG APP1 segments. That is where EXIF, including GPS, lives.
    private static func stripApp1(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else {
            return data
        }
        var out = Data([0xFF, 0xD8])
        var index = 2
        while index + 1 < bytes.count {
            if bytes[index] != 0xFF {
                out.append(contentsOf: bytes[index...])
                break
            }
            let marker = bytes[index + 1]
            if marker == 0xD9 || marker == 0xDA {
                out.append(contentsOf: bytes[index...])
                break
            }
            if marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7) {
                out.append(contentsOf: [0xFF, marker])
                index += 2
                continue
            }
            guard index + 3 < bytes.count else { break }
            let length = (Int(bytes[index + 2]) << 8) | Int(bytes[index + 3])
            guard length >= 2, index + 2 + length <= bytes.count else { break }
            if marker != 0xE1 {
                out.append(contentsOf: bytes[index..<(index + 2 + length)])
            }
            index += 2 + length
        }
        return out
    }
}
