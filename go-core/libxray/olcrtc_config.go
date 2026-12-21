package main

// olcrtcConfig is the JSON payload StartOlcrtc accepts. It maps directly onto
// olcrtc's mobile.Start arguments plus a few optional setters. The JS layer
// builds this from an olcrtc client URI / subscription entry.
type olcrtcConfig struct {
	// Carrier name: "telemost", "wbstream", "jitsi", ...
	Carrier string `json:"carrier"`
	// Carrier-specific room ID.
	RoomID string `json:"roomId"`
	// Client identifier; must match the server's -client-id.
	ClientID string `json:"clientId"`
	// 64-char hex encryption key.
	KeyHex string `json:"keyHex"`
	// Local SOCKS5 port to listen on. Default 10808.
	SocksPort int `json:"socksPort"`
	// Optional SOCKS5 auth (empty = no auth).
	SocksUser string `json:"socksUser"`
	SocksPass string `json:"socksPass"`
	// Optional bind host for the SOCKS listener. Default 127.0.0.1.
	SocksHost string `json:"socksHost"`
	// Optional DNS server for the tunnel (e.g. "8.8.8.8:53").
	DNSServer string `json:"dnsServer"`
	// Optional transport override: "vp8channel" (default) or "datachannel".
	Transport string `json:"transport"`
	// How long to wait for the SOCKS listener to become ready. Default 15000ms.
	ReadyTimeoutMs int `json:"readyTimeoutMs"`
	// vp8channel throughput tuning. Bigger batch = higher speed (capped at 64
	// by the engine); lower fps = less CPU. 0 keeps the engine default.
	Vp8Fps       int `json:"vp8Fps"`
	Vp8BatchSize int `json:"vp8BatchSize"`
	// Emit olcrtc's verbose internal logs (pion/ICE/KCP) to Android logcat under
	// tag "XrayGo" — use to diagnose relay vs direct paths and packet loss.
	Debug bool `json:"debug"`
	// How many times to (re)try bringing up the WebRTC link before giving up.
	// The carrier's TURN/ICE negotiation is flaky and often needs a second try,
	// so this smooths over "didn't connect the first time". Default 3.
	Retries int `json:"retries"`
}
