//go:build android
// +build android

package main

import "C"

import (
	"encoding/json"
	"fmt"

	"github.com/openlibrecommunity/olcrtc/mobile"
)

const defaultOlcrtcSocksPort = 10808

// olcrtcSocksPort holds the port the running olcrtc SOCKS5 listener is bound
// to, so GetOlcrtcSocksPort can report it back to the JS layer for building the
// xray dialerProxy config. Zero when olcrtc is not running.
var olcrtcSocksPort int

// StartOlcrtc launches the olcRTC WebRTC-side-channel client and blocks until
// its local SOCKS5 listener is ready (or the ready timeout elapses). On success
// the SOCKS port is recorded for GetOlcrtcSocksPort.
//
// Return codes: 0 ok, -1 config parse error, -2 start error, -3 not ready.
//
// NOTE: this runs a SOCKS-only olcrtc instance (no TUN). The xray instance owns
// the TUN; xray dials its server outbound through this SOCKS listener via
// streamSettings.sockopt.dialerProxy.
//
//export StartOlcrtc
func StartOlcrtc(configStr *C.char) C.int {
	attemptID := diagnosticCurrentAttempt()
	var cfg olcrtcConfig
	if err := json.Unmarshal([]byte(C.GoString(configStr)), &cfg); err != nil {
		diagnosticRecordAttempt("olcrtc", "go", "parse_failed", attemptID)
		return -1
	}

	if cfg.SocksPort <= 0 {
		cfg.SocksPort = defaultOlcrtcSocksPort
	}
	if cfg.ReadyTimeoutMs <= 0 {
		cfg.ReadyTimeoutMs = 15000
	}

	// A previous instance may still be alive (stale session after a reload or a
	// double toggle); mobile.Start would return "already running". Stop it so a
	// fresh start always succeeds.
	stopKtalk()
	if cfg.Carrier == "ktalk" {
		if mobile.IsRunning() {
			mobile.Stop()
		}
		return C.int(startKtalk(cfg, attemptID))
	}

	if mobile.IsRunning() {
		logInfo("olcrtc: stopping stale instance before restart")
		mobile.Stop()
	}

	// Route olcrtc's internal logs to logcat, and go verbose when requested.
	mobile.SetLogWriter(olcrtcLogWriter{})
	mobile.SetDebug(cfg.Debug)

	// Register built-in carriers/links/transports before starting.
	mobile.SetProviders()

	if cfg.SocksHost != "" {
		mobile.SetSocksListenHost(cfg.SocksHost)
	}
	if cfg.DNSServer != "" {
		mobile.SetDNS(cfg.DNSServer)
	}
	// vp8channel throughput tuning (no-op for other transports).
	if cfg.Vp8Fps > 0 || cfg.Vp8BatchSize > 0 {
		mobile.SetVP8Options(cfg.Vp8Fps, cfg.Vp8BatchSize)
	}

	retries := cfg.Retries
	if retries <= 0 {
		retries = 3
	}

	rc := olcrtcStartWithRetry(cfg, retries, attemptID)
	if rc == -2 {
		diagnosticRecordAttempt("olcrtc", "go", "start_failed", attemptID)
	}
	if rc == -3 {
		diagnosticRecordAttempt("olcrtc", "go", "proxy_timeout", attemptID)
	}
	if rc == 0 {
		olcrtcSocksPort = cfg.SocksPort
		diagnosticRecordAttempt("olcrtc", "go", "proxy_ready", attemptID)
		logInfo(fmt.Sprintf("olcrtc: SOCKS5 ready on port %d", cfg.SocksPort))
	}
	return rc
}

// olcrtcStartWithRetry attempts start+WaitReady up to `retries` times. The
// carrier's TURN/ICE handshake is flaky and often needs a retry; each failed
// attempt is torn down before the next. Returns 0 on success, -2 start error,
// -3 not ready within the timeout.
func olcrtcStartWithRetry(cfg olcrtcConfig, retries int, attemptID uint64) C.int {
	var rc C.int = -3
	for attempt := 1; attempt <= retries; attempt++ {
		if mobile.IsRunning() {
			mobile.Stop()
		}
		var err error
		if cfg.Transport != "" {
			err = mobile.StartWithTransport(
				cfg.Carrier, cfg.Transport, cfg.RoomID, cfg.ClientID, cfg.KeyHex,
				cfg.SocksPort, cfg.SocksUser, cfg.SocksPass,
			)
		} else {
			err = mobile.Start(
				cfg.Carrier, cfg.RoomID, cfg.ClientID, cfg.KeyHex,
				cfg.SocksPort, cfg.SocksUser, cfg.SocksPass,
			)
		}
		if err != nil {
			diagnosticRecordAttempt("olcrtc", "go", "proxy_retry_failed", attemptID)
			rc = -2
			continue
		}
		if err := mobile.WaitReady(cfg.ReadyTimeoutMs); err != nil {
			diagnosticRecordAttempt("olcrtc", "go", "proxy_retry_timeout", attemptID)
			mobile.Stop()
			rc = -3
			continue
		}
		return 0
	}
	return rc
}

// StopOlcrtc gracefully stops the olcRTC client. Idempotent.
//
//export StopOlcrtc
func StopOlcrtc() C.int {
	attemptID := diagnosticCurrentAttempt()
	stopKtalk()
	mobile.Stop()
	diagnosticRecordAttempt("olcrtc", "go", "stopped", attemptID)
	olcrtcSocksPort = 0
	logInfo("olcrtc: stopped")
	return 0
}

// GetOlcrtcSocksPort returns the local SOCKS5 port the running olcrtc client
// listens on, or 0 if it is not running. The JS layer feeds this into
// buildXrayConfig({ olcrtc: { socksPort } }).
//
//export GetOlcrtcSocksPort
func GetOlcrtcSocksPort() C.int {
	if port := ktalkSocksPort(); port != 0 {
		return C.int(port)
	}
	if !mobile.IsRunning() {
		return 0
	}
	return C.int(olcrtcSocksPort)
}

// IsOlcrtcRunning reports whether the olcrtc client is active (1) or not (0).
//
//export IsOlcrtcRunning
func IsOlcrtcRunning() C.int {
	if mobile.IsRunning() || isKtalkRunning() {
		return 1
	}
	return 0
}
