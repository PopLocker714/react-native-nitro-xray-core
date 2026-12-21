/** A provisioned Crossloom profile for the Jitsi datachannel transport. */
export interface CrossloomProfile {
  roomUrl: string
  /** Base64 X25519 private key issued for this device. */
  clientKey: string
  /** Pinned base64 X25519 public key of the Crossloom server. */
  serverKey: string
  /** HTTPS endpoint returning a 2xx response. Defaults to Android's HTTPS connectivity probe. */
  probeUrl?: string
}

/** Route device TCP and UDP to Crossloom, including DNS queries. */
export function buildCrossloomTunnelConfig(profile: CrossloomProfile) {
  return {
    log: { loglevel: 'warning' },
    inbounds: [
      {
        tag: 'tun-in',
        protocol: 'tun',
        port: 0,
        settings: { name: 'tun0', mtu: 1500 },
      },
    ],
    outbounds: [{ protocol: 'blackhole', tag: 'block' }],
    dns: { servers: ['1.1.1.1', '8.8.8.8'] },
    routing: {
      rules: [{ type: 'field', inboundTag: ['tun-in'], outboundTag: 'crossloom' }],
    },
    stats: {},
    policy: { system: { statsOutboundUplink: true, statsOutboundDownlink: true } },
    crossloom: {
      roomUrl: profile.roomUrl,
      clientKey: profile.clientKey,
      serverKey: profile.serverKey,
      probeUrl: profile.probeUrl,
    },
  }
}
