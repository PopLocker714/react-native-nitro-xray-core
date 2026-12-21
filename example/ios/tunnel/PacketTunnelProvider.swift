//
//  PacketTunnelProvider.swift
//  tunnel
//
//  This is the Network Extension target that runs in a separate process.
//  It receives the Xray JSON config via shared App Group UserDefaults,
//  sets up the TUN network settings, and calls into the Xray Go library.
//
//  ⚠️  Before this compiles you must:
//  1. Add Xray.xcframework to the "tunnel" target in Xcode
//     (Build Phases → Link Binary With Libraries).
//  2. Add a Bridging Header to the tunnel target that imports libxray.h:
//       #include "libxray.h"
//  3. Make sure the tunnel target has the App Group entitlement matching kAppGroup.
//

import Darwin
import NetworkExtension
import os.log

// MARK: - Constants (must match HybridNitroXrayCore.swift)
private let kAppGroup  = "group.com.xraycore.example"
private let kConfigKey = "xray_config_json"

// Encrypted config read shared with the app via a Keychain access group. The
// group is passed from the app through providerConfiguration["keychainGroup"],
// so the extension hardcodes no identifier and always matches the app.
// (The service constant only has to match the app's XrayKeychain.service.)
private enum XrayKeychain {
    private static let account = "xray_config_json"
    private static let service = "com.xraycore.vpn"

    static func load(group: String) -> String? {
        guard !group.isEmpty else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: group,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Logger
private let logger = Logger(subsystem: "com.xraycore.example.tunnel", category: "PacketTunnel")


// Strong C references keep diagnostics linked into the extension; matching Go artifacts are required.
private enum TunnelDiagnostics {
    private static let checkpointLock = NSLock()
    static func begin() {
        BeginDiagnosticAttempt()
    }
    static func snapshot(after: UInt64 = 0) -> Data? {
        guard let pointer = GetDiagnosticSnapshot(after) else { return nil }
        defer { FreeString(pointer) }
        let length = strnlen(pointer, 32769)
        guard length <= 32768 else { return nil }
        return Data(bytes: pointer, count: length)
    }
    static func clear(group: String) -> Bool {
        checkpointLock.lock(); defer { checkpointLock.unlock() }
        if let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("native-diagnostics.json"))
        }
        ClearDiagnostics()
        return true
    }
    static func checkpoint(group: String) {
        checkpointLock.lock(); defer { checkpointLock.unlock() }
        // Source is ONLY the allowlisted Go DTO. No stderr, config or error strings.
        guard let pointer = GetDiagnosticCheckpoint() else { return }
        defer { FreeString(pointer) }
        let length = strnlen(pointer, 32769)
        guard length <= 32768 else { return }
        let data = Data(bytes: pointer, count: length)
        guard
              let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { return }
        var url = directory.appendingPathComponent("native-diagnostics.json")
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        } catch { /* Optional checkpoint; live IPC remains authoritative. */ }
    }
}

class PacketTunnelProvider: NEPacketTunnelProvider {
    private var appGroupID = kAppGroup
    private let crossloomReadinessQueue = DispatchQueue(label: "nitro.crossloom.readiness")
    private var crossloomReadinessTimer: DispatchSourceTimer?

    // olcrtc readiness for this session, queried by the app over
    // sendProviderMessage (App Group UserDefaults doesn't propagate NE→app
    // reliably). "" = none/direct, else "connecting" | "ready" | "failed".
    // Written from the background olcrtc-start thread, read from handleAppMessage
    // (a different thread) — guard access so the app always sees the latest value.
    private let olcrtcStatusLock = NSLock()
    private var _olcrtcStatus = ""
    private var olcrtcStatus: String {
        get { olcrtcStatusLock.lock(); defer { olcrtcStatusLock.unlock() }; return _olcrtcStatus }
        set { olcrtcStatusLock.lock(); _olcrtcStatus = newValue; olcrtcStatusLock.unlock() }
    }

    // MARK: - startTunnel

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        logger.info("startTunnel called")
        TunnelDiagnostics.begin()

