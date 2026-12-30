import Foundation
import PetrelNetGuard
import Testing

@Suite("PetrelNetGuard address policy and parsing")
struct PetrelNetGuardAddressPolicyTests {
    @Test("Every previously drifted CIDR prefix is blocked under strict default policy", arguments: [
        // 192.88.99.0/24 (6to4 relay anycast)
        "192.88.99.0", "192.88.99.1", "192.88.99.255",
        // 3fff::/20 (RFC 9637 documentation)
        "3fff::1", "3fff:fff:ffff:ffff::1",
        // 2001::/23 (IETF protocol assignments) and 2001::/32 (Teredo)
        "2001::1", "2001:0:abcd::1", "2001:1::1", "2001:1ff:ffff::1",
        // 2002::/16 (6to4)
        "2002:808:808::1", "2002:5db8:d822::1", "2002:c0a8:101::1",
        // 64:ff9b::/96 (NAT64 well-known) and 64:ff9b:1::/48 (NAT64 local-use)
        "64:ff9b::808:808", "64:ff9b::5db8:d822", "64:ff9b::a00:1", "64:ff9b:1::1", "64:ff9b:1:ffff::1",
        // 100::/64 (discard-only)
        "100::", "100::1", "100::ffff:ffff:ffff:ffff",
        // SIIT ::ffff:0:0:0/96
        "::ffff:0:8.8.8.8", "::ffff:0:10.0.0.1", "::ffff:0:0:1",
    ])
    func driftedCIDRsBlockedByDefaultStrictPolicy(_ address: String) {
        #expect(!NetGuardAddressPolicy.isPublicAddressString(address))
        #expect(!NetGuardAddressPolicy.isPublicAddressString(address, ipv6Policy: .strictGlobalUnicast))
    }

    @Test("Non-transition drifted CIDRs remain blocked in client embedded-IPv4 mode", arguments: [
        "192.88.99.0", "192.88.99.1", "192.88.99.255",
        "3fff::1", "3fff:fff:ffff::1",
        "2001::1", "2001:0:abcd::1",
        "64:ff9b:1::1",
        "100::1",
        "::ffff:0:8.8.8.8", "::ffff:0:10.0.0.1",
    ])
    func driftedNonTransitionCIDRsBlockedInClientMode(_ address: String) {
        #expect(!NetGuardAddressPolicy.isPublicAddressString(address, ipv6Policy: .allowEmbeddedIPv4Transitions))
    }

    @Test("Strict global-unicast mode blocks 2001::/23, 2002::/16, and 64:ff9b::/96 while client mode unwraps public embedded IPv4")
    func strictVsClientTransitionPolicyBehavior() {
        // Strict mode blocks NAT64/6to4 even when embedded IPv4 is public
        #expect(!NetGuardAddressPolicy.isPublicAddressString("64:ff9b::808:808", ipv6Policy: .strictGlobalUnicast))
        #expect(!NetGuardAddressPolicy.isPublicAddressString("2002:808:808::1", ipv6Policy: .strictGlobalUnicast))
        #expect(!NetGuardAddressPolicy.isPublicAddressString("2001:100::1", ipv6Policy: .strictGlobalUnicast))

        // Client transition mode unwraps public NAT64 and 6to4, but still blocks private embedded IPv4
        #expect(NetGuardAddressPolicy.isPublicAddressString("64:ff9b::808:808", ipv6Policy: .allowEmbeddedIPv4Transitions))
        #expect(NetGuardAddressPolicy.isPublicAddressString("2002:808:808::1", ipv6Policy: .allowEmbeddedIPv4Transitions))
        #expect(!NetGuardAddressPolicy.isPublicAddressString("64:ff9b::a00:1", ipv6Policy: .allowEmbeddedIPv4Transitions))
        #expect(!NetGuardAddressPolicy.isPublicAddressString("2002:c0a8:101::1", ipv6Policy: .allowEmbeddedIPv4Transitions))
        #expect(!NetGuardAddressPolicy.isPublicAddressString("2002:c058:6301::1", ipv6Policy: .allowEmbeddedIPv4Transitions))

        // Both modes unwrap ::ffff:0:0/96 IPv4-mapped addresses
        #expect(NetGuardAddressPolicy.isPublicAddressString("::ffff:8.8.8.8", ipv6Policy: .strictGlobalUnicast))
        #expect(NetGuardAddressPolicy.isPublicAddressString("::ffff:8.8.8.8", ipv6Policy: .allowEmbeddedIPv4Transitions))
        #expect(!NetGuardAddressPolicy.isPublicAddressString("::ffff:127.0.0.1", ipv6Policy: .strictGlobalUnicast))
        #expect(!NetGuardAddressPolicy.isPublicAddressString("::ffff:192.88.99.1", ipv6Policy: .strictGlobalUnicast))
    }

