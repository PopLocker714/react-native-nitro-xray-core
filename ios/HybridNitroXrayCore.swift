// ios/HybridNitroXrayCore.swift
// Full implementation using NETunnelProviderManager

import Foundation
import NetworkExtension
import NitroModules
import WidgetKit

/// Bundle ID of the Packet Tunnel Extension target.
/// Must match the bundle identifier set in Xcode for the "tunnel" target.
private var kTunnelBundleID: String {
    return Bundle.main.bundleIdentifier! + ".tunnel"
}

/// App Group shared between the main app and its extensions.
///
/// Derived from the app's bundle id by default, but overridable through the
/// `NitroXrayAppGroup` Info.plist key. The override is what makes the group
/// usable from an EXTENSION: there `Bundle.main` is the appex, so deriving
/// would yield `group.<app>.widget` and silently address a container nobody
/// writes to. A widget or Control Center target sets the key in its own
/// Info.plist and both sides then agree.
private var kAppGroup: String {
    if let override = Bundle.main.object(forInfoDictionaryKey: "NitroXrayAppGroup") as? String,
       !override.isEmpty {
        return override
    }
    return "group." + (Bundle.main.bundleIdentifier ?? "")
}

/// Keys mirrored into the App Group for process-external surfaces to read.
///
/// A widget extension cannot observe `NEVPNStatus`: that requires owning the
/// tunnel manager, and only the app process does. So the app publishes what it
/// sees, and the widget renders from the mirror instead of guessing.
enum XraySharedState {
    /// Last state string the app emitted — same vocabulary as `XrayState` in JS.
    static let stateKey = "nitro_xray_state"
    /// When it was written, as a Unix timestamp. A widget can use it to decide
    /// whether the mirror is stale enough to distrust.
    static let updatedAtKey = "nitro_xray_state_at"
    /// The `ConnectionInfo` JSON last recorded by the client — same shape as
    /// `getConnectionInfo()`. Mirrored here because a widget cannot read the
    /// app's own UserDefaults container.
    static let connectionInfoKey = "nitro_xray_connection_info"
}

/// UserDefaults key for the VPN config JSON (legacy App Group fallback)
private let kConfigKey = "xray_config_json"

/// Диагностика в unified log: `print` в release-сборке никуда не уходит, а
/// `idevicesyslog` эти строки показывает. Указатель менеджера нужен, чтобы
/// отличать экземпляры: после удаления профиля старый объект ещё живёт.
private func nlog(_ message: String) {
    NSLog("[NitroXray] %@", message)
}
private func ptr(_ mgr: NETunnelProviderManager?) -> String {
    guard let mgr = mgr else { return "nil" }
    return String(describing: Unmanaged.passUnretained(mgr).toOpaque())
}

/// Encrypted config storage shared between the app and the Network Extension
/// via a Keychain access group. Preferred over the App Group plist because
/// Keychain items are encrypted at rest and device-bound (not backed up / not
/// synced). Falls back gracefully: if the access group isn't configured, save
/// returns false and the caller uses the App Group.
enum XrayKeychain {
    // Suffix of the shared keychain-access-group (see both .entitlements files).
    // The team prefix is resolved at runtime so the library isn't tied to a team.
    // Derived from the app's bundle id (like kAppGroup) so consumers aren't tied
    // to the example's identifier. The resolved group is passed to the extension
    // via providerConfiguration["keychainGroup"], so app and extension always
    // agree without the extension having to guess the app's bundle id (its own
    // is <app>.tunnel). Both targets must still list this group in their
    // keychain-access-groups entitlement: $(AppIdentifierPrefix)<bundleid>.shared
    private static let accessGroupSuffix = (Bundle.main.bundleIdentifier ?? "app") + ".shared"
    private static let account = "xray_config_json"
    private static let service = "com.xraycore.vpn"

    static func resolveAccessGroup() -> String? {
        let probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "xray_seed_probe",
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        var status = SecItemCopyMatching(probe as CFDictionary, &result)
        if status == errSecItemNotFound {
            var add = probe
            add.removeValue(forKey: kSecReturnAttributes as String)
            add.removeValue(forKey: kSecMatchLimit as String)
            add[kSecValueData as String] = Data()
            SecItemAdd(add as CFDictionary, nil)
            status = SecItemCopyMatching(probe as CFDictionary, &result)
        }
        guard status == errSecSuccess,
              let attrs = result as? [String: Any],
              let group = attrs[kSecAttrAccessGroup as String] as? String,
              let prefix = group.components(separatedBy: ".").first
        else { return nil }
        return "\(prefix).\(accessGroupSuffix)"
    }

    @discardableResult
    static func save(_ config: String) -> Bool {
        guard let group = resolveAccessGroup(),
              let data = config.data(using: .utf8) else { return false }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: group,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func load() -> String? {
        guard let group = resolveAccessGroup() else { return nil }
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

    static func clear() {
        guard let group = resolveAccessGroup() else { return }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: group,
        ]
        SecItemDelete(base as CFDictionary)
    }
}

class HybridNitroXrayCore: HybridNitroXrayCoreSpec {

    // MARK: - Internal state

    private var manager: NETunnelProviderManager?
    private var stateCallback: ((String, String) -> Void)?
    private var lastEmittedState: String?
    private var statusObserver: NSObjectProtocol?

