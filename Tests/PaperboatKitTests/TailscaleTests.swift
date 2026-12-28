import XCTest
@testable import PaperboatKit

final class TailscaleTests: XCTestCase {
    private func status(_ json: String) -> TailscaleStatus? {
        Tailscale.parse(Data(json.utf8))
    }

    /// The shape of `tailscale status --json` (1.96), cut to what is read.
    private let running = """
    {
      "BackendState": "Running",
      "TailscaleIPs": ["100.64.0.1", "fd7a:115c:a1e0::1"],
      "Self": {
        "HostName": "MacBook Pro", "DNSName": "macbook-pro.tail1234.ts.net.", "OS": "macOS",
        "TailscaleIPs": ["100.64.0.1", "fd7a:115c:a1e0::1"], "Online": true, "Relay": "tok", "CurAddr": ""
      },
      "Peer": {
        "nodekey:aa": {
          "HostName": "Mac mini", "DNSName": "mac-mini.tail1234.ts.net.", "OS": "macOS",
          "TailscaleIPs": ["100.64.0.2", "fd7a:115c:a1e0::2"], "Online": true, "Relay": "tok",
          "CurAddr": "203.0.113.7:41641"
        },
        "nodekey:bb": {
          "HostName": "phone", "DNSName": "phone.tail1234.ts.net.", "OS": "iOS",
          "TailscaleIPs": ["100.64.0.3"], "Online": true, "Relay": "tok", "CurAddr": ""
        },
        "nodekey:cc": {
          "HostName": "Studio", "DNSName": "", "OS": "macOS",
          "TailscaleIPs": ["fd7a:115c:a1e0::4", "100.64.0.4"], "Online": false, "Relay": "", "CurAddr": ""
        }
      }
    }
    """

    func testRunningListsThisMacAndTheOthers() throws {
        let status = try XCTUnwrap(status(running))
        XCTAssertEqual(status.state, .running)
        XCTAssertEqual(status.own?.address, "macbook-pro.tail1234.ts.net")
        XCTAssertEqual(status.peers.map(\.name), ["Mac mini", "phone", "Studio"])

        let mini = status.peers[0]
        XCTAssertEqual(mini.address, "mac-mini.tail1234.ts.net", "the name, without the trailing dot")
        XCTAssertTrue(mini.isMac)
        XCTAssertTrue(mini.online)
        XCTAssertEqual(mini.direct, true, "a current address means the path is direct")

        XCTAssertFalse(status.peers[1].isMac)
        XCTAssertEqual(status.peers[1].direct, false, "a relay and no current address: relayed")

        let studio = status.peers[2]
        XCTAssertEqual(studio.address, "100.64.0.4", "no name on the network: its IPv4 address")
        XCTAssertFalse(studio.online)
        XCTAssertNil(studio.direct)
    }

    func testAPeerIsFoundByAnyOfItsNames() throws {
        let status = try XCTUnwrap(status(running))
        for address in ["mac-mini.tail1234.ts.net", "Mac-Mini.tail1234.ts.net.", "100.64.0.2", "mac-mini", "fd7a:115c:a1e0::2"] {
            XCTAssertEqual(status.peer(at: address)?.name, "Mac mini", address)
        }
        XCTAssertNil(status.peer(at: "mac-mini.local"))
        XCTAssertNil(status.peer(at: "macbook-pro.tail1234.ts.net"), "this Mac is not one of the others")
    }

    func testStatesThatAreNotRunning() {
        XCTAssertEqual(status(#"{"BackendState": "NeedsLogin", "Self": {"HostName": "x", "DNSName": ""}, "Peer": null}"#),
                       TailscaleStatus(state: .needsLogin))
        XCTAssertEqual(status(#"{"BackendState": "NeedsMachineAuth"}"#)?.state, .needsLogin)
        XCTAssertEqual(status(#"{"BackendState": "Stopped"}"#)?.state, .stopped)
        XCTAssertEqual(status(#"{"BackendState": "Starting"}"#)?.state, .stopped)
    }

    func testWhatIsNotAStatusIsNotRead() {
        XCTAssertNil(status("failed to connect to local Tailscale service"))
        XCTAssertNil(status("{}"))
        XCTAssertNil(status(""))
    }

    /// Offered to a Mac without the Tailscale app, and left to the app where
    /// there is one that is connected.
    func testBuiltInTailscale() {
        let states = [TailscaleStatus.State.notInstalled, .stopped, .needsLogin, .running].map { TailscaleStatus(state: $0) }
        XCTAssertEqual(states.map { BuiltInTailscaleRule.isOffered($0, enabled: false) }, [true, false, false, false])
        XCTAssertEqual(states.map { BuiltInTailscaleRule.isOffered($0, enabled: true) }, [true, true, true, true])
        XCTAssertEqual(states.map { BuiltInTailscaleRule.runs($0, enabled: true) }, [true, true, true, false])
        XCTAssertFalse(states.contains { BuiltInTailscaleRule.runs($0, enabled: false) })
        // Not asked yet: neither shown nor started.
        XCTAssertFalse(BuiltInTailscaleRule.isOffered(nil, enabled: false))
        XCTAssertFalse(BuiltInTailscaleRule.runs(nil, enabled: true))
    }
}
