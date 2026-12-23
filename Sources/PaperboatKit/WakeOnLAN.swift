import Darwin
import Foundation

/// One of the Mac's network interfaces, as a device needs it to wake the
/// Mac from sleep: its hardware address, and where on its subnet a packet
/// reaches every machine. The host names them in `Welcome.wake`.
public struct WakeTarget: Codable, Equatable, Hashable {
    /// "a4:83:e7:12:34:56"
    public var hardware: String
    /// The IPv4 subnet's broadcast address ("192.0.2.255"); nil when it had none.
    public var broadcast: String?

    public init(hardware: String, broadcast: String?) {
        self.hardware = hardware
        self.broadcast = broadcast
    }
}

/// Wake-on-LAN: the standard "magic packet" (six bytes of 0xFF, then the
/// hardware address sixteen times) sent by UDP to port 9, to the subnet's
/// broadcast address and to 255.255.255.255. A Mac with "Wake for network
/// access" on wakes when its interface sees one.
public enum WakeOnLAN {
    public static let port: UInt16 = 9
    /// The broadcast that stays on the local network, whatever the subnet.
    public static let everywhere = "255.255.255.255"
    /// The host names no more interfaces than this.
    static let maxTargets = 4

    /// "a4:83:e7:12:34:56" or "A4-83-E7-12-34-56" as six bytes.
    public static func hardwareBytes(_ text: String) -> [UInt8]? {
        let parts = text.split(whereSeparator: { $0 == ":" || $0 == "-" })
        guard parts.count == 6 else { return nil }
        let bytes = parts.compactMap { $0.count <= 2 ? UInt8($0, radix: 16) : nil }
        return bytes.count == 6 ? bytes : nil
    }

    public static func hardwareText(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    /// The 102 bytes that wake the interface with this address.
    public static func packet(for hardware: [UInt8]) -> Data {
        precondition(hardware.count == 6)
        var bytes = [UInt8](repeating: 0xFF, count: 6)
        for _ in 0..<16 { bytes += hardware }
        return Data(bytes)
    }

    /// Where the packets go: each subnet's broadcast address and the local
    /// network's, once each.
    public static func destinations(for targets: [WakeTarget]) -> [String] {
        var seen = Set<String>()
        return (targets.compactMap(\.broadcast) + [everywhere]).filter { seen.insert($0).inserted }
    }

    /// Sends a packet for each target to each destination (`destinations(for:)`
    /// unless given). Returns how many went out; none means this device could
    /// not send them (no network, or not allowed to broadcast).
    @discardableResult
    public static func send(_ targets: [WakeTarget], to destinations: [String]? = nil, port: UInt16 = port) -> Int {
        let packets = targets.compactMap { hardwareBytes($0.hardware) }.map(packet(for:))
        guard !packets.isEmpty else { return 0 }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var sent = 0
        for destination in destinations ?? self.destinations(for: targets) {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            guard inet_pton(AF_INET, destination, &address.sin_addr) == 1 else { continue }
            for packet in packets {
                let result = packet.withUnsafeBytes { bytes in
                    withUnsafePointer(to: &address) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                if result == packet.count { sent += 1 }
            }
        }
        return sent
    }

    // MARK: The host's interfaces

    /// A network interface as `getifaddrs` describes it.
    public struct Interface: Equatable {
        public var name: String
        public var up: Bool
        public var broadcasts: Bool
        /// Loopback or point-to-point (a VPN tunnel): no hardware to wake.
        public var virtual: Bool
        /// IPv4 address and netmask, in host byte order.
        public var address: UInt32?
        public var netmask: UInt32?
        public var hardware: [UInt8]?

        public init(name: String, up: Bool, broadcasts: Bool, virtual: Bool, address: UInt32?, netmask: UInt32?,
                    hardware: [UInt8]?) {
            self.name = name
            self.up = up
            self.broadcasts = broadcasts
            self.virtual = virtual
            self.address = address
            self.netmask = netmask
            self.hardware = hardware
        }
    }

    /// The interfaces worth waking the Mac through: Ethernet and Wi-Fi
    /// ("en…") that are up on an IPv4 network, with a real hardware address.
    public static func targets(from interfaces: [Interface]) -> [WakeTarget] {
        var seen = Set<String>()
        var targets: [WakeTarget] = []
        for interface in interfaces where interface.name.hasPrefix("en") && interface.up && interface.broadcasts && !interface.virtual {
            guard let address = interface.address, let netmask = interface.netmask,
                  let hardware = interface.hardware, hardware.count == 6,
                  hardware.contains(where: { $0 != 0 }), hardware.contains(where: { $0 != 0xFF }),
                  // Link-local: no DHCP answered, not a network anyone wakes through.
                  address >> 16 != 0xA9FE else { continue }
            let text = hardwareText(hardware)
            guard seen.insert(text).inserted else { continue }
            targets.append(WakeTarget(hardware: text, broadcast: dotted(broadcast(address: address, netmask: netmask))))
        }
        return Array(targets.prefix(maxTargets))
    }

    /// The broadcast address of the subnet `address` is on (host byte order).
    public static func broadcast(address: UInt32, netmask: UInt32) -> UInt32 {
        address | ~netmask
    }

    public static func dotted(_ address: UInt32) -> String {
        "\(address >> 24 & 0xFF).\(address >> 16 & 0xFF).\(address >> 8 & 0xFF).\(address & 0xFF)"
    }

    /// This machine's interfaces, each with its IPv4 address and hardware address.
    public static func localInterfaces() -> [Interface] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var byName: [String: Interface] = [:]
        var order: [String] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = entry.pointee
            let name = String(cString: item.ifa_name)
            let flags = Int32(bitPattern: item.ifa_flags)
            if byName[name] == nil {
                order.append(name)
                byName[name] = Interface(name: name, up: flags & IFF_UP != 0, broadcasts: flags & IFF_BROADCAST != 0,
                                         virtual: flags & (IFF_LOOPBACK | IFF_POINTOPOINT) != 0,
                                         address: nil, netmask: nil, hardware: nil)
            }
            guard let socketAddress = item.ifa_addr else { continue }
            switch Int32(socketAddress.pointee.sa_family) {
            case AF_INET where byName[name]?.address == nil:
                let address = socketAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                let netmask = item.ifa_netmask.map {
                    $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                }
                byName[name]?.address = address
                byName[name]?.netmask = netmask
            case AF_LINK:
                let hardware = socketAddress.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { link -> [UInt8]? in
                    guard link.pointee.sdl_alen == 6, let data = MemoryLayout<sockaddr_dl>.offset(of: \sockaddr_dl.sdl_data) else { return nil }
                    // After the interface's name; `sdl_data` is declared shorter than it runs.
                    let start = data + Int(link.pointee.sdl_nlen)
                    let raw = UnsafeRawPointer(link)
                    return (0..<6).map { raw.load(fromByteOffset: start + $0, as: UInt8.self) }
                }
                if let hardware { byName[name]?.hardware = hardware }
            default:
                break
            }
        }
        return order.compactMap { byName[$0] }
    }
}
