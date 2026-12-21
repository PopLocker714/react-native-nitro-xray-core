import { NitroXrayCore, addStateListener } from './native'
import type { StateListener } from './native'
import { buildXrayConfig, buildOlcrtcTunnelConfig } from './config/build'
import type { BuildConfigOptions, OlcrtcTunnelOptions } from './config/build'
import { buildCrossloomTunnelConfig } from './config/crossloom'
import type { CrossloomProfile } from './config/crossloom'
import {
  parseShareLink,
  parseSubscription,
  parseSubscriptionUserInfo,
} from './subscription/parse'
import type { ParsedServer, SubscriptionInfo } from './subscription/types'
import type { TrafficStats, NotificationConfig } from './specs/nitro-xray-core.nitro'
import { urlTest } from './urltest/urltest'
import type { UrlTestOptions, UrlTestResult } from './urltest/urltest'
import type { OlcrtcClientConfig } from './olcrtc/types'
import { createSerialLock } from './lock'
import { XrayError, toXrayError } from './errors'
import { CORE_VERSIONS } from './generated/core-versions'
import type { CoreVersions } from './generated/core-versions'

export interface ConnectOptions extends BuildConfigOptions {}

// Serialize all engine/profile-mutating calls. Without this, overlapping calls
// (a double-tapped Connect, or connect-then-disconnect) interleave: on iOS a
// disconnect during an in-flight connect can be silently lost and the tunnel
// comes up anyway; on Android the start-completion slot races. Read-only calls
// (stats, isConnected, version, ...) are intentionally NOT locked.
const withLock = createSerialLock()

/** Default timeout for subscription HTTP fetches (ms). */
const SUBSCRIPTION_TIMEOUT_MS = 15000

/** Result of {@link XrayClient.fromSubscriptionWithInfo}. */
export interface SubscriptionResult {
  servers: ParsedServer[]
  /** Quota/expiry from the `subscription-userinfo` header, if the server sent it. */
  info: SubscriptionInfo | null
}

/** What the tunnel is currently connected to — see {@link XrayClient.currentConnection}. */
export interface ConnectionInfo {
  mode: 'direct' | 'olcrtc-chained' | 'olcrtc-only' | 'crossloom'
  /** The subscription proxy server when this mode uses one. */
  server?: { tag: string; address: string; port: number; protocol: string }
  /** The olcrtc side-channel params (present for olcrtc-chained / olcrtc-only). */
  olcrtc?: { carrier: string; roomId: string; transport: string }
  /**
   * Human-readable name of this connection, for the Android notification.
   *
   * Substituted into the `{connection}` placeholder of the notification text
   * (see setNotificationConfig). Without it the server tag is used, which is
   * empty for olcrtc-only — so pass a label whenever you offer a bypass-only
   * entry, or its notification stays generic.
   */
  label?: string
}

// The olcrtc client config armed via startOlcrtc(), so connect()/connectOlcrtcOnly()
// can record the side-channel params into the persisted connection info.
let armedOlcrtc: OlcrtcClientConfig | null = null

function olcrtcMeta(): ConnectionInfo['olcrtc'] | undefined {
  if (!armedOlcrtc) return undefined
  return {
    carrier: armedOlcrtc.carrier,
    roomId: armedOlcrtc.roomId,
    transport: armedOlcrtc.transport ?? 'vp8channel',
  }
}

function persistConnectionInfo(info: ConnectionInfo): void {
  try {
    NitroXrayCore.setConnectionInfo(JSON.stringify(info))
  } catch {
    // best-effort — connection info is informational only
  }
}

function clearConnectionInfo(): void {
  try {
    NitroXrayCore.setConnectionInfo('')
  } catch {
    // best-effort
  }
}

// Session-continuous traffic accounting per outbound tag. Raw engine counters
// reset whenever the engine restarts (e.g. server switch); these sessions fold
// each engine generation into a baseline so totals only grow mid-session.
import { TrafficSession } from './stats/session'

const trafficSessions = new Map<string, TrafficSession>()

