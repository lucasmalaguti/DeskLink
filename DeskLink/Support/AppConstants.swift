import Foundation
import Network

enum AppConstants {
    static let protocolVersion = 7
    static let defaultPort: NWEndpoint.Port = 45_831
    static let bonjourType = "_desklink._tcp"
    static let maximumFrameSize = 16 * 1_024 * 1_024
}
