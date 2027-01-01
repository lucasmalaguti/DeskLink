import Foundation

/// Companion to main Mac: whether its camera may be used now. Never sent while the option is off.
struct CameraOffer: Codable, Equatable {
    let available: Bool
}

/// Main Mac to companion. The camera is on only while `wanted` is true.
struct CameraStatus: Codable, Equatable {
    let wanted: Bool
    let message: String
    /// The main Mac cannot continue from the images it has: send a complete one.
    var keyFrame: Bool? = nil
}

/// Independent of the size of the shared screen, but not of the network.
struct CameraFormat: Equatable {
    let width: Int
    let height: Int
    let frameRate: Double
    let bitRate: Int

    init(quality: VideoQualityProfile) {
        switch quality {
        case .responsive, .balanced, .quality: (width, height, frameRate, bitRate) = (1920, 1080, 30, 8_000_000)
        case .wifi: (width, height, frameRate, bitRate) = (1280, 720, 30, 2_000_000)
        case .wifiLight, .wifiMinimum: (width, height, frameRate, bitRate) = (1280, 720, 15, 1_000_000)
        }
    }
}

/// One compressed image. A complete one carries everything a decoder needs to begin with it.
struct CameraPacket {
    static let maximumSize = 4 * 1_024 * 1_024
    /// H.264: SPS and PPS. Nil in the images which depend on earlier ones.
    let parameterSets: [Data]?
    let sample: Data

    var encoded: Data {
        var result = Data(capacity: sample.count + 256)
        result.append(1)
        let sets = parameterSets ?? []
        result.append(UInt8(clamping: sets.count))
        for set in sets.prefix(255) {
            result.append(UInt8(truncatingIfNeeded: set.count >> 8))
            result.append(UInt8(truncatingIfNeeded: set.count))
            result.append(set)
        }
        result.append(sample)
        return result
    }

    init(parameterSets: [Data]?, sample: Data) {
        self.parameterSets = parameterSets
        self.sample = sample
    }

    init?(data: Data) {
        guard data.count > 2, data.count <= Self.maximumSize else { return nil }
        var rest = data[...]
        guard rest.removeFirst() == 1 else { return nil }
        let count = Int(rest.removeFirst())
        guard count == 0 || count == 2 else { return nil }
        var sets: [Data] = []
        for _ in 0..<count {
            guard rest.count > 2 else { return nil }
            let length = Int(rest.removeFirst()) << 8 | Int(rest.removeFirst())
            guard length > 0, rest.count > length else { return nil }
            sets.append(Data(rest.prefix(length)))
            rest = rest.dropFirst(length)
        }
        guard !rest.isEmpty else { return nil }
        parameterSets = count == 0 ? nil : sets
        sample = Data(rest)
    }
}