    @Test("Public IPv4 and IPv6 addresses adjacent to blocked CIDR boundaries are allowed", arguments: [
        "1.1.1.1", "8.8.8.8", "93.184.216.34",
        "100.63.255.255", "100.128.0.0",
        "172.15.255.255", "172.32.0.0",
        "192.88.98.255", "192.88.100.0",
        "198.17.255.255", "198.20.0.0",
        "223.255.255.254",
        "2001:200::1", "2001:4860:4860::8888",
        "2606:4700:4700::1111", "2a00:1450:4001:81b::200e",
        "3ffe:ffff:ffff::1",
    ])
    func publicBoundaryAddressesAreAllowed(_ address: String) {
        #expect(NetGuardAddressPolicy.isPublicAddressString(address))
        #expect(NetGuardAddressPolicy.isPublicAddressString(address, ipv6Policy: .allowEmbeddedIPv4Transitions))
    }

    @Test("Octal, hex, shorthand, and decimal IPv4 literals parse identically across platforms")
    func bsdIPv4LiteralParsing() {
        #expect(NetGuardIPv4Address("127.1")?.bytes == [127, 0, 0, 1])
        #expect(NetGuardIPv4Address("0x7f.1")?.bytes == [127, 0, 0, 1])
        #expect(NetGuardIPv4Address("0x7f000001")?.bytes == [127, 0, 0, 1])
        #expect(NetGuardIPv4Address("0177.0.0.1")?.bytes == [127, 0, 0, 1])
        #expect(NetGuardIPv4Address("2130706433")?.bytes == [127, 0, 0, 1])
        #expect(NetGuardIPv4Address("012.0.0.1")?.bytes == [10, 0, 0, 1])
        #expect(NetGuardIPv4Address("10.1")?.bytes == [10, 0, 0, 1])
        #expect(NetGuardIPv4Address("192.168.1")?.bytes == [192, 168, 0, 1])
        #expect(NetGuardIPv4Address("0")?.bytes == [0, 0, 0, 0])
        #expect(NetGuardIPv4Address("0x08080808")?.bytes == [8, 8, 8, 8])

        // Invalid spellings must be rejected
        #expect(NetGuardIPv4Address("") == nil)
        #expect(NetGuardIPv4Address("08.0.0.1") == nil)
        #expect(NetGuardIPv4Address("0x") == nil)
        #expect(NetGuardIPv4Address("256.0.0.1") == nil)
        #expect(NetGuardIPv4Address("1.2.3.4.5") == nil)
        #expect(NetGuardIPv4Address("1..2.3") == nil)
        #expect(NetGuardIPv4Address("4294967296") == nil)
        #expect(NetGuardIPv4Address("example.com") == nil)

        for literal in ["127.1", "0x7f.1", "0x7f000001", "0177.0.0.1", "2130706433", "012.0.0.1", "10.1"] {
            #expect(!NetGuardAddressPolicy.isPublicAddressString(literal))
            #expect(NetGuardAddressPolicy.isBlockedHostName(literal))
        }
    }

