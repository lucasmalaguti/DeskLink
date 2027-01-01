import CoreMedia
import CoreVideo
import Foundation

/// A sharp image is too large for one hardware encoder at 120 fps. The main Mac encodes
/// its upper and lower halves at the same time; the companion puts them together again
/// before showing anything, so both halves on screen always belong to the same moment.
enum VideoHalves {
    /// Whole coding blocks of 32 lines keep the join on a block boundary.
    static func topHeight(of height: Int) -> Int { max(32, Int((Double(height) / 64).rounded()) * 32) }

    static func pack(_ top: Data, _ bottom: Data) -> Data {
        var result = Data(capacity: 4 + top.count + bottom.count)
        var length = UInt32(top.count).bigEndian
        withUnsafeBytes(of: &length) { result.append(contentsOf: $0) }
        result.append(top)
        result.append(bottom)
        return result
    }

    static func unpack(_ sample: Data) -> (top: Data, bottom: Data)? {
        guard sample.count > 4 else { return nil }
        let length = sample.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, length < sample.count - 4 else { return nil }
        let body = sample.dropFirst(4)
        return (Data(body.prefix(length)), Data(body.dropFirst(length)))
    }

    static func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ] as [CFString: Any] as CFDictionary, &pool)
        return pool
    }

    static func makeBuffer(from pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        return CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess ? buffer : nil
    }

    /// Copies an even number of lines between two images of the same width and format,
    /// with everything that describes their colors.
    static func copyLines(_ count: Int, from source: CVPixelBuffer, at sourceLine: Int,
                          to target: CVPixelBuffer, at targetLine: Int) -> Bool {
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width = CVPixelBufferGetWidth(source)
        guard CVPixelBufferGetPixelFormatType(source) == format, CVPixelBufferGetPixelFormatType(target) == format,
              CVPixelBufferGetWidth(target) == width, count > 0, sourceLine >= 0, targetLine >= 0,
              [count, sourceLine, targetLine].allSatisfy({ $0 % 2 == 0 }),
              sourceLine + count <= CVPixelBufferGetHeight(source), targetLine + count <= CVPixelBufferGetHeight(target),
              CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(target, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(target, []) }
        for plane in 0..<2 {
            guard let from = CVPixelBufferGetBaseAddressOfPlane(source, plane),
                  let to = CVPixelBufferGetBaseAddressOfPlane(target, plane) else { return false }
            // The second plane has one line of color for every two lines of the image.
            let shift = plane, lines = count >> shift
            let fromRow = CVPixelBufferGetBytesPerRowOfPlane(source, plane), toRow = CVPixelBufferGetBytesPerRowOfPlane(target, plane)
            let first = from + (sourceLine >> shift) * fromRow, last = to + (targetLine >> shift) * toRow
            if fromRow == toRow { memcpy(last, first, fromRow * (lines - 1) + min(fromRow, (width + 1) & ~1)) }
            else { for line in 0..<lines { memcpy(last + line * toRow, first + line * fromRow, (width + 1) & ~1) } }
        }
        CVBufferPropagateAttachments(source, target)
        // These describe the size of the source, not of the target.
        for key in [kCVImageBufferCleanApertureKey, kCVImageBufferDisplayDimensionsKey] { CVBufferRemoveAttachment(target, key) }
        return true
    }
}

/// Puts together what the encoders return for each image. Pure: no VideoToolbox here.
struct VideoPartAssembler {
    enum Part {
        case image(Data, isKeyFrame: Bool, parameterSets: [Data]?)
        case failure(String)
    }
    enum Whole {
        case image([Data], isKeyFrame: Bool, parameterSets: [[Data]])
        case failure(String)
    }

    let parts: Int
    private var pending: [Int: [Part?]] = [:]
    /// The other half of a lost image is a reference for later ones, and the companion
    /// never received it: only a complete image encoded after this one can continue.
    private var lost: Int?

    init(parts: Int) { self.parts = parts }

    var needsKeyFrame: Bool { lost != nil }

    mutating func begin(_ index: Int) { pending[index] = Array(repeating: nil, count: parts) }

    /// Nil until every part of this image has an outcome; then exactly one result.
    mutating func finish(_ index: Int, part: Int, _ outcome: Part) -> Whole? {
        guard pending[index] != nil else { return nil }
        pending[index]![part] = outcome
        let finished = pending[index]!.compactMap { $0 }
        guard finished.count == parts else { return nil }
        pending[index] = nil

        var samples: [Data] = [], sets: [[Data]] = [], isKeyFrame = true
        for outcome in finished {
            switch outcome {
            case .failure(let message):
                if parts > 1 { lost = max(lost ?? index, index) }
                return .failure(message)
            case .image(let data, let key, let parameterSets):
                samples.append(data)
                isKeyFrame = isKeyFrame && key
                if let parameterSets { sets.append(parameterSets) }
            }
        }
        if let lost {
            guard isKeyFrame, index > lost else {
                return .failure("Frame abandoned after losing one half; waiting for a complete one.")
            }
            self.lost = nil
        }
        return .image(samples, isKeyFrame: isKeyFrame, parameterSets: sets)
    }
}
