import Darwin
import Foundation
import NetworkExtension

@MainActor
enum CameraWiFiJoiner {
    static var isSupportedByBuild: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "CameraAutomaticWiFiJoin") as? String)?.uppercased() == "YES"
    }
    static func join(_ credentials: CameraWiFiCredentials) async throws {
        let configuration = NEHotspotConfiguration(ssid: credentials.ssid,
                                                   passphrase: credentials.password,
                                                   isWEP: false)
        // Persistent association avoids joinOnce's app-background disconnection behavior.
        configuration.joinOnce = false
        do {
            try await NEHotspotConfigurationManager.shared.apply(configuration)
        } catch {
            let failure = error as NSError
            if failure.domain == NEHotspotConfigurationErrorDomain,
               failure.code == NEHotspotConfigurationError.alreadyAssociated.rawValue { return }
            throw error
        }
    }
}

enum CameraNetworkRoute {
    /// The camera exposes PTP/IP on its private Wi-Fi subnet. Waiting for a local IPv4
    /// address in that subnet keeps the app out of a long PTP connect while iOS is still
    /// associating with the camera access point.
    static func waitForIPv4Route(to host: String, timeout: Duration) async -> Bool {
        var parsedHost = in_addr()
        if inet_pton(AF_INET, host, &parsedHost) != 1 {
            // DNS or IPv6 endpoints cannot be matched against an IPv4 interface mask.
            return true
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if hasIPv4Route(to: host) { return true }
            do { try await Task.sleep(for: .milliseconds(250)) }
            catch { return false }
        }
        return hasIPv4Route(to: host)
    }

    static func hasIPv4Route(to host: String) -> Bool {
        var target = in_addr()
        guard inet_pton(AF_INET, host, &target) == 1 else { return false }
        let targetAddress = UInt32(bigEndian: target.s_addr)

        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return false }
        defer { freeifaddrs(interfaces) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = cursor {
            defer { cursor = interface.pointee.ifa_next }
            guard let addressPointer = interface.pointee.ifa_addr,
                  let maskPointer = interface.pointee.ifa_netmask,
                  interface.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  interface.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  addressPointer.pointee.sa_family == UInt8(AF_INET),
                  maskPointer.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var address = sockaddr_in()
            var mask = sockaddr_in()
            memcpy(&address, addressPointer, MemoryLayout<sockaddr_in>.size)
            memcpy(&mask, maskPointer, MemoryLayout<sockaddr_in>.size)
            let localAddress = UInt32(bigEndian: address.sin_addr.s_addr)
            let networkMask = UInt32(bigEndian: mask.sin_addr.s_addr)
            if (localAddress & networkMask) == (targetAddress & networkMask) {
                return true
            }
        }
        return false
    }
}
