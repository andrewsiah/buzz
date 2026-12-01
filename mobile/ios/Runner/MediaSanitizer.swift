import Foundation
import ImageIO
import UIKit

private enum MediaSanitizationError: Error {
  case invalidPng
  case invalidJpeg
}

enum MediaSanitizer {
  private static let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
  private static let allowedPngAncillaryChunks: Set<String> = [
    "cHRM", "gAMA", "sBIT", "sRGB", "bKGD", "hIST", "tRNS", "sPLT", "acTL", "fcTL", "fdAT",
  ]

  /// Longest edge, in pixels, of a photo sent from the composer. 2048 px is
  /// sharper than any phone screen shows a chat photo, and keeps a 12-48 MP
  /// camera photo near 0.5 MB instead of 5-25 MB.
  static let photoMaxPixelSize = 2048
  /// JPEG quality for sent photos (0.8 is visually lossless at chat sizes).
  static let photoJpegQuality: CGFloat = 0.8

  static func sanitizeImage(_ image: UIImage, mimeType: String) throws -> Data? {
    switch mimeType {
    case "image/png":
      guard let image = renderInSRGB(image), let encoded = image.pngData() else { return nil }
      return try scrubPng(encoded)
    case "image/jpeg":
      return try encodeJpeg(image)
    case "image/webp":
      guard let image = renderInSRGB(image), let encoded = image.pngData() else { return nil }
      return try scrubPng(encoded)
    default:
      return nil
    }
  }

  static func encodeJpeg(_ image: UIImage, quality: CGFloat = 1.0) throws -> Data? {
    guard
      let image = renderInSRGB(image),
      let encoded = image.jpegData(compressionQuality: quality)
    else {
      return nil
    }
    return try scrubJpeg(encoded)
  }

  /// Decodes a picked photo (JPEG, HEIC, ...) straight to at most
  /// `maxPixelSize` on its longest edge, upright, and re-encodes it as a
  /// metadata-free sRGB JPEG. ImageIO's thumbnail decode never builds the
  /// full-resolution bitmap, so this is fast and light on memory, and it
  /// never upscales a smaller photo.
  ///
  /// A JPEG that already fits, is upright and sRGB is sent as itself with
  /// its metadata scrubbed when that is smaller than the re-encode, so an
  /// already-compressed photo is never bloated or recompressed.
  static func encodePhotoJpeg(
    _ data: Data,
    maxPixelSize: Int = photoMaxPixelSize,
    quality: CGFloat = photoJpegQuality
  ) throws -> Data? {
    guard let image = downscaledImage(data, maxPixelSize: maxPixelSize),
      let encoded = try encodeJpeg(image, quality: quality)
    else { return nil }
    if let original = keepableOriginalJpeg(data, maxPixelSize: maxPixelSize),
      original.count <= encoded.count
    {
      return original
    }
    return encoded
  }

