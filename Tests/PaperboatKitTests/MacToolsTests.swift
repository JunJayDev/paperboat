import Darwin
import XCTest
@testable import PaperboatKit

final class MacToolsMessageTests: XCTestCase {
    private func roundTrip(_ message: ClientMessage) throws -> ClientMessage {
        try JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(message))
    }

    private func roundTrip(_ message: HostMessage) throws -> HostMessage {
        try JSONDecoder().decode(HostMessage.self, from: JSONEncoder().encode(message))
    }

    func testEveryRequestRoundTrips() throws {
        let requests: [MacToolsRequest] = [.status, .runningApps, .appIcons(pids: [12, 99], side: 64),
                                           .quit(pid: 42, force: true), .quit(pid: 7, force: false),
                                           .openLink("https://example.com/a?b=c#d")]
        for request in requests {
            guard case .tools(let back) = try roundTrip(.tools(request)) else { return XCTFail("not tools: \(request)") }
            XCTAssertEqual(back, request)
        }
    }

    func testEveryReplyRoundTrips() throws {
        let status = MacStatus(battery: .init(level: 81, charging: true, onPower: true), cpu: 0.23, memory: .elevated,
                               disk: .init(free: 123_000_000_000, total: 494_000_000_000), uptime: 277_000, thermal: .high)
        guard case .tools(.status(let gotStatus)) = try roundTrip(.tools(.status(status))) else { return XCTFail("status") }
        XCTAssertEqual(gotStatus, status)
        let desktop = MacStatus(battery: nil, cpu: 0, memory: .normal, disk: nil, uptime: 5, thermal: .normal)
        guard case .tools(.status(let gotDesktop)) = try roundTrip(.tools(.status(desktop))) else { return XCTFail("desktop") }
        XCTAssertEqual(gotDesktop, desktop)

        let apps = [RunningApp(pid: 1, name: "Finder", bundleID: RunningApps.finder, relaunches: true),
                    RunningApp(pid: 2, name: "TextEdit", bundleID: nil, notResponding: true)]
        guard case .tools(.runningApps(let gotApps)) = try roundTrip(.tools(.runningApps(apps))) else { return XCTFail("apps") }
        XCTAssertEqual(gotApps, apps)

        guard case .tools(.appIcons(let icons)) = try roundTrip(.tools(.appIcons([AppIcon(pid: 3, png: Data([1, 2, 3]))]))) else {
            return XCTFail("icons")
        }
        XCTAssertEqual(icons.map(\.pid), [3])
        XCTAssertEqual(icons.first?.png, Data([1, 2, 3]))

        let quit = AppQuitResult(pid: 2, name: "TextEdit", force: false, ended: false)
        guard case .tools(.quit(let gotQuit)) = try roundTrip(.tools(.quit(quit))) else { return XCTFail("quit") }
        XCTAssertEqual(gotQuit, quit)

        let link = LinkOpenResult(url: "https://example.com", opened: true)
        guard case .tools(.linkOpened(let gotLink)) = try roundTrip(.tools(.linkOpened(link))) else { return XCTFail("link") }
        XCTAssertEqual(gotLink, link)
    }

    /// The capabilities are optional both ways: an older peer neither says
    /// nor reads them, and a newer one finds them missing.
    func testOlderPeersSayNothingAboutTools() throws {
        let welcome = try JSONDecoder().decode(Welcome.self, from: Data(#"{"version":9,"hostName":"Mac","screenRecording":true,"accessibility":true}"#.utf8))
        XCTAssertNil(welcome.tools)
        XCTAssertNil(welcome.wake)
        let hello = try JSONDecoder().decode(Hello.self, from: Data(#"{"version":9,"clientName":"iPhone"}"#.utf8))
        XCTAssertNil(hello.tools)

        var newer = Welcome(version: 9, hostName: "Mac", screenRecording: true, accessibility: true)
        newer.tools = true
        newer.wake = [WakeTarget(hardware: "02:00:5e:10:00:01", broadcast: "192.0.2.255")]
        let back = try JSONDecoder().decode(Welcome.self, from: JSONEncoder().encode(newer))
        XCTAssertEqual(back.tools, true)
        XCTAssertEqual(back.wake, newer.wake)
    }
}

final class MacStatusTests: XCTestCase {
    func testTheInternalBatteryIsRead() {
        let charging: [String: Any] = ["Type": "InternalBattery", "Is Present": true, "Current Capacity": 81, "Max Capacity": 100,
                                       "Is Charging": true, "Power Source State": "AC Power"]
        XCTAssertEqual(MacStatus.Battery(powerSource: charging), .init(level: 81, charging: true, onPower: true))
        // Held at 80 % on the adapter.
        let held: [String: Any] = ["Type": "InternalBattery", "Current Capacity": 80, "Max Capacity": 100, "Is Charging": false,
                                   "Power Source State": "AC Power"]
        XCTAssertEqual(MacStatus.Battery(powerSource: held), .init(level: 80, charging: false, onPower: true))
        // Capacity in milliampere-hours, as older Macs reported it.
        let unplugged: [String: Any] = ["Type": "InternalBattery", "Current Capacity": 2_500, "Max Capacity": 5_000,
                                        "Power Source State": "Battery Power"]
        XCTAssertEqual(MacStatus.Battery(powerSource: unplugged), .init(level: 50, charging: false, onPower: false))
    }

    func testOtherPowerSourcesAreNotTheBattery() {
        XCTAssertNil(MacStatus.Battery(powerSource: ["Type": "UPS", "Current Capacity": 90, "Max Capacity": 100]))
        XCTAssertNil(MacStatus.Battery(powerSource: ["Type": "InternalBattery", "Is Present": false, "Current Capacity": 0, "Max Capacity": 100]))
        XCTAssertNil(MacStatus.Battery(powerSource: ["Type": "InternalBattery", "Current Capacity": 10, "Max Capacity": 0]))
    }

    func testLevels() {
        XCTAssertEqual(MacStatus.Level(memoryPressure: 1), .normal)
        XCTAssertEqual(MacStatus.Level(memoryPressure: 2), .elevated)
        XCTAssertEqual(MacStatus.Level(memoryPressure: 4), .critical)
        XCTAssertEqual(MacStatus.Level(memoryPressure: 0), .normal)
        XCTAssertEqual(MacStatus.Level(thermalState: ProcessInfo.ThermalState.nominal.rawValue), .normal)
        XCTAssertEqual(MacStatus.Level(thermalState: ProcessInfo.ThermalState.fair.rawValue), .elevated)
        XCTAssertEqual(MacStatus.Level(thermalState: ProcessInfo.ThermalState.serious.rawValue), .high)
        XCTAssertEqual(MacStatus.Level(thermalState: ProcessInfo.ThermalState.critical.rawValue), .critical)
        XCTAssertEqual(MacStatus.Level(thermalState: 9), .critical)
    }

    func testTheLoadBetweenTwoReadings() {
        let a = CPUTicks(user: 100, system: 50, idle: 800, nice: 50)
        let b = CPUTicks(user: 160, system: 70, idle: 900, nice: 70)
        XCTAssertEqual(CPUTicks.load(from: a, to: b), 0.5, accuracy: 0.0001)
        XCTAssertEqual(CPUTicks.load(from: a, to: a), 0)
        // The 32-bit counters wrap around.
        let before = CPUTicks(user: UInt32.max - 9, system: 0, idle: UInt32.max - 9, nice: 0)
        let after = CPUTicks(user: 10, system: 0, idle: 10, nice: 0)
        XCTAssertEqual(CPUTicks.load(from: before, to: after), 0.5, accuracy: 0.0001)
    }

    /// This Mac's own readings: only read, nothing changed.
    func testThisMacsStatusReads() {
        let status = MacStatusReader.read()
        XCTAssertTrue((0...1).contains(status.cpu))
        XCTAssertGreaterThan(status.uptime, 0)
        let disk = try? XCTUnwrap(status.disk)
        XCTAssertGreaterThan(disk?.total ?? 0, 0)
        XCTAssertLessThanOrEqual(disk?.free ?? 0, disk?.total ?? 0)
        if let battery = status.battery { XCTAssertTrue((0...100).contains(battery.level)) }
        // A second reading measures the load since the first.
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue((0...1).contains(MacStatusReader.read().cpu))
    }
}

final class RunningAppsTests: XCTestCase {
    private let candidates = [
        RunningApps.Candidate(pid: 30, name: "TextEdit", bundleID: "com.apple.TextEdit", regular: true),
        RunningApps.Candidate(pid: 10, name: "Finder", bundleID: RunningApps.finder, regular: true),
        RunningApps.Candidate(pid: 11, name: "Dock", bundleID: "com.apple.dock", regular: false),
        RunningApps.Candidate(pid: 12, name: "Paperboat Host", bundleID: "com.whyeung.ferry.host", regular: true),
        RunningApps.Candidate(pid: 13, name: "Paperboat", bundleID: "com.whyeung.ferry", regular: true),
        RunningApps.Candidate(pid: 14, name: "Paperboat Host (test)", bundleID: "org.example.fork.host", regular: true),
        RunningApps.Candidate(pid: 15, name: "Calculator", bundleID: "com.apple.calculator", regular: true),
        RunningApps.Candidate(pid: 15, name: "Calculator", bundleID: "com.apple.calculator", regular: true),
        RunningApps.Candidate(pid: 16, name: nil, bundleID: "com.example.nameless", regular: true),
        RunningApps.Candidate(pid: 99, name: "Itself", bundleID: "com.example.unsigned-host", regular: true),
    ]

    func testTheListOffersOrdinaryAppsOnly() {
        let list = RunningApps.list(candidates, host: 99, families: [OwnApps.family, "org.example.fork"]) { $0 == 30 }
        XCTAssertEqual(list.map(\.pid), [15, 16, 10, 30])
        XCTAssertEqual(list.map(\.name), ["Calculator", "com.example.nameless", "Finder", "TextEdit"])
        XCTAssertEqual(list.filter(\.relaunches).map(\.name), ["Finder"])
        XCTAssertEqual(list.filter(\.notResponding).map(\.name), ["TextEdit"])
    }

    func testWhatMayBeQuit() {
        let list = RunningApps.list(candidates, host: 99)
        XCTAssertTrue(RunningApps.permits(quit: 30, force: false, in: list))
        XCTAssertTrue(RunningApps.permits(quit: 30, force: true, in: list))
        // Finder is relaunched, never plainly quit.
        XCTAssertFalse(RunningApps.permits(quit: 10, force: false, in: list))
        XCTAssertTrue(RunningApps.permits(quit: 10, force: true, in: list))
        // Not in the list: the host, Paperboat, the Dock, anything gone or made up.
        for pid: Int32 in [99, 12, 13, 11, 1, 0, -1, 4242] {
            XCTAssertFalse(RunningApps.permits(quit: pid, force: true, in: list), "\(pid)")
        }
    }
}

final class WebLinkTests: XCTestCase {
    func testWhatIsTypedOrPasted() {
        let cases: [(String, String?)] = [
            ("https://example.com/a?b=c#d", "https://example.com/a?b=c#d"),
            ("  http://example.com\n", "http://example.com"),
            ("HTTPS://Example.com", "HTTPS://Example.com"),
            ("example.com", "https://example.com"),
            ("example.com/path:with:colons", "https://example.com/path:with:colons"),
            ("mac-mini.local:8080/status", "https://mac-mini.local:8080/status"),
            ("localhost:3000", "https://localhost:3000"),
            ("", nil), ("   ", nil),
            ("javascript:alert(1)", nil), ("file:///etc/hosts", nil), ("ftp://example.com", nil),
            ("mailto:someone@example.com", nil), ("x-apple.systempreferences:com.apple.preference", nil),
            ("two words", nil), ("https://exa mple.com", nil), ("https://", nil), ("https:///path", nil),
        ]
        for (text, expected) in cases {
            XCTAssertEqual(WebLink.normalized(text)?.absoluteString, expected, text.debugDescription)
        }
    }

    /// What the host takes from a client: nothing but a web link.
    func testTheHostTakesOnlyWebLinks() {
        XCTAssertNotNil(WebLink.accepted("https://example.com"))
        XCTAssertNotNil(WebLink.accepted("http://192.0.2.1:8080/x"))
        for text in ["example.com", "file:///Users", "javascript:alert(1)", "https://a.com/\u{0}", "https://a.com/\nb",
                     "smb://server/share", "https://" + String(repeating: "a", count: WebLink.maxLength), ""] {
            XCTAssertNil(WebLink.accepted(text), text.prefix(40).debugDescription)
        }
    }
}

final class WakeOnLANTests: XCTestCase {
    func testHardwareAddresses() {
        XCTAssertEqual(WakeOnLAN.hardwareBytes("a4:83:e7:12:34:56"), [0xA4, 0x83, 0xE7, 0x12, 0x34, 0x56])
        XCTAssertEqual(WakeOnLAN.hardwareBytes("A4-83-E7-12-34-56"), [0xA4, 0x83, 0xE7, 0x12, 0x34, 0x56])
        XCTAssertEqual(WakeOnLAN.hardwareBytes("2:0:5e:10:0:1"), [0x02, 0x00, 0x5E, 0x10, 0x00, 0x01])
        for bad in ["", "a4:83:e7:12:34", "a4:83:e7:12:34:56:78", "g4:83:e7:12:34:56", "a48:3:e7:12:34:56"] {
            XCTAssertNil(WakeOnLAN.hardwareBytes(bad), bad)
        }
        XCTAssertEqual(WakeOnLAN.hardwareText([0xA4, 0x83, 0xE7, 0x02, 0x34, 0x56]), "a4:83:e7:02:34:56")
    }

    /// Six bytes of 0xFF, then the address sixteen times: 102 bytes.
    func testTheMagicPacket() {
        let hardware: [UInt8] = [0x02, 0x00, 0x5E, 0x10, 0x00, 0x01]
        let packet = [UInt8](WakeOnLAN.packet(for: hardware))
        XCTAssertEqual(packet.count, 102)
        XCTAssertEqual(Array(packet[0..<6]), [UInt8](repeating: 0xFF, count: 6))
        for copy in 0..<16 {
            XCTAssertEqual(Array(packet[(6 + copy * 6)..<(12 + copy * 6)]), hardware, "copy \(copy)")
        }
    }

    func testWhereThePacketsGo() {
        XCTAssertEqual(WakeOnLAN.dotted(WakeOnLAN.broadcast(address: 0xC000_0217, netmask: 0xFFFF_FF00)), "192.0.2.255")
        XCTAssertEqual(WakeOnLAN.dotted(WakeOnLAN.broadcast(address: 0xAC10_0105, netmask: 0xFFF0_0000)), "172.31.255.255")
        let targets = [WakeTarget(hardware: "02:00:5e:10:00:01", broadcast: "192.0.2.255"),
                       WakeTarget(hardware: "02:00:5e:10:00:02", broadcast: "192.0.2.255"),
                       WakeTarget(hardware: "02:00:5e:10:00:03", broadcast: nil)]
        XCTAssertEqual(WakeOnLAN.destinations(for: targets), ["192.0.2.255", "255.255.255.255"])
        XCTAssertEqual(WakeOnLAN.destinations(for: []), ["255.255.255.255"])
    }

    /// Ethernet and Wi-Fi on an IPv4 network, each hardware address once;
    /// not the loopback, tunnels, bridges, an unplugged port or a link-local one.
    func testWhichInterfacesTheHostNames() {
        func interface(_ name: String, up: Bool = true, broadcasts: Bool = true, virtual: Bool = false, address: UInt32? = 0xC000_0217,
                       hardware: [UInt8]? = [0x02, 0x00, 0x5E, 0x10, 0x00, 0x01]) -> WakeOnLAN.Interface {
            WakeOnLAN.Interface(name: name, up: up, broadcasts: broadcasts, virtual: virtual, address: address,
                                netmask: address == nil ? nil : 0xFFFF_FF00, hardware: hardware)
        }
        let interfaces = [
            interface("lo0", broadcasts: false, virtual: true, address: 0x7F00_0001, hardware: nil),
            interface("en0"),
            interface("en1", hardware: [0x02, 0x00, 0x5E, 0x10, 0x00, 0x02]),
            interface("en0", hardware: [0x02, 0x00, 0x5E, 0x10, 0x00, 0x01]),
            interface("en2", address: nil, hardware: [0x02, 0x00, 0x5E, 0x10, 0x00, 0x03]),
            interface("en3", up: false, hardware: [0x02, 0x00, 0x5E, 0x10, 0x00, 0x04]),
            interface("en4", address: 0xA9FE_0A0B, hardware: [0x02, 0x00, 0x5E, 0x10, 0x00, 0x05]),
            interface("en5", hardware: [0, 0, 0, 0, 0, 0]),
            interface("utun3", broadcasts: false, virtual: true, address: 0x6440_0001, hardware: nil),
            interface("bridge0", hardware: [0x02, 0x00, 0x5E, 0x10, 0x00, 0x06]),
            interface("awdl0", hardware: [0x02, 0x00, 0x5E, 0x10, 0x00, 0x07]),
        ]
        XCTAssertEqual(WakeOnLAN.targets(from: interfaces), [WakeTarget(hardware: "02:00:5e:10:00:01", broadcast: "192.0.2.255"),
                                                             WakeTarget(hardware: "02:00:5e:10:00:02", broadcast: "192.0.2.255")])
        let many = (1...9).map { interface("en\($0)", hardware: [0x02, 0, 0, 0, 0, UInt8($0)]) }
        XCTAssertEqual(WakeOnLAN.targets(from: many).count, 4)
    }

    /// This Mac's interfaces can be read; nothing about them is printed.
    func testThisMacsInterfacesRead() {
        let interfaces = WakeOnLAN.localInterfaces()
        XCTAssertTrue(interfaces.contains { $0.name.hasPrefix("lo") })
        for target in WakeOnLAN.targets(from: interfaces) {
            XCTAssertNotNil(WakeOnLAN.hardwareBytes(target.hardware))
        }
    }

    /// One send on this Mac's own loopback, to a listener of the test's own:
    /// the packet arrives as built. Nothing goes out on the network.
    func testAPacketArrivesOnTheLoopback() throws {
        let listener = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Bool in
                Darwin.bind(listener, pointer, length) == 0 && getsockname(listener, pointer, &length) == 0
            }
        }
        XCTAssertTrue(bound)
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(listener, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let port = UInt16(bigEndian: address.sin_port)

        let target = WakeTarget(hardware: "02:00:5e:10:00:01", broadcast: "192.0.2.255")
        XCTAssertEqual(WakeOnLAN.send([target], to: ["127.0.0.1"], port: port), 1)
        var buffer = [UInt8](repeating: 0, count: 256)
        let received = recv(listener, &buffer, buffer.count, 0)
        XCTAssertEqual(received, 102)
        XCTAssertEqual(Data(buffer.prefix(max(received, 0))), WakeOnLAN.packet(for: [0x02, 0x00, 0x5E, 0x10, 0x00, 0x01]))
        // Nothing to send for an address that is not one.
        XCTAssertEqual(WakeOnLAN.send([WakeTarget(hardware: "nonsense", broadcast: nil)], to: ["127.0.0.1"], port: port), 0)
    }
}