    deinit {
        if let obs = statusObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    // MARK: - getVersion
    // The Xray engine runs in the Network Extension process, so the app can't
    // call Go's GetVersion() directly. We fetch it from the NE over the provider
    // message channel on connect and cache it (getVersion is synchronous).
    // Empty until the first successful connect.

    private var cachedVersion = ""

    func getVersion() throws -> String {
        return cachedVersion
    }

    /// Ask the NE for the engine version and cache it. No-op if already cached
    /// or the tunnel isn't connected.
    private func refreshVersion() {
        guard cachedVersion.isEmpty,
              let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected,
              let data = try? JSONSerialization.data(withJSONObject: ["cmd": "version"])
        else { return }
        try? session.sendProviderMessage(data) { [weak self] resp in
            guard let self = self,
                  let resp = resp,
                  let v = String(data: resp, encoding: .utf8), !v.isEmpty
            else { return }
            self.cachedVersion = v
        }
    }

    // A missing/old extension or a timeout is a capability failure, never a VPN failure.
    func getDiagnosticSnapshot(after: Double) throws -> Promise<String> {
        let result = Promise<String>()
        diagnosticMessage(command: "diagnostics", after: after).then { response in
            if response == "{\"available\":false}" {
                result.resolve(withResult: self.diagnosticCheckpoint(after: after) ?? response)
            } else { result.resolve(withResult: response) }
        }.catch { _ in result.resolve(withResult: "{\"available\":false}") }
        return result
    }
    // A postmortem page is marked explicitly and must never trigger live failure diagnosis.
    private func diagnosticCheckpoint(after: Double) -> String? {
        guard after == 0,
              let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: kAppGroup)
        else { return nil }
        let url = directory.appendingPathComponent("native-diagnostics.json")
        guard let metadata = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let saved = metadata.contentModificationDate,
              Date().timeIntervalSince(saved) >= 0, Date().timeIntervalSince(saved) <= 72 * 3600,
              let size = metadata.fileSize, size <= 32768,
              let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 32769), data.count <= 32768,
              let snapshot = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              snapshot["available"] as? Bool == true,
              let envelope = try? JSONSerialization.data(withJSONObject: [
                  "checkpointUtc": ISO8601DateFormatter().string(from: saved), "snapshot": snapshot
              ]), envelope.count <= 32768
        else { return nil }
        return String(data: envelope, encoding: .utf8)
    }
    func clearDiagnostics() throws -> Promise<Void> {
        let result = Promise<Void>()
        diagnosticMessage(command: "clearDiagnostics", after: 0).then { response in
            if response == "{\"available\":true}" { result.resolve(withResult: ()) }
            else { result.reject(withError: NSError(domain: "XrayCore", code: -21,
                userInfo: [NSLocalizedDescriptionKey: "DIAGNOSTICS_UNAVAILABLE"])) }
        }.catch { error in result.reject(withError: error) }
        return result
    }
    func getSystemVpnStatus() throws -> String { return "{\"supported\":false,\"alwaysOn\":null,\"lockdown\":null}" }
    private func diagnosticMessage(command: String, after: Double) -> Promise<String> {
        let promise = Promise<String>()
        let gate = NSLock()
        var completed = false
        let finish: (String) -> Void = { value in
            gate.lock(); defer { gate.unlock() }
            guard !completed else { return }; completed = true
            promise.resolve(withResult: value)
        }
        guard after.isFinite, after >= 0, after <= 9007199254740991,
              let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected,
              let data = try? JSONSerialization.data(withJSONObject: ["cmd":command, "after":after])
        else { finish("{\"available\":false}"); return promise }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { finish("{\"available\":false}") }
        do {
            try session.sendProviderMessage(data) { response in
                guard let response = response, response.count <= 32768,
                      let value = String(data: response, encoding: .utf8)
                else { finish("{\"available\":false}"); return }
                finish(value)
            }
        } catch { finish("{\"available\":false}") }
        return promise
    }

    // MARK: - getStats
    // The engine runs in the NE process, so query it over the provider message
    // channel: the app sends {"cmd":"stats","tag":...}; the extension replies
    // with {"uplink":N,"downlink":N}. Resolves to zeros when not connected.

    func getStats(outboundTag: String) throws -> Promise<TrafficStats> {
        let promise = Promise<TrafficStats>()
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected,
              let data = try? JSONSerialization.data(withJSONObject: ["cmd": "stats", "tag": outboundTag])
        else {
            promise.resolve(withResult: TrafficStats(uplink: 0, downlink: 0))
            return promise
        }
        do {
            try session.sendProviderMessage(data) { resp in
                // Connected but no/invalid reply = the stats pipeline is broken,
                // which is NOT the same as a genuine 0-bytes idle. Reject so the
                // caller can tell the difference (M6).
                guard let resp = resp,
                      let obj = try? JSONSerialization.jsonObject(with: resp) as? [String: Any]
                else {
                    promise.reject(withError: NSError(domain: "XrayCore", code: -20,
                        userInfo: [NSLocalizedDescriptionKey: "STATS_UNAVAILABLE|no stats reply from tunnel"]))
                    return
                }
                let up = (obj["uplink"] as? NSNumber)?.doubleValue ?? 0
                let down = (obj["downlink"] as? NSNumber)?.doubleValue ?? 0
                promise.resolve(withResult: TrafficStats(uplink: up, downlink: down))
            }
        } catch {
            promise.reject(withError: NSError(domain: "XrayCore", code: -20,
                userInfo: [NSLocalizedDescriptionKey: "STATS_UNAVAILABLE|\(error.localizedDescription)"]))
        }
        return promise
    }