function trafficSession(tag: string): TrafficSession {
  let session = trafficSessions.get(tag)
  if (!session) {
    session = new TrafficSession()
    trafficSessions.set(tag, session)
  }
  return session
}

function resetTrafficSessions(): void {
  for (const session of trafficSessions.values()) session.reset()
}

// Engine restarts (server switch) are detected primarily via state events:
// 'connecting' freezes the sessions, the next terminal state banks the
// previous engine generation. This catches restarts even when the new
// counter overtakes the old one before the next poll (backgrounded app) —
// the raw<last heuristic in TrafficSession stays as a fallback for
// platforms where state events don't fire.
let sessionStateHookRegistered = false

function ensureSessionStateHook(): void {
  if (sessionStateHookRegistered) return
  sessionStateHookRegistered = true
  addStateListener((state) => {
    if (state === 'connecting') {
      for (const session of trafficSessions.values()) session.suspend()
    } else if (
      state === 'connected' ||
      state === 'disconnected' ||
      state === 'error' ||
      state === 'blocked'
    ) {
      for (const session of trafficSessions.values()) session.commitRestart()
    }
  })
}

async function fetchSubscription(
  url: string,
  init?: RequestInit
): Promise<Response> {
  // Time-box the fetch: on a throttled/censored network (exactly where this
  // library is used) a subscription host can hold the socket open forever, and
  // the app's spinner would spin with no way to cancel.
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), SUBSCRIPTION_TIMEOUT_MS)
  try {
    const response = await fetch(url, {
      signal: controller.signal,
      ...init,
      headers: {
        'User-Agent': 'react-native-nitro-xray-core',
        Accept: '*/*',
        ...init?.headers,
      },
    })
    if (!response.ok) {
      throw new XrayError(
        'SUBSCRIPTION_HTTP_ERROR',
        `Subscription fetch failed: HTTP ${response.status}`
      )
    }
    return response
  } catch (e) {
    if (e instanceof Error && e.name === 'AbortError') {
      throw new XrayError(
        'SUBSCRIPTION_TIMEOUT',
        `Subscription fetch timed out after ${SUBSCRIPTION_TIMEOUT_MS}ms`
      )
    }
    throw e
  } finally {
    clearTimeout(timer)
  }
}

/**
 * High-level VPN client: the recommended entry point for apps.
 *
 * It layers subscription parsing and typed config building on top of the raw
 * Nitro engine, while leaving `startRaw` as an escape hatch for callers that
 * already have hand-written Xray JSON.
 *
 * The proxy outbound is always tagged `proxy` (overridable), and `stats()`
 * queries that same tag — so traffic accounting works out of the box.
 */
