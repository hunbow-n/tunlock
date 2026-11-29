import Darwin
import Foundation
import SystemConfiguration

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("tunlock-tun-dns: \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count >= 3 else { fail("expected a TUN address and sing-box command") }

var address = in_addr()
guard inet_pton(AF_INET, args[1], &address) == 1 else { fail("invalid TUN IPv4 address") }
let tunAddress = UInt32(bigEndian: address.s_addr)
guard tunAddress < UInt32.max else { fail("cannot derive the TUN DNS address") }
// This is the address sing-box derives for the first IPv4 TUN address.
let next = tunAddress + 1
let resolver = [24, 16, 8, 0].map { String((next >> $0) & 255) }.joined(separator: ".")

guard let store = SCDynamicStoreCreate(nil, "Tunlock built-in DNS" as CFString, nil, nil) else {
    fail("could not connect to SystemConfiguration (\(SCError()))")
}

let key = "State:/Network/Service/com.tunlock.builtin/DNS" as CFString
let settings: [String: Any] = [
    kSCPropNetDNSServerAddresses as String: [resolver],
    kSCPropNetDNSSupplementalMatchDomains as String: [""],
    kSCPropNetDNSSupplementalMatchOrders as String: [1],
    "SupplementalMatchDomainsNoSearch": 1,
]
guard SCDynamicStoreAddTemporaryValue(store, key, settings as CFDictionary) else {
    fail("could not register the temporary DNS resolver (\(SCError()))")
}
// The store entry belongs to this process and disappears even if launchd kills it.
// sing-box stays in this job's process group (Foundation's Process would give it
// its own), so launchd takes it down too if this helper dies without forwarding.
var child: pid_t = 0
var stopping = false  // shortcut: unsynchronized flag, a signal racing posix_spawn is caught by the check below
let signals = [SIGTERM, SIGINT].map { number -> DispatchSourceSignal in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
    source.setEventHandler {
        stopping = true
        if child > 0 { kill(child, SIGTERM) }
    }
    source.resume()
    return source
}

var attrs: posix_spawnattr_t?
posix_spawnattr_init(&attrs)
var defaults = sigset_t()
sigemptyset(&defaults)
sigaddset(&defaults, SIGTERM)
sigaddset(&defaults, SIGINT)
posix_spawnattr_setsigdefault(&attrs, &defaults)
posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETSIGDEF))
let argv: [UnsafeMutablePointer<CChar>?] = args.dropFirst(2).map { strdup($0) } + [nil]
let spawned = posix_spawn(&child, args[2], nil, &attrs, argv, environ)
guard spawned == 0 else { fail("could not start sing-box: \(String(cString: strerror(spawned)))") }
if stopping { kill(child, SIGTERM) }

var status: Int32 = 0
withExtendedLifetime((store, signals)) {
    print("tunlock-tun-dns: registered a temporary system DNS resolver")
    while waitpid(child, &status, 0) == -1 && errno == EINTR {}
}
// WIFEXITED / WEXITSTATUS / WTERMSIG are macros Swift does not import.
exit(status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f))