    // MARK: - onStateChange
    // Bridges NEVPNStatusDidChange to the JS state callback. Loads the current
    // manager so status is correct even after an app restart, emits the current
    // status once, then streams changes.

    func onStateChange(callback: @escaping (String, String) -> Void) throws {
        self.stateCallback = callback
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, _ in
            guard let self = self else { return }
            if let mgr = managers?.first(where: {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == kTunnelBundleID
            }) {
                self.manager = mgr
            }
            DispatchQueue.main.async {
                if let status = self.manager?.connection.status {
                    self.emitState(status)
                }
                if self.statusObserver == nil {
                    self.statusObserver = NotificationCenter.default.addObserver(
                        forName: .NEVPNStatusDidChange, object: nil, queue: .main
                    ) { [weak self] _ in
                        guard let self = self, let status = self.manager?.connection.status else { return }
                        self.emitState(status)
                    }
                }
            }
        }
    }

    private func emitState(_ status: NEVPNStatus) {
        if status == .connected && preparingTunnelStart { return }
        if status == .connected,
           let session = manager?.connection as? NETunnelProviderSession,
           crossloomSession === session || usesStoredCrossloom() {
            if crossloomSession !== session {
                observeCrossloomReadiness(session)
            }
            return
        }
        cancelCrossloomReadiness()
        let s: String
        switch status {
        case .connecting: s = "connecting"
        case .reasserting: s = "reconnecting"
        case .connected: s = "connected"
        case .disconnecting: s = "disconnecting"
        case .disconnected, .invalid: s = "disconnected"
        @unknown default: s = "disconnected"
        }
        nlog("emitState raw=\(status.rawValue) → \(s) manager=\(ptr(self.manager)) desc=\(self.manager?.localizedDescription ?? "-")")
        if status == .connected { refreshVersion() }
        publishState(s)
    }

    private func publishState(_ state: String, message: String = "") {
        // NEVPNStatusDidChange can fire repeatedly for the same status — dedupe
        // so subscribers don't get a storm of identical 'connected' events.
        if state == lastEmittedState { return }
        lastEmittedState = state
        publishSharedState(state)
        self.stateCallback?(state, message)
    }

    // Managed on the main queue alongside NEVPNStatusDidChange.
    private var crossloomSession: NETunnelProviderSession?
    private var crossloomPoll: DispatchSourceTimer?
    private var crossloomGeneration = 0
    private var preparingTunnelStart = false
    private var olcrtcGeneration = 0

    private func cancelOlcrtcReadiness() {
        olcrtcGeneration += 1
        olcrtcPoll?.cancel()
        olcrtcPoll = nil
    }

    private func cancelCrossloomReadiness() {
        crossloomGeneration += 1
        crossloomPoll?.cancel()
        crossloomPoll = nil
        crossloomSession = nil
    }

    private func usesStoredCrossloom() -> Bool {
        let config = XrayKeychain.load() ?? UserDefaults(suiteName: kAppGroup)?.string(forKey: kConfigKey)
        guard let data = config?.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return obj["crossloom"] != nil
    }

    private func observeCrossloomReadiness(_ session: NETunnelProviderSession) {
        cancelCrossloomReadiness()
        crossloomSession = session
        let generation = crossloomGeneration
        let deadline = ProcessInfo.processInfo.systemUptime + 125
        let message = Data(#"{"cmd":"stats","tag":"crossloom"}"#.utf8)
        publishState("connecting")
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 1.0)
        timer.setEventHandler { [weak self, weak session] in
            guard let self = self, let session = session,
                  self.crossloomGeneration == generation, session.status == .connected
            else { return }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                self.finishCrossloomReadiness(ready: false)
                return
            }
            try? session.sendProviderMessage(message) { [weak self, weak session] data in
                guard let data = data, data.count <= 512,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let readiness = obj["readiness"] as? String,
                      readiness == "ready" || readiness == "failed"
                else { return }
                DispatchQueue.main.async {
                    guard let self = self, let session = session, self.crossloomPoll != nil,
                          self.crossloomGeneration == generation, session.status == .connected
                    else { return }
                        self.finishCrossloomReadiness(ready: readiness == "ready")
                }
            }
        }
        crossloomPoll = timer
        timer.resume()
    }

    private func finishCrossloomReadiness(ready: Bool) {
        crossloomPoll?.cancel()
        crossloomPoll = nil
        if ready {
            refreshVersion()
            publishState("connected")
        } else if manager?.isOnDemandEnabled == true {
            publishState("blocked", message: "Crossloom could not verify traffic")
        } else {
            publishState("error", message: "Crossloom could not verify traffic")
        }
    }

    /// Mirror the state into the App Group and nudge WidgetKit to redraw.
    ///
    /// Deliberately fire-and-forget: a widget that is not installed, or an App
    /// Group that is not configured, must not affect the app's own state
    /// delivery. Reloading timelines is cheap and idempotent when no widget
    /// exists.
    private func publishSharedState(_ state: String) {
        guard let defaults = UserDefaults(suiteName: kAppGroup) else { return }
        defaults.set(state, forKey: XraySharedState.stateKey)
        defaults.set(Date().timeIntervalSince1970, forKey: XraySharedState.updatedAtKey)
        if #available(iOS 14.0, *) {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    // MARK: - hasVpnPermission

    func hasVpnPermission() throws -> Promise<Bool> {
        let promise = Promise<Bool>()
        NETunnelProviderManager.loadAllFromPreferences { managers, error in
            if let error = error {
                // loadAllFromPreferences failing usually means no permission yet
                print("[HybridNitroXrayCore] loadAllFromPreferences error: \(error)")
                promise.resolve(withResult: false)
                return
            }
            // If a matching manager already exists the user already granted VPN permission
            let exists = managers?.contains {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == kTunnelBundleID
            } ?? false
            promise.resolve(withResult: exists)
        }
        return promise
    }

    // MARK: - requestVpnPermission

    func requestVpnPermission() throws -> Promise<Void> {
        let promise = Promise<Void>()
        self.loadOrCreateManager { result in
            switch result {
            case .success(let mgr):
                // Saving the profile triggers the system VPN permission dialog
                mgr.saveToPreferences { error in
                    if let error = error {
                        promise.reject(withError: error)
                    } else {
                        promise.resolve()
                    }
                }
            case .failure(let error):
                promise.reject(withError: error)
            }
        }
        return promise
    }

    // MARK: - isVpnConnected

    func isVpnConnected() throws -> Bool {
        guard let mgr = manager else { return false }
        return mgr.connection.status == .connected
    }

    // MARK: - isEngineRunning

    // On iOS the Go core runs inside the Network Extension and dies with its
    // tunnel, so there is no equivalent of Android's kill-switch hold (an
    // established interface with a dead engine). The two flags are the same
    // fact here.
    func isEngineRunning() throws -> Bool {
        return try isVpnConnected()
    }

    // MARK: - quick connect

    // Android-only concept. There a widget or tile runs in a cold process and
    // has to replay a stored config to start the tunnel; on iOS the equivalent
    // job is done by the system's on-demand rules against an already-saved
    // profile, so there is nothing to store and nothing to enable.
    func setQuickConnectEnabled(enabled: Bool) throws {
        // no-op on iOS
    }

    func isQuickConnectReady() throws -> Bool {
        return false
    }

    // MARK: - clearStoredConfig

    /// Forget everything a process outside the app could start the tunnel
    /// from: the persisted config (Keychain access group + App Group), the
    /// armed olcrtc params, and the VPN profile itself. Meant for sign-out.
    ///
    /// Why the profile too. The widget starts the tunnel through
    /// NETunnelProviderManager directly and the extension reads the persisted
    /// config — the app is not in the loop. With no profile the widget shows
    /// its "open the app" state, and the next start recreates the profile via
    /// requestVpnPermission (one system prompt). Resolves after the profile is
    /// gone, so a caller can rely on the widget being disarmed.
    func clearStoredConfig() throws -> Promise<Void> {
        let promise = Promise<Void>()
        // Всё, что могло держать туннель в воздухе, гасим сразу — как stopXray
        // и stopOlcrtc: иначе таймер готовности обхода тикает по пустому
        // менеджеру, а порт SOCKS числится живым.
        pendingOlcrtcConfig = nil
        olcrtcPort = 0
        olcrtcPoll?.cancel()
        olcrtcPoll = nil
        XrayKeychain.clear()
        UserDefaults(suiteName: kAppGroup)?.removeObject(forKey: kConfigKey)

        var finished = false
        // Единая точка выхода, всегда на главном потоке: здесь трогаются
        // self.manager и lastEmittedState, которые читает наблюдатель статуса.
        let finish: (Error?) -> Void = { [weak self] error in
            DispatchQueue.main.async {
                if finished { return }
                finished = true
                if let error = error {
                    nlog("clearStoredConfig: failed: \(error)")
                    promise.reject(withError: error)
                    return
                }
                guard let self = self else {
                    promise.resolve()
                    return
                }
                self.manager = nil
                // Профиля больше нет — терминальное состояние отдаём сами: от
                // удалённой конфигурации уведомление не придёт. С тем же
                // дедупом, что у emitState, иначе подписчики получат второй
                // 'disconnected' после уже доставленного.
                if self.lastEmittedState != "disconnected" {
                    self.lastEmittedState = "disconnected"
                    self.publishSharedState("disconnected")
                    self.stateCallback?("disconnected", "")
                }
                nlog("clearStoredConfig: done")
                promise.resolve()
            }
        }
        // Страховка от зависших вызовов NE preferences: без неё выход из
        // аккаунта ждал бы вечно. Отклоняем, решать вызывающему.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            finish(NSError(domain: "XrayCore", code: -2,
                           userInfo: [NSLocalizedDescriptionKey: "clearStoredConfig timed out"]))
        }

        // Удаление профилей — только когда туннель уже лежит. Удаление под
        // останавливающимся туннелем теряет финальный переход в disconnected:
        // проверено на устройстве (stop 14:45:54.365, профиль удалён .484,
        // расширение остановилось в 14:45:59 с reason=10). Ошибка удаления —
        // это отказ: сказать «виджет разоружён», оставив профиль, нельзя.
        let removeProfiles: ([NETunnelProviderManager]) -> Void = { mine in
            nlog("clearStoredConfig: profiles to remove: \(mine.count)")
            guard !mine.isEmpty else {
                finish(nil)
                return
            }
            let group = DispatchGroup()
            var firstError: Error?
            for mgr in mine {
                group.enter()
                mgr.removeFromPreferences { error in
                    if let error = error {
                        nlog("clearStoredConfig: removeFromPreferences error: \(error)")
                        if firstError == nil { firstError = error }
                    } else {
                        nlog("clearStoredConfig: profile removed")
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) { finish(firstError) }
        }

        // Менеджеры грузим заново, а не доверяем кешу: при холодном старте с
        // туннелем, поднятым по on-demand, self.manager пуст, а удалять профиль
        // под живым туннелем нельзя.
        NETunnelProviderManager.loadAllFromPreferences { managers, error in
            if let error = error {
                finish(error)
                return
            }
            let mine = (managers ?? []).filter {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == kTunnelBundleID
            }
            let live = mine.first { mgr in
                let s = mgr.connection.status
                return s == .connected || s == .connecting || s == .reasserting || s == .disconnecting
            }
            guard let mgr = live else {
                removeProfiles(mine)
                return
            }

            nlog("clearStoredConfig: tunnel status \(mgr.connection.status.rawValue), stopping and waiting")
            var stopped = false
            var observer: NSObjectProtocol?
            let onStopped = {
                if stopped { return }
                stopped = true
                if let observer = observer { NotificationCenter.default.removeObserver(observer) }
                removeProfiles(mine)
            }
            observer = NotificationCenter.default.addObserver(
                forName: .NEVPNStatusDidChange, object: mgr.connection, queue: .main
            ) { _ in
                let s = mgr.connection.status
                if s == .disconnected || s == .invalid { onStopped() }
            }
            let doStop = {
                if mgr.connection.status != .disconnecting { mgr.connection.stopVPNTunnel() }
            }
            // Как в stopXray: с включённым on-demand голый stop тут же
            // откатывается iOS, и расширение перезапустится уже без конфига.
            if mgr.isOnDemandEnabled {
                mgr.isOnDemandEnabled = false
                mgr.saveToPreferences { _ in doStop() }
            } else {
                doStop()
            }
            // Таймаут — от зависшего расширения; профиль всё равно удалим.
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                if !stopped { nlog("clearStoredConfig: timeout waiting for disconnected") }
                onStopped()
            }
        }
        return promise
    }

    // MARK: - requestNotificationPermission
    // iOS does not require notification permission for VPN — returning true immediately.

    func requestNotificationPermission() throws -> Promise<Bool> {
        return Promise.resolved(withResult: true)
    }

    // MARK: - startXray

    func startXray(configJson: String) throws -> Promise<Void> {
        let promise = Promise<Void>()
        DispatchQueue.main.async {
            self.beginTunnelStart(configJson: configJson, promise: promise)
        }
        return promise
    }

    private func beginTunnelStart(configJson: String, promise: Promise<Void>) {
        preparingTunnelStart = true
        cancelCrossloomReadiness()
        cancelOlcrtcReadiness()
        let finish: (Error?) -> Void = { error in
            DispatchQueue.main.async {
                self.preparingTunnelStart = false
                if let error = error {
                    promise.reject(withError: error)
                } else {
                    if self.pendingOlcrtcConfig != nil { self.observeOlcrtcReadiness() }
                    promise.resolve()
                }
                if let status = self.manager?.connection.status, status == .connected {
                    self.emitState(status)
                }
            }
        }
        // 0. If an olcrtc client config is armed (startOlcrtc was called), embed
        //    it as a top-level "olcrtc" block so the NE starts olcrtc before xray.
        //    xray's config already dials through it via dialerProxy.
        let effectiveConfig = embedOlcrtc(into: configJson)

        // 1. Persist config so the Extension can read it on an on-demand cold
        //    start (when startVPNTunnel options aren't available). Prefer the
        //    encrypted Keychain; fall back to the App Group only if the shared
        //    keychain group isn't configured.
        let configJson = effectiveConfig
        if XrayKeychain.save(configJson) {
            print("[HybridNitroXrayCore] Config saved to Keychain (shared group).")
        } else if let defaults = UserDefaults(suiteName: kAppGroup) {
            print("[HybridNitroXrayCore] Keychain unavailable; wrote config to App Group.")
            defaults.set(configJson, forKey: kConfigKey)
        } else {
            let errorMsg = "No secure store: Keychain group and App Group '\(kAppGroup)' both unavailable. Check entitlements."
            print("[HybridNitroXrayCore] ERROR: \(errorMsg)")
            finish(NSError(domain: "XrayCore", code: -1,
                           userInfo: [NSLocalizedDescriptionKey: errorMsg]))
            return
        }

        // 2. Load / create the VPN manager profile
        self.loadOrCreateManager { result in
            switch result {
            case .failure(let error):
                finish(error)

            case .success(let mgr):
                nlog("startXray: manager \(ptr(mgr)) desc=\(mgr.localizedDescription ?? "-") status=\(mgr.connection.status.rawValue) (was \(ptr(self.manager)))")
                self.manager = mgr

                // 3. Save profile (needed on first run; no-op on subsequent calls)
                mgr.saveToPreferences { saveError in
                    if let saveError = saveError {
                        nlog("startXray: saveToPreferences error \(saveError)")
                        finish(saveError)
                        return
                    }
                    nlog("startXray: saved")

                    // 4. Reload from preferences (required by Apple after save)
                    mgr.loadFromPreferences { loadError in
                        if let loadError = loadError {
                            nlog("startXray: loadFromPreferences error \(loadError)")
                            finish(loadError)
                            return
                        }
                        nlog("startXray: loaded, status=\(mgr.connection.status.rawValue)")

                        // Actually launch the tunnel with the new config.
                        let launch: () -> Void = {
                            do {
                                try mgr.connection.startVPNTunnel(options: [
                                    "config": configJson as NSObject
                                ])
                                nlog("startXray: startVPNTunnel called")
                                finish(nil)
                            } catch {
                                nlog("startXray: startVPNTunnel error \(error)")
                                finish(error)
                            }
                        }

                        // 5. Start the tunnel — but iOS IGNORES startVPNTunnel while
                        //    the tunnel is already up, so a mode/server switch would
                        //    stay on the OLD config. If we're connected, stop first,
                        //    wait for .disconnected, then launch the new config (now
                        //    in Keychain, so an on-demand reconnect also uses it).
                        let status = mgr.connection.status
                        if status == .connected || status == .connecting
                            || status == .reasserting || status == .disconnecting {
                            nlog("startXray: status \(status.rawValue) busy → stop first, waiting for disconnected")
                            var obs: NSObjectProtocol?
                            obs = NotificationCenter.default.addObserver(
                                forName: .NEVPNStatusDidChange,
                                object: mgr.connection, queue: .main
                            ) { _ in
                                if mgr.connection.status == .disconnected {
                                    if let obs = obs { NotificationCenter.default.removeObserver(obs) }
                                    launch()
                                }
                            }
                            mgr.connection.stopVPNTunnel()
                        } else {
                            launch()
                        }
                    }
                }
            }
        }
    }

    // MARK: - stopXray

    func stopXray() throws -> Promise<Void> {
        DispatchQueue.main.async {
            self.cancelOlcrtcReadiness()
            self.cancelCrossloomReadiness()
        }
        let promise = Promise<Void>()
        // Explicit disconnect must WIN over the kill switch. When the kill switch
        // is on, the profile has on-demand enabled (NEOnDemandRuleConnect), so a
        // plain stopVPNTunnel() is immediately undone by iOS reconnecting — the
        // Disconnect button appears to do nothing. So: disable on-demand, persist,
        // THEN stop. The persisted kill-switch flag is untouched, so the next
        // connect re-enables on-demand via loadOrCreateManager.
        let finishStop: (NETunnelProviderManager?) -> Void = { [weak self] mgr in
            guard let mgr = mgr else {
                self?.manager = nil
                promise.resolve()
                return
            }
            let doStop = {
                // Keep self.manager pointing at this profile — the NEVPNStatus
                // observer reads self.manager?.connection.status to emit the
                // 'disconnecting' → 'disconnected' events. Nil-ing it here would
                // silence them and the UI would stay stuck on 'connected'.
                self?.manager = mgr
                mgr.connection.stopVPNTunnel()
                promise.resolve()
            }
            if mgr.isOnDemandEnabled {
                mgr.isOnDemandEnabled = false
                mgr.onDemandRules = []
                mgr.saveToPreferences { _ in doStop() }
            } else {
                doStop()
            }
        }
        if let mgr = manager {
            finishStop(mgr)
        } else {
            // App may have just opened with the VPN already up via on-demand and
            // no manager cached yet — load it so we can actually stop it.
            NETunnelProviderManager.loadAllFromPreferences { managers, _ in
                finishStop(managers?.first {
                    ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == kTunnelBundleID
                })
            }
        }
        return promise
    }

    // MARK: - Kill switch (iOS: second pass — see docs/IMPLEMENTATION_PLAN.md)
    // iOS kill switch: on-demand keeps the VPN "always on" (reconnects), and
    // includeAllNetworks blocks traffic that would otherwise bypass the tunnel
    // while it's down — the fail-closed behavior. Persisted in UserDefaults and
    // written onto the tunnel profile. Note: enabling this shows the system VPN
    // save prompt on first apply, and the OS enforces it (unlike Android's
    // app-level hold). Takes effect on the next connect.

    private static let kKillSwitchKey = "xray_kill_switch"
    private static let kVpnNameKey = "xray_vpn_name"
    private var olcrtcPoll: DispatchSourceTimer?

    func setKillSwitch(enabled: Bool) throws -> Promise<Void> {
        UserDefaults.standard.set(enabled, forKey: Self.kKillSwitchKey)
        let promise = Promise<Void>()
        self.loadOrCreateManager { result in
            switch result {
            case .failure(let error):
                promise.reject(withError: error)
            case .success(let mgr):
                if enabled {
                    let rule = NEOnDemandRuleConnect()
                    rule.interfaceTypeMatch = .any
                    mgr.onDemandRules = [rule]
                    mgr.isOnDemandEnabled = true
                } else {
                    mgr.onDemandRules = []
                    mgr.isOnDemandEnabled = false
                }
                if let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol {
                    // Keep the extension's WebRTC sockets on the underlying
                    // network, as in loadOrCreateManager.
                    proto.includeAllNetworks = enabled && !self.usingWebRTCTransport()
                    proto.excludeLocalNetworks = true
                }
                mgr.isEnabled = true
                self.manager = mgr
                mgr.saveToPreferences { error in
                    if let error = error {
                        promise.reject(withError: error)
                    } else {
                        promise.resolve()
                    }
                }
            }
        }
        return promise
    }

    func isKillSwitchEnabled() throws -> Bool {
        return UserDefaults.standard.bool(forKey: Self.kKillSwitchKey)
    }

    // MARK: - olcrtc (iOS)
    // olcrtc runs inside the Network Extension (that's where the merged core
    // loads), not in this app process — so it can't be started before the
    // tunnel exists. Instead we record the client config here; startXray embeds
    // it as a top-level "olcrtc" block in the config, and the NE starts olcrtc
    // (SOCKS-only) before xray. Memory-tight: merged runtime peaks ~57MB in the
    // NE (~50MB budget). The JS flow (startOlcrtc → connect) is unchanged.

    private var pendingOlcrtcConfig: String?
    private var olcrtcPort: Int = 0

    func startOlcrtc(configJson: String) throws -> Promise<Void> {
        pendingOlcrtcConfig = configJson
        // Resolve the SOCKS port (must match the dialerProxy the config builder
        // wires). Default 10808, same as the native side.
        var port = 10808
        if let data = configJson.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let p = obj["socksPort"] as? NSNumber, p.intValue > 0 {
            port = p.intValue
        }
        olcrtcPort = port
        return Promise.resolved(withResult: ())
    }

    func stopOlcrtc() throws -> Promise<Void> {
        pendingOlcrtcConfig = nil
        olcrtcPort = 0
        DispatchQueue.main.async { self.cancelOlcrtcReadiness() }
        return Promise.resolved(withResult: ())
    }

    func getOlcrtcSocksPort() throws -> Double {
        return Double(olcrtcPort)
    }

    func isOlcrtcRunning() throws -> Bool {
        // On iOS olcrtc runs inside the tunnel, which doesn't exist until
        // connect. Report "armed" (a client config was set via startOlcrtc) so
        // the connect-olcrtc paths — which check this BEFORE connecting — proceed.
        return pendingOlcrtcConfig != nil
    }

    /// Poll the NE's olcrtc readiness over sendProviderMessage and emit state
    /// events so the app can show "establishing bypass…" until olcrtc can
    /// actually carry traffic. On iOS 'connected' fires while olcrtc's WebRTC
    /// handshake (+retries) is still in progress. Emits the sub-state via the
    /// state `message`: "proxy-connecting" / "proxy-ready" / "proxy-failed".
    /// (App Group UserDefaults doesn't propagate NE→app reliably, so we query
    /// the extension directly — the same channel getStats uses.)
    private func observeOlcrtcReadiness() {
        cancelOlcrtcReadiness()
        let generation = olcrtcGeneration
        let deadline = Date().addingTimeInterval(60)
        var last: String? = nil

        // A repeating timer, NOT a recursive reschedule. The old version returned
        // (dying silently, forever) whenever self.manager was momentarily nil or
        // the status wasn't yet .connected — which is exactly the cold-start case
        // (the manager/session is still settling). A ticking timer instead just
        // skips that tick and tries again, and only stops on a terminal result.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.3, repeating: 1.0)

        let stop: () -> Void = { [weak self] in
            self?.cancelOlcrtcReadiness()
        }

        timer.setEventHandler { [weak self] in
            guard let self = self, self.olcrtcGeneration == generation else { return }
            if Date() > deadline { stop(); return }
            guard let session = self.manager?.connection as? NETunnelProviderSession else {
                return // manager not ready yet — keep ticking
            }
            switch session.status {
            case .disconnected, .invalid:
                stop(); return // genuinely torn down
            case .connecting, .reasserting:
                return // still coming up — keep ticking
            case .connected:
                break
            @unknown default:
                return
            }
            guard let data = try? JSONSerialization.data(withJSONObject: ["cmd": "olcrtcStatus"])
            else { return }
            do {
                try session.sendProviderMessage(data) { [weak self, weak session] resp in
                    let s = resp.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    DispatchQueue.main.async {
                        guard let self = self, let session = session,
                              self.olcrtcGeneration == generation,
                              self.pendingOlcrtcConfig != nil,
                              self.manager?.connection === session,
                              session.status == .connected,
                              !s.isEmpty, s != last
                        else { return }
                        last = s
                        self.stateCallback?("connected", "proxy-\(s)")
                        if s == "ready" || s == "failed" { stop() }
                    }
                }
            } catch {
                // transient send failure — the next tick retries
            }
        }
        olcrtcPoll = timer
        timer.resume()
    }

    /// WebRTC sockets from the extension need access to the underlying network.
    ///
    /// `pendingOlcrtcConfig` alone is not enough: it lives in memory and is nil
    /// in a fresh process, so an app relaunch (or any setKillSwitch call before
    /// startOlcrtc) would rewrite the profile as if olcrtc were not in play and
    /// switch includeAllNetworks back on. The persisted config is the durable
    /// answer for both transport blocks when the extension starts without
    /// options.
    private func usingWebRTCTransport() -> Bool {
        if pendingOlcrtcConfig != nil { return true }
        let stored = XrayKeychain.load() ?? UserDefaults(suiteName: kAppGroup)?.string(forKey: kConfigKey)
        guard let data = stored?.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return obj["olcrtc"] != nil || obj["crossloom"] != nil
    }

    /// If an olcrtc client config is armed, inject it as the config's top-level
    /// "olcrtc" block so the NE starts olcrtc before xray. Returns the config
    /// unchanged when nothing is armed or JSON handling fails.
    private func embedOlcrtc(into configJson: String) -> String {
        guard let olcrtcJson = pendingOlcrtcConfig,
              let cfgData = configJson.data(using: .utf8),
              var cfg = (try? JSONSerialization.jsonObject(with: cfgData)) as? [String: Any],
              let olData = olcrtcJson.data(using: .utf8),
              let ol = (try? JSONSerialization.jsonObject(with: olData)) as? [String: Any]
        else { return configJson }
        cfg["olcrtc"] = ol
        guard let out = try? JSONSerialization.data(withJSONObject: cfg),
              let s = String(data: out, encoding: .utf8) else { return configJson }
        return s
    }

    // iOS: the system owns the VPN status UI; notification text isn't applicable.
    func setNotificationConfig(config: NotificationConfig) throws {
        // no-op
    }

    private static let kConnectionInfoKey = "xray_connection_info"

    func setConnectionInfo(json: String) throws {
        if json.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.kConnectionInfoKey)
        } else {
            UserDefaults.standard.set(json, forKey: Self.kConnectionInfoKey)
        }
        // Mirror into the App Group as well, so process-external surfaces can
        // read it. A widget cannot see UserDefaults.standard — that container
        // belongs to the app — and it needs this to know whether the stored
        // connection chains through olcrtc: on iOS the side-channel is started
        // by the APP handing its params to the Network Extension, so a tunnel
        // brought up without the app running has no bypass behind it. The
        // widget uses this to send the user into the app instead of starting a
        // tunnel that would come up empty.
        if let shared = UserDefaults(suiteName: kAppGroup) {
            if json.isEmpty {
                shared.removeObject(forKey: XraySharedState.connectionInfoKey)
            } else {
                shared.set(json, forKey: XraySharedState.connectionInfoKey)
            }
        }
    }

    func getConnectionInfo() throws -> String {
        return UserDefaults.standard.string(forKey: Self.kConnectionInfoKey) ?? ""
    }

    // Branding: the name shown in iOS Settings → VPN. Persisted; applied to the
    // profile on the next connect. If a profile already exists, also refresh it
    // now so the rename shows without waiting for a reconnect.
    func setVpnName(name: String) throws {
        let trimmed = name.isEmpty ? "Xray VPN" : name
        UserDefaults.standard.set(trimmed, forKey: Self.kVpnNameKey)
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, _ in
            guard let mgr = managers?.first(where: {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == kTunnelBundleID
            }) else { return }
            mgr.localizedDescription = trimmed
            (mgr.protocolConfiguration as? NETunnelProviderProtocol)?.serverAddress = trimmed
            mgr.saveToPreferences(completionHandler: nil)
            self?.manager = mgr
        }
    }

    // MARK: - Private helpers

    private func loadOrCreateManager(completion: @escaping (Result<NETunnelProviderManager, Error>) -> Void) {
        NETunnelProviderManager.loadAllFromPreferences { managers, error in
            if let error = error {
                completion(.failure(error))
                return
            }

            // Reuse an existing manager if one matches our extension
            let existing = managers?.first {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == kTunnelBundleID
            }

            let mgr = existing ?? NETunnelProviderManager()

            let vpnName = UserDefaults.standard.string(forKey: Self.kVpnNameKey) ?? "Xray VPN"
            let killSwitch = UserDefaults.standard.bool(forKey: Self.kKillSwitchKey)

            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = kTunnelBundleID
            proto.serverAddress = vpnName   // Shown in iOS Settings → VPN
            // Pass the App Group + resolved keychain group so the Extension reads
            // config from the exact same places, without hardcoding identifiers.
            proto.providerConfiguration = [
                "appGroup": kAppGroup,
                "keychainGroup": XrayKeychain.resolveAccessGroup() ?? "",
                "crossloomKeepTunnelOnFailure": killSwitch,
            ]

            // Re-apply the persisted kill-switch setting on every profile write,
            // otherwise rebuilding proto here would drop includeAllNetworks.
            // olcrtc runs inside the NE and its own WebRTC connection to the
            // carrier (wbstream) MUST bypass the tunnel. includeAllNetworks would
            // capture that connection and loop it (olcrtc → tunnel → olcrtc) →
            // the tunnel shows "connected" but no traffic ever flows. So force
            // includeAllNetworks off whenever olcrtc is in use. On-demand still
            // applies (auto-reconnect); we only drop the fail-closed part, which
            // is unavoidable for olcrtc on iOS.
            proto.includeAllNetworks = killSwitch && !self.usingWebRTCTransport()
            proto.excludeLocalNetworks = true

            mgr.protocolConfiguration = proto
            mgr.localizedDescription = vpnName
            mgr.isEnabled = true
            if killSwitch {
                let rule = NEOnDemandRuleConnect()
                rule.interfaceTypeMatch = .any
                mgr.onDemandRules = [rule]
                mgr.isOnDemandEnabled = true
            } else {
                mgr.onDemandRules = []
                mgr.isOnDemandEnabled = false
            }

            completion(.success(mgr))
        }
    }
}