        // The app passes the shared App Group + Keychain group via
        // providerConfiguration, so nothing here hardcodes an app identifier.
        let providerConf = (self.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        let keychainGroup = (providerConf?["keychainGroup"] as? String) ?? ""
        let appGroup = (providerConf?["appGroup"] as? String) ?? kAppGroup
        appGroupID = appGroup

        // Config source priority: startVPNTunnel options (in-memory, most
        // direct) → encrypted Keychain (on-demand cold start) → App Group
        // (legacy fallback).
        var configJson: String? = options?["config"] as? String
        if configJson == nil {
            configJson = XrayKeychain.load(group: keychainGroup)
            if configJson != nil { logger.info("Config loaded from Keychain.") }
        }
        if configJson == nil, let defaults = UserDefaults(suiteName: appGroup) {
            configJson = defaults.string(forKey: kConfigKey)
            if configJson != nil { logger.info("Config loaded from App Group (fallback).") }
        }

        guard let finalConfig = configJson, !finalConfig.isEmpty else {
            let err = NSError(domain: "XrayTunnel", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "No Xray config found in options or shared App Group"])
            logger.error("startTunnel: \(err.localizedDescription)")
            completionHandler(err)
            return
        }

        logger.info("startTunnel: config loaded (\(finalConfig.count) bytes)")