export const XrayClient = {
  /** Parse a subscription URL's contents (base64 blob or raw links). */
  parseSubscription(payload: string): ParsedServer[] {
    return parseSubscription(payload)
  },

  /** Parse a single share link (vless/vmess/ss/trojan). */
  parseLink(uri: string): ParsedServer | null {
    return parseShareLink(uri)
  },

  /**
   * Fetch a subscription over HTTP and parse it into a server list.
   * A default User-Agent is sent because many subscription servers gate or
   * shape their response by client UA; override via `init.headers`.
   */
  async fromSubscription(
    url: string,
    init?: RequestInit
  ): Promise<ParsedServer[]> {
    const response = await fetchSubscription(url, init)
    return parseSubscription(await response.text())
  },

  /**
   * Like {@link fromSubscription}, but also returns account quota/expiry
   * parsed from the `subscription-userinfo` response header (bytes used,
   * total quota, expiry timestamp). `info` is null when the server does not
   * send the header.
   */
  async fromSubscriptionWithInfo(
    url: string,
    init?: RequestInit
  ): Promise<SubscriptionResult> {
    const response = await fetchSubscription(url, init)
    return {
      servers: parseSubscription(await response.text()),
      info: parseSubscriptionUserInfo(
        response.headers.get('subscription-userinfo')
      ),
    }
  },

  /** Build a full Xray config from a parsed server without connecting. */
  buildConfig(
    server: ParsedServer,
    options?: ConnectOptions
  ): Record<string, unknown> {
    return buildXrayConfig(server, options)
  },

  /**
   * Connect to a parsed server. Builds the config, then starts the engine.
   * Resolves once the native engine has actually started.
   */
  async connect(server: ParsedServer, options?: ConnectOptions): Promise<void> {
    return withLock(async () => {
      // A plain direct connect (no olcrtc option) must not drag an armed olcrtc
      // along: on iOS the merged WebRTC runtime would still spin up inside the
      // NE (~57MB, battery) even though traffic routes directly; on Android it
      // would keep an unused side-channel alive. Stop it unless this connect
      // actually chains through olcrtc.
      if (!options?.olcrtc && NitroXrayCore.isOlcrtcRunning()) {
        try {
          await NitroXrayCore.stopOlcrtc()
        } catch {
          // ignore — proceed with the connect regardless
        }
      }
      // A fresh connection starts a fresh traffic session; switching servers
      // while connected keeps accumulating across the engine restart.
      ensureSessionStateHook()
      if (!NitroXrayCore.isVpnConnected()) resetTrafficSessions()
      const config = buildXrayConfig(server, options)
      persistConnectionInfo({
        mode: options?.olcrtc ? 'olcrtc-chained' : 'direct',
        server: {
          tag: server.tag,
          address: server.address,
          port: server.port,
          protocol: server.protocol,
        },
        olcrtc: options?.olcrtc ? olcrtcMeta() : undefined,
      })
      try {
        await NitroXrayCore.startXray(JSON.stringify(config))
      } catch (e) {
        throw toXrayError(e, 'ENGINE_START_FAILED')
      }
    })
  },

  /** Start the engine from raw Xray JSON (escape hatch / advanced use). */
  async startRaw(configJson: string): Promise<void> {
    return withLock(async () => {
      ensureSessionStateHook()
      if (!NitroXrayCore.isVpnConnected()) resetTrafficSessions()
      // Raw JSON has no structured metadata to record; clear any stale info so
      // currentConnection() doesn't report a previous connection.
      clearConnectionInfo()
      try {
        await NitroXrayCore.startXray(configJson)
      } catch (e) {
        throw toXrayError(e, 'ENGINE_START_FAILED')
      }
    })
  },

  /**
   * Connect a provisioned Crossloom profile as the system tunnel.
   * The command returns after engine start. The state stream reports
   * `connected` after a successful HTTPS request through Crossloom.
   */
  async connectCrossloomOnly(
    profile: CrossloomProfile,
    options?: { label?: string },
  ): Promise<void> {
    return withLock(async () => {
      if (NitroXrayCore.isOlcrtcRunning()) {
        await NitroXrayCore.stopOlcrtc()
      }
      armedOlcrtc = null
      ensureSessionStateHook()
      if (!NitroXrayCore.isVpnConnected()) resetTrafficSessions()
      persistConnectionInfo({ mode: 'crossloom', label: options?.label })
      try {
        await NitroXrayCore.startXray(JSON.stringify(buildCrossloomTunnelConfig(profile)))
      } catch (e) {
        clearConnectionInfo()
        throw toXrayError(e, 'ENGINE_START_FAILED')
      }
    })
  },

  /**
   * Stop the engine and tear down the tunnel. Also stops olcrtc if it's
   * running, so the WebRTC side-channel doesn't keep talking to the carrier
   * after the user disconnects.
   */
  async disconnect(): Promise<void> {
    return withLock(async () => {
      // olcrtc is torn down by the native stop path (Android stopVpn / iOS NE
      // stopTunnel) in the BACKGROUND, so its slow WebRTC teardown (~seconds)
      // doesn't block the user-visible disconnect (the lock icon / status).
      await NitroXrayCore.stopXray()
      resetTrafficSessions()
      clearConnectionInfo()
    })
  },

  /**
   * Synchronous best-effort flag: is the tunnel INTERFACE up.
   *
   * Not the same question as "is traffic flowing". On Android it stays true
   * across a server switch and during a kill-switch hold, where the tunnel is
   * deliberately kept up with a dead engine. Pair it with {@link isEngineRunning}
   * to tell those apart.
   */
  isConnected(): boolean {
    return NitroXrayCore.isVpnConnected()
  },

  /**
   * Whether the proxy engine is running behind the tunnel.
   *
   * `isConnected() && !isEngineRunning()` is the kill-switch blackhole: the
   * interface is capturing traffic and dropping it. That is the one state a UI
   * must render as "blocked", never as "connected" — and reading it here is how
   * a freshly reloaded JS context recovers it, since the native state stream
   * only reports transitions.
   */
  isEngineRunning(): boolean {
    return NitroXrayCore.isEngineRunning()
  },

  /**
   * Opt in to storing the last successful connection so a home-screen widget,
   * Quick Settings tile or shortcut can bring the tunnel back up without the JS
   * runtime. Off by default: the stored config carries the server credential,
   * so only enable it if you actually ship such an entry point. Disabling wipes
   * what was stored. Android only; a no-op on iOS.
   */
  setQuickConnectEnabled(enabled: boolean): void {
    try {
      NitroXrayCore.setQuickConnectEnabled(enabled)
    } catch {
      // older native build without the API — the feature simply stays off
    }
  },

  /**
   * Whether a one-tap reconnect is possible right now: enabled, and at least
   * one connection has succeeded since. Use it to render the widget's
   * "open the app first" state.
   */
  isQuickConnectReady(): boolean {
    try {
      return NitroXrayCore.isQuickConnectReady()
    } catch {
      return false
    }
  },

  /**
   * Forget everything a process outside the app could bring the tunnel up
   * from — persisted config, armed olcrtc params and, on iOS, the VPN profile
   * itself. Call it on sign-out, after disconnect(). The next connect() on iOS
   * asks for VPN permission again, because the profile is recreated.
   */
  async clearStoredConfig(): Promise<void> {
    // An older native build without the method could not have stored anything.
    // Real failures (profile not removed, no context) MUST propagate: a caller
    // told "disarmed" while the profile is still there would sign the user out
    // with a widget that can still bring the tunnel up.
    const native = NitroXrayCore as unknown as { clearStoredConfig?: () => Promise<void> }
    if (typeof native.clearStoredConfig !== 'function') return
    // Under the same lock as connect()/disconnect(): wiping the config and the
    // profile under an in-flight startXray would strand it waiting for a
    // .disconnected that never comes.
    return withLock(async () => {
      armedOlcrtc = null
      await NitroXrayCore.clearStoredConfig()
    })
  },

  /**
   * What the tunnel is currently connected to — server, protocol, mode, and
   * olcrtc params. Persisted natively, so it's correct even on a fresh app
   * launch when the tunnel was brought up by on-demand while the app was closed.
   * Returns null if nothing is connected (or the info was never recorded, e.g.
   * a raw `startRaw` connection). Pair with {@link isConnected} for live state.
   */
  currentConnection(): ConnectionInfo | null {
    const raw = NitroXrayCore.getConnectionInfo()
    if (!raw) return null
    try {
      return JSON.parse(raw) as ConnectionInfo
    } catch {
      return null
    }
  },

  /**
   * Session-cumulative traffic counters for the proxy outbound (default tag
   * 'proxy'). Unlike the raw engine counters (which reset every time the
   * engine restarts, e.g. on server switch), these keep growing for the whole
   * VPN session: switching servers does not zero them. The session resets on
   * `disconnect()`, and on a `connect()` that starts with the tunnel down —
   * keyed on the tunnel, not on the reported state, so reconnecting out of a
   * kill-switch hold keeps accumulating.
   *
   * Accuracy note: bytes transferred between the last poll before a switch
   * and the engine restart are not banked — totals are display-grade, not
   * billing-grade.
   */
  async stats(outboundTag = 'proxy'): Promise<TrafficStats> {
    ensureSessionStateHook()
    let raw: TrafficStats
    try {
      raw = await NitroXrayCore.getStats(outboundTag)
    } catch (e) {
      // Connected but the stats pipeline returned nothing (not a real 0-idle).
      throw toXrayError(e, 'STATS_UNAVAILABLE')
    }
    return trafficSession(outboundTag).update(raw)
  },

  /**
   * Raw engine counters for one outbound tag — cumulative since the current
   * engine instance started, resetting on every restart (server switch).
   * Prefer `stats()` for UI display.
   */
  async statsRaw(outboundTag = 'proxy'): Promise<TrafficStats> {
    try {
      return await NitroXrayCore.getStats(outboundTag)
    } catch (e) {
      throw toXrayError(e, 'STATS_UNAVAILABLE')
    }
  },

  /**
   * Xray-core version as reported by the running engine — e.g. "26.3.27".
   *
   * Returns "" when the engine cannot be asked: on iOS the Go core lives in
   * the Network Extension, so the value is only cached after the first
   * connect. Prefer {@link XrayClient.coreVersions}, which falls back to the
   * version compiled into the shipped binary.
   */
  version(): string {
    try {
      return NitroXrayCore.getVersion()
    } catch {
      return ''
    }
  },

  /**
   * Versions of every native core in this build — Xray-core and olcrtc.
   *
   * `xray` prefers what the running engine reports and falls back to the
   * version extracted from the shipped binary, so it is never empty and never
   * changes shape mid-session (the iOS cache is empty until the first
   * connect). The remaining fields are compile-time facts read out of the
   * binaries at build time by `scripts/gen-core-versions.ts` — olcrtc has no
   * runtime version symbol at all, and on iOS it does not even run in the app
   * process.
   */
  coreVersions(): CoreVersions {
    return { ...CORE_VERSIONS, xray: this.version() || CORE_VERSIONS.xray }
  },

  /**
   * Toggle the kill switch. Android: on engine failure the TUN stays up and
   * blackholes traffic instead of leaking (app-level, fail-closed). iOS:
   * `NEOnDemandRule` + `includeAllNetworks` on the profile (OS-enforced) —
   * note this rewrites the profile and may show the system VPN prompt.
   * Explicit disconnect always wins.
   */
  async setKillSwitch(enabled: boolean): Promise<void> {
    // Serialized: on iOS this rewrites the tunnel profile (saveToPreferences),
    // which must not race a connect/disconnect.
    return withLock(() => NitroXrayCore.setKillSwitch(enabled))
  },

  /** Current kill-switch flag (persisted across app restarts). */
  isKillSwitchEnabled(): boolean {
    return NitroXrayCore.isKillSwitchEnabled()
  },

  /**
   * Probe reachability latency for each server and return the list sorted
   * fastest-first (unreachable last). MVP: HTTP probe to `address:port` —
   * ranking-grade signal, not proxy throughput. See `urlTest` docs.
   */
  async urlTest(
    servers: ParsedServer[],
    options?: UrlTestOptions
  ): Promise<UrlTestResult[]> {
    return urlTest(servers, options)
  },

  /** Subscribe to connection-state changes; returns an unsubscribe function. */
  onState(listener: StateListener): () => void {
    return addStateListener(listener)
  },

  /**
   * Start the olcrtc WebRTC side-channel client (the "Russia bypass" path).
   * Start this BEFORE `connect()`, then pass `getOlcrtcSocksPort()` into
   * `connect(server, { olcrtc: { socksPort } })` so xray dials the server
   * through olcrtc.
   *
   * ⚠️ Platform difference: on Android this blocks until the local SOCKS5
   * listener is actually ready (rejects on failure). On iOS olcrtc runs inside
   * the Network Extension, which doesn't exist until `connect()` — so here it
   * only *records* the config and resolves immediately; olcrtc actually starts
   * (in the background) during the next connect. Don't treat an iOS resolve as
   * "the side-channel is up".
   */
  async startOlcrtc(config: OlcrtcClientConfig): Promise<void> {
    armedOlcrtc = config
    return withLock(async () => {
      try {
        await NitroXrayCore.startOlcrtc(JSON.stringify(config))
      } catch (e) {
        // Android maps -1/-2/-3 to OLCRTC_* codes; parse into a typed error so
        // callers can tell "retry" (NOT_READY/START_FAILED) from "fatal"
        // (INVALID_CONFIG). See XrayError.retryable.
        throw toXrayError(e, 'OLCRTC_START_FAILED')
      }
    })
  },

  /** Stop the olcrtc client and release its SOCKS5 listener. */
  async stopOlcrtc(): Promise<void> {
    armedOlcrtc = null
    return withLock(() => NitroXrayCore.stopOlcrtc())
  },

  /**
   * Connect using olcrtc as the tunnel WITHOUT a VLESS/proxy server: TUN →
   * olcrtc's local SOCKS5 → your olcrtc server → internet. Requires olcrtc to
   * be running already (call {@link startOlcrtc} first). xray is used only as
   * the TUN↔SOCKS plumbing; no subscription server is involved.
   */
  async connectOlcrtcOnly(
    options?: Omit<OlcrtcTunnelOptions, 'socksPort' | 'socksHost'> & {
      /**
       * Name to show in the Android notification via `{connection}`.
       *
       * There is no server tag in this mode, so without a label the
       * notification has nothing to name and stays generic.
       */
      label?: string
    }
  ): Promise<void> {
    return withLock(async () => {
      const socksPort = NitroXrayCore.getOlcrtcSocksPort()
      if (socksPort <= 0) {
        throw new Error('olcrtc is not running — call startOlcrtc() first')
      }
      ensureSessionStateHook()
      if (!NitroXrayCore.isVpnConnected()) resetTrafficSessions()
      const config = buildOlcrtcTunnelConfig({ socksPort, ...options })
      persistConnectionInfo({
        mode: 'olcrtc-only',
        olcrtc: olcrtcMeta(),
        label: options?.label,
      })
      try {
        await NitroXrayCore.startXray(JSON.stringify(config))
      } catch (e) {
        throw toXrayError(e, 'ENGINE_START_FAILED')
      }
    })
  },

  /**
   * Local SOCKS5 port the running olcrtc client listens on, or 0 if not
   * running. Feed into `connect(server, { olcrtc: { socksPort } })`.
   */
  getOlcrtcSocksPort(): number {
    return NitroXrayCore.getOlcrtcSocksPort()
  },

  /** Whether the olcrtc client is currently running. */
  isOlcrtcRunning(): boolean {
    return NitroXrayCore.isOlcrtcRunning()
  },

  /**
   * Configure the persistent foreground VPN notification (Android): title,
   * body, Disconnect button label, kill-switch text, channel name. All fields
   * optional — set only what you translate; unset keeps the English default.
   * Call before connecting, and again to switch language at runtime. iOS: no-op.
   */
  setNotificationConfig(config: NotificationConfig): void {
    NitroXrayCore.setNotificationConfig(config)
  },

  /**
   * Set the VPN display name shown in iOS Settings → VPN (branding). Persisted;
   * applied on the next connect (and refreshed immediately if a profile exists).
   * Android: no-op — the system shows the app label. Default "Xray VPN".
   */
  setVpnName(name: string): void {
    NitroXrayCore.setVpnName(name)
  },

  /** Ensure the app has VPN permission, requesting it if needed. */
  async ensurePermission(): Promise<void> {
    const has = await NitroXrayCore.hasVpnPermission()
    if (!has) {
      try {
        await NitroXrayCore.requestVpnPermission()
      } catch (e) {
        throw toXrayError(e, 'PERMISSION_DENIED')
      }
    }
  },

  /**
   * Request the POST_NOTIFICATIONS permission (Android 13+). Required for the
   * foreground VPN notification to be visible — without it the service still
   * runs but its notification is suppressed. Resolves to whether it's granted.
   * No-op-ish on older Android / iOS (resolves true).
   */
  async requestNotificationPermission(): Promise<boolean> {
    return NitroXrayCore.requestNotificationPermission()
  },
}