    @Test("Bracketed IPv6 literals and %zone suffixes are parsed and classified cleanly")
    func bracketedAndZonedIPv6() {
        #expect(NetGuardIPv6Address("[::1]")?.bytes == [UInt8](repeating: 0, count: 15) + [1])
        #expect(NetGuardIPv6Address("fe80::1%en0") != nil)
        #expect(NetGuardIPv6Address("[fe80::1%en0]") != nil)
        #expect(!NetGuardAddressPolicy.isPublicAddressString("fe80::1%en0"))
        #expect(!NetGuardAddressPolicy.isPublicAddressString("[fe80::1%en0]"))
        #expect(NetGuardAddressPolicy.isPublicAddressString("[2606:4700:4700::1111]"))
        #expect(NetGuardAddressPolicy.extractRemoteIPAddress(from: "[::1]:443") == "::1")
        #expect(NetGuardAddressPolicy.extractRemoteIPAddress(from: "127.0.0.1:8443") == "127.0.0.1")
        #expect(
            NetGuardAddressPolicy.extractRemoteIPAddress(from: "2606:4700:130:436c:6f75:6466:6c61:7265")
                == "2606:4700:130:436c:6f75:6466:6c61:7265"
        )
    }

    @Test("Local hostnames, first-party exemptions, loopback policy, and exact allowlist")
    func hostPoliciesAndAllowlists() throws {
        for host in ["localhost", "sub.localhost", "printer.local", "metadata.internal", "router", "[::1]", "[fe80::1]"] {
            #expect(NetGuardAddressPolicy.isBlockedHostName(host))
        }
        #expect(!NetGuardAddressPolicy.isBlockedHostName("example.com"))
        #expect(!NetGuardAddressPolicy.isBlockedHostName("news.example.org."))

        let exempt = NetGuardFirstPartyExemption.hosts(forFirstPartyOrigin: URL(string: "https://Gateway.Example.Test"))
        #expect(exempt == ["gateway.example.test"])
        #expect(NetGuardFirstPartyExemption.covers(URL(string: "https://gateway.example.test/xrpc/a"), hosts: exempt))
        #expect(NetGuardFirstPartyExemption.covers(URL(string: "wss://gateway.example.test/sub"), hosts: exempt))
        #expect(!NetGuardFirstPartyExemption.covers(URL(string: "http://gateway.example.test/"), hosts: exempt))
        #expect(!NetGuardFirstPartyExemption.covers(URL(string: "https://127.0.0.1/"), hosts: ["127.0.0.1"]))

        #expect(NetGuardLoopbackPolicy.disabled.isDisallowedLoopbackHost("localhost"))
        #expect(!NetGuardLoopbackPolicy.enabled.isDisallowedLoopbackHost("localhost"))
        #expect(NetGuardLoopbackPolicy.enabled.isDisallowedLoopbackHost("127.0.0.2"))
        #expect(NetGuardLoopbackPolicy.enabled.isDisallowedLoopbackHost("[::ffff:127.0.0.1]"))

        let loopback = try #require(NetGuardResolvedAddress(literal: "127.0.0.1"))
        let allowlist = NetGuardAddressAllowlist(addresses: [loopback])
        #expect(allowlist.contains(loopback))
        let blocked = try #require(NetGuardResolvedAddress(literal: "10.0.0.1"))
        #expect(!allowlist.contains(blocked))
    }

    @Test("Peer observations require at least one connection and all non-proxy peers public")
    func peerObservations() {
        #expect(!NetGuardPeerObservation.allPublic([]))
        #expect(NetGuardPeerObservation.allPublic([.init(isProxyConnection: false, remoteAddress: "8.8.8.8")]))
        #expect(!NetGuardPeerObservation.allPublic([.init(isProxyConnection: false, remoteAddress: nil)]))
        #expect(!NetGuardPeerObservation.allPublic([.init(isProxyConnection: false, remoteAddress: "192.88.99.1")]))
        #expect(NetGuardPeerObservation.allPublic([.init(isProxyConnection: true, remoteAddress: "10.0.0.1")]))
    }

    @Test("Blocking DNS admission bounds concurrent permits")
    func blockingDNSAdmissionLimit() throws {
        let admission = NetGuardBlockingDNSAdmission(maximumOutstanding: 2)
        let lease1 = try admission.acquire()
        let lease2 = try admission.acquire()
        #expect(admission.outstandingCount == 2)
        #expect(throws: NetGuardDNSAdmissionError.capacityExhausted) {
            _ = try admission.acquire()
        }
        lease1.release()
        #expect(admission.outstandingCount == 1)
        let lease3 = try admission.acquire()
        #expect(admission.outstandingCount == 2)
        lease2.release()
        lease3.release()
        #expect(admission.outstandingCount == 0)
    }
}