        // 2. Configure the virtual TUN interface settings
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "240.0.0.1")

        // IPv4 — route ALL traffic through the tunnel
        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.0.0"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4

        // IPv6 — optional but highly recommended for modern networks
        let ipv6 = NEIPv6Settings(addresses: ["fd6e:a81b:704f:1211::1"], networkPrefixLengths: [64])
        ipv6.includedRoutes = [NEIPv6Route.default()]
        settings.ipv6Settings = ipv6

        // DNS — derive from the Xray config's dns.servers (IP entries only;
        // drop things like "localhost" that aren't valid NEDNSSettings servers).
        // Falls back to a neutral default when the config specifies none.
        settings.dnsSettings = NEDNSSettings(servers: dnsServers(from: finalConfig))

        // MTU must be <= physical interface MTU to avoid fragmentation
        settings.mtu = 1500

        // 3. Apply the network settings
        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self = self else { return }

            if let error = error {
                logger.error("setTunnelNetworkSettings failed: \(error.localizedDescription)")
                completionHandler(error)
                return
            }

            // 4. Get the TUN file descriptor
            //    packetFlow.value(forKey: "socket.fileDescriptor") is the documented
            //    private-but-stable way to get the raw fd on iOS for passing to C/Go code.
            guard let tunFd = self.tunnelFileDescriptor() else {
                let err = NSError(domain: "XrayTunnel", code: -2,
                                  userInfo: [NSLocalizedDescriptionKey: "Failed to obtain TUN file descriptor"])
                logger.error("startTunnel: \(err.localizedDescription)")
                completionHandler(err)
                return
            }

            logger.info("startTunnel: TUN fd=\(tunFd)")

            // 5. olcrtc (optional): if the config carries an "olcrtc" client
            //    block, start it in the BACKGROUND — SOCKS-only, no TUN. It must
            //    NOT block startTunnel: olcrtc's WebRTC handshake + retries can
            //    take tens of seconds, and iOS kills the NE if the completion
            //    handler is delayed that long. xray dials its server through
            //    olcrtc via dialerProxy → 127.0.0.1:<port>; those dials just
            //    retry until olcrtc's SOCKS is up. Merged runtime ~57MB (tight).
            // Track olcrtc readiness (queried by the app over sendProviderMessage)
            // so it can surface 'proxy-connecting' → 'proxy-ready' — on iOS
            // 'connected' fires before olcrtc can carry traffic (~seconds-to-45s).
            if let olcrtcBlock = self.olcrtcConfigJSON(from: finalConfig) {
                self.olcrtcStatus = "connecting"
                DispatchQueue.global().async { [weak self] in
                    logger.info("Starting olcrtc (SOCKS, background)…")
                    let rc = olcrtcBlock.withCString { StartOlcrtc(UnsafeMutablePointer(mutating: $0)) }
                    if rc == 0 {
                        self?.olcrtcStatus = "ready"
                        logger.info("olcrtc ready (rss \(String(format: "%.1f", Double(CurrentRSSBytes())/1048576), privacy: .public) MB)")
                    } else {
                        // olcrtc never came up — proxied dials would black-hole.
                        // DON'T cancelTunnelWithError here: under the kill switch
                        // (on-demand) the OS would just reconnect → an endless
                        // failing-tunnel loop that blocks all device traffic.
                        // Instead surface "failed"; the app polls it (proxy-failed)
                        // and drives a clean disconnect (which disables on-demand).
                        self?.olcrtcStatus = "failed"
                        logger.error("StartOlcrtc failed: \(rc) — reported to app as proxy-failed")
                    }
                }
            } else {
                self.olcrtcStatus = ""
            }

            // 6. Start Xray Core ——————————————————————————————————————————
            let result = finalConfig.withCString { ptr in
                StartXray(UnsafeMutablePointer(mutating: ptr), Int32(tunFd))
            }

            TunnelDiagnostics.checkpoint(group: self.appGroupID)
            if result != 0 {
                let err = NSError(domain: "XrayTunnel", code: Int(result),
                                  userInfo: [NSLocalizedDescriptionKey: "StartXray returned error code \(result)"])
                logger.error("StartXray failed: \(result)")
                StopOlcrtc()
                completionHandler(err)
            } else {
                logger.info("Xray started successfully")
                if let data = finalConfig.data(using: .utf8),
                   let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   config["crossloom"] != nil {
                    self.observeCrossloomReadiness(
                        keepTunnelOnFailure: providerConf?["crossloomKeepTunnelOnFailure"] as? Bool ?? false
                    )
                }
                completionHandler(nil)
            }
        }
    }

    private func observeCrossloomReadiness(keepTunnelOnFailure: Bool) {
        crossloomReadinessQueue.sync {
            crossloomReadinessTimer?.cancel()
            let deadline = ProcessInfo.processInfo.systemUptime + 125
            let timer = DispatchSource.makeTimerSource(queue: crossloomReadinessQueue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self = self else { return }
                let raw = "crossloom".withCString { QueryStats(UnsafeMutablePointer(mutating: $0)) }
                guard let raw = raw else { return }
                let data = Data(String(cString: raw).utf8)
                FreeString(raw)
                let stats = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                let readiness = stats?["readiness"] as? String
                if readiness == "ready" {
                    self.crossloomReadinessTimer?.cancel()
                    self.crossloomReadinessTimer = nil
                } else if readiness == "failed" || ProcessInfo.processInfo.systemUptime >= deadline {
                    self.crossloomReadinessTimer?.cancel()
                    self.crossloomReadinessTimer = nil
                    TunnelDiagnostics.checkpoint(group: self.appGroupID)
                    if !keepTunnelOnFailure {
                        self.cancelTunnelWithError(NSError(domain: "XrayTunnel", code: -6,
                            userInfo: [NSLocalizedDescriptionKey: "Crossloom could not verify traffic"]))
                    }
                }
            }
            crossloomReadinessTimer = timer
            timer.resume()
        }
    }

    /// Extract the olcrtc client params (top-level "olcrtc" object) from the
    /// xray config JSON as a JSON string for StartOlcrtc, or nil if absent.
    private func olcrtcConfigJSON(from config: String) -> String? {
        guard
            let data = config.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let olcrtc = obj["olcrtc"] as? [String: Any],
            let out = try? JSONSerialization.data(withJSONObject: olcrtc)
        else { return nil }
        return String(data: out, encoding: .utf8)
    }

    // MARK: - stopTunnel

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        logger.info("stopTunnel: reason=\(reason.rawValue)")
        crossloomReadinessQueue.sync {
            crossloomReadinessTimer?.cancel()
            crossloomReadinessTimer = nil
        }
        olcrtcStatus = ""
        StopOlcrtc()
        let result = StopXray()
        TunnelDiagnostics.checkpoint(group: self.appGroupID)
        if result != 0 {
            logger.error("StopXray returned error code \(result)")
        }
        completionHandler()
    }

    // MARK: - handleAppMessage
    // Allows the main app to send commands to the extension at runtime.

    override func handleAppMessage(_ messageData: Data,
                                   completionHandler: ((Data?) -> Void)?) {
        guard messageData.count <= 256 else { completionHandler?(nil); return }
        guard
            let obj = try? JSONSerialization.jsonObject(with: messageData) as? [String: Any],
            let cmd = obj["cmd"] as? String
        else {
            completionHandler?(nil)
            return
        }

        switch cmd {
        case "diagnostics":
            let cursor = obj["after"] as? NSNumber
            let after = cursor?.doubleValue ?? 0
            guard after.isFinite, after >= 0, after <= 9007199254740991,
                  after.rounded(.down) == after else { completionHandler?(nil); return }
            let data = TunnelDiagnostics.snapshot(after: UInt64(after))
            TunnelDiagnostics.checkpoint(group: self.appGroupID)
            completionHandler?(data ?? Data("{\"available\":false}".utf8))
        case "clearDiagnostics":
            let available = TunnelDiagnostics.clear(group: self.appGroupID)
            completionHandler?(Data((available ? "{\"available\":true}" : "{\"available\":false}").utf8))
        case "stats":
            // {"cmd":"stats","tag":"proxy"} -> {"uplink":N,"downlink":N}
            let tag = (obj["tag"] as? String) ?? "proxy"
            let json = tag.withCString { QueryStats(UnsafeMutablePointer(mutating: $0)) }
            if let json = json {
                let data = Data(String(cString: json).utf8)
                FreeString(json)
                completionHandler?(data)
            } else {
                completionHandler?(nil)
            }
        case "version":
            if let v = GetVersion() {
                let data = Data(String(cString: v).utf8)
                FreeString(v)
                completionHandler?(data)
            } else {
                completionHandler?(nil)
            }
        case "olcrtcStatus":
            // {"cmd":"olcrtcStatus"} -> raw status string ("connecting"|"ready"|
            // "failed"|""). Reliable NE→app channel (App Group UserDefaults
            // doesn't propagate NE→app in time).
            completionHandler?(Data(olcrtcStatus.utf8))
        default:
            completionHandler?(nil)
        }
    }

    // MARK: - Sleep / Wake

    override func sleep(completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    override func wake() {}

    // MARK: - Private helpers

    /// Valid IPv4/IPv6 DNS servers from the Xray config's `dns.servers`.
    /// Non-IP entries (e.g. "localhost", "https://..." DoH) are dropped since
    /// NEDNSSettings only accepts plain IPs. Returns a neutral default if none.
    private func dnsServers(from configJson: String) -> [String] {
        guard
            let data = configJson.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let dns = obj["dns"] as? [String: Any],
            let servers = dns["servers"] as? [Any]
        else {
            return ["1.1.1.1", "1.0.0.1"]
        }
        let ips = servers.compactMap { $0 as? String }.filter { isIPAddress($0) }
        return ips.isEmpty ? ["1.1.1.1", "1.0.0.1"] : ips
    }

    private func isIPAddress(_ s: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, s, &v4) == 1 { return true }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, s, &v6) == 1 { return true }
        return false
    }

    /// Returns the raw file descriptor of the packet flow TUN socket.
    /// This is the standard approach used by Wireguard-Go, sing-box, etc.
    ///
    /// The old code returned the FIRST fd whose name matched "utun", which is
    /// fragile: an unrelated utun (e.g. a system VPN) can own a lower fd and be
    /// picked by mistake. Our packet tunnel is the most recently created utun,
    /// so it is the HIGHEST-numbered matching fd — scan all and keep the max.
    private func tunnelFileDescriptor() -> Int32? {
        var last: Int32? = nil
        var buf = [CChar](repeating: 0, count: Int(IFNAMSIZ))
        for fd: Int32 in 0..<1024 {
            var len = socklen_t(buf.count)
            if getsockopt(fd, 2 /* SYSPROTO_CONTROL */, 2 /* UTUN_OPT_IFNAME */, &buf, &len) == 0 {
                let name = String(cString: buf)
                if name.hasPrefix("utun") {
                    last = fd
                }
            }
        }
        if let fd = last { return fd }

        // Fallback: read via private KVC key on NEPacketTunnelFlow
        if let val = self.value(forKeyPath: "packetFlow.socket.fileDescriptor") as? Int32 {
            return val
        }
        return nil
    }
}