  /// [data] with its metadata scrubbed, when sending it as is shows the same
  /// picture as the re-encode: a JPEG within `maxPixelSize`, upright (the
  /// scrub drops the EXIF orientation) and RGB in sRGB or untagged (the scrub
  /// drops the color profile). Nil otherwise.
  private static func keepableOriginalJpeg(_ data: Data, maxPixelSize: Int) -> Data? {
    guard
      data.count >= 3, data[data.startIndex] == 0xFF,
      data[data.startIndex + 1] == 0xD8,
      let source = CGImageSourceCreateWithData(
        data as CFData,
        [kCGImageSourceShouldCache: false] as CFDictionary
      ),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
        as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      max(width, height) <= maxPixelSize,
      (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
      (properties[kCGImagePropertyColorModel] as? String) == (kCGImagePropertyColorModelRGB as String)
    else {
      return nil
    }
    if let profile = properties[kCGImagePropertyProfileName] as? String,
      !profile.contains("sRGB")
    {
      return nil
    }
    return try? scrubJpeg(data)
  }

  static func downscaledImage(_ data: Data, maxPixelSize: Int) -> UIImage? {
    guard
      let source = CGImageSourceCreateWithData(
        data as CFData,
        [kCGImageSourceShouldCache: false] as CFDictionary
      ),
      let cgImage = CGImageSourceCreateThumbnailAtIndex(
        source,
        0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceShouldCacheImmediately: true,
          kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary
      )
    else {
      return nil
    }
    return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
  }

  private static func renderInSRGB(_ image: UIImage) -> UIImage? {
    guard image.size.width > 0, image.size.height > 0 else { return nil }
    let format = UIGraphicsImageRendererFormat()
    format.scale = image.scale
    format.opaque = false
    format.preferredRange = .standard
    return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: image.size))
    }
  }

  static func scrubPng(_ data: Data) throws -> Data {
    let data = Data(data)
    guard data.count >= pngSignature.count, data.prefix(pngSignature.count) == pngSignature else {
      throw MediaSanitizationError.invalidPng
    }

    var output = pngSignature
    var offset = pngSignature.count
    while offset < data.count {
      guard data.count - offset >= 12 else {
        throw MediaSanitizationError.invalidPng
      }

      let payloadLengthValue = try readUInt32BigEndian(data, at: offset)
      guard
        let payloadLength = Int(exactly: payloadLengthValue),
        payloadLength <= data.count - offset - 12
      else {
        throw MediaSanitizationError.invalidPng
      }
      let chunkLength = payloadLength + 12
      let typeStart = offset + 4
      let typeEnd = typeStart + 4
      let typeBytes = data[typeStart..<typeEnd]
      guard let type = String(bytes: typeBytes, encoding: .ascii) else {
        throw MediaSanitizationError.invalidPng
      }

      let isAncillary = typeBytes[typeBytes.startIndex] & 0x20 != 0
      if !isAncillary || allowedPngAncillaryChunks.contains(type) {
        output.append(data[offset..<(offset + chunkLength)])
      }

      offset += chunkLength
      if type == "IEND" {
        return output
      }
    }

    throw MediaSanitizationError.invalidPng
  }

  static func scrubJpeg(_ data: Data) throws -> Data {
    let data = Data(data)
    guard data.count >= 2, data[0] == 0xFF, data[1] == 0xD8 else {
      throw MediaSanitizationError.invalidJpeg
    }

    var output = Data([0xFF, 0xD8])
    var offset = 2
    var inScan = false
    while offset < data.count {
      if inScan, data[offset] != 0xFF {
        let nextMarker = data[offset...].firstIndex(of: 0xFF) ?? data.endIndex
        output.append(data[offset..<nextMarker])
        offset = nextMarker
        continue
      }
      guard data[offset] == 0xFF else {
        throw MediaSanitizationError.invalidJpeg
      }

      let markerStart = offset
      while offset < data.count, data[offset] == 0xFF {
        offset += 1
      }
      guard offset < data.count else {
        throw MediaSanitizationError.invalidJpeg
      }

      let marker = data[offset]
      offset += 1
      if inScan, marker == 0x00 {
        output.append(data[markerStart..<offset])
        continue
      }
      if (0xD0...0xD7).contains(marker) || marker == 0x01 {
        output.append(data[markerStart..<offset])
        continue
      }
      if marker == 0xD9 {
        output.append(data[markerStart..<offset])
        return output
      }
      guard marker != 0xD8, data.count - offset >= 2 else {
        throw MediaSanitizationError.invalidJpeg
      }

      let segmentLength = try readUInt16BigEndian(data, at: offset)
      guard segmentLength >= 2, Int(segmentLength) <= data.count - offset else {
        throw MediaSanitizationError.invalidJpeg
      }
      let segmentEnd = offset + Int(segmentLength)
      if shouldKeepJpegSegment(marker, data: data, payload: (offset + 2)..<segmentEnd) {
        output.append(data[markerStart..<segmentEnd])
      }

      offset = segmentEnd
      inScan = marker == 0xDA
    }

    throw MediaSanitizationError.invalidJpeg
  }

  private static func shouldKeepJpegSegment(
    _ marker: UInt8,
    data: Data,
    payload: Range<Int>
  ) -> Bool {
    switch marker {
    case 0xE0:
      guard
        payload.count >= 14,
        data[payload.lowerBound..<(payload.lowerBound + 5)].elementsEqual([
          0x4A, 0x46, 0x49, 0x46, 0x00,
        ])
      else {
        return false
      }
      let thumbnailWidth = Int(data[payload.lowerBound + 12])
      let thumbnailHeight = Int(data[payload.lowerBound + 13])
      // A JFIF thumbnail can show the uncropped original of an edited
      // photo, so only a thumbnail-free JFIF header is kept.
      return thumbnailWidth == 0 && thumbnailHeight == 0 && payload.count == 14
    case 0xEE:
      return payload.count == 12
        && data[payload.lowerBound..<(payload.lowerBound + 5)].elementsEqual([
          0x41, 0x64, 0x6F, 0x62, 0x65,
        ])
    case 0xE1...0xED, 0xEF, 0xFE:
      return false
    default:
      return true
    }
  }

  private static func readUInt16BigEndian(_ data: Data, at offset: Int) throws -> UInt16 {
    guard data.count - offset >= 2 else {
      throw MediaSanitizationError.invalidJpeg
    }
    return UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
  }

  private static func readUInt32BigEndian(_ data: Data, at offset: Int) throws -> UInt32 {
    guard data.count - offset >= 4 else {
      throw MediaSanitizationError.invalidPng
    }
    return UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16
      | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
  }
}
