//go:build android || ios

package main

import (
	"net"
	"sync"

	"github.com/myorg/nitro-xray-bridge/ktalkcore/mobile"
)

const ktalkStopTimeoutMs = 3000

// Only the ktalk carrier uses OLC2. The existing carriers keep their legacy
// core and wire format so cached rooms and relay deployments remain usable.
var ktalk struct {
	sync.Mutex
	runtime *mobile.Runtime
	port    int
}

func startKtalk(cfg olcrtcConfig, attemptID uint64) int {
	runtime := mobile.New()
	mobile.SetLogWriter(olcrtcLogWriter{})
	runtime.SetDebug(cfg.Debug)
	runtime.SetUDP(false)
	runtime.SetDeviceID(cfg.ClientID)

	host := cfg.SocksHost
	if host == "" {
		host = "127.0.0.1"
	}
	if cfg.DNSServer == "" {
		// Avoid net.DefaultResolver: the legacy core replaces it globally with
		// its own DNS. For ktalk, use the device's active network by default.
		runtime.SetResolver(&net.Resolver{})
	} else if err := runtime.SetDNS(cfg.DNSServer); err != nil {
		diagnosticRecordAttempt("olcrtc", "go", "start_failed", attemptID)
		return -2
	}
	if (cfg.Transport != "" && cfg.Transport != "datachannel") ||
		runtime.SetProvider("ktalk") != nil ||
		runtime.SetTransport("datachannel") != nil ||
		runtime.SetRoom(cfg.RoomID) != nil ||
		runtime.SetKey(cfg.KeyHex) != nil ||
		runtime.SetSocksListenHost(host) != nil ||
		runtime.SetSocksPort(cfg.SocksPort) != nil ||
		runtime.SetSocksCredentials(cfg.SocksUser, cfg.SocksPass) != nil {
		diagnosticRecordAttempt("olcrtc", "go", "start_failed", attemptID)
		return -2
	}

	ktalk.Lock()
	if ktalk.runtime != nil {
		ktalk.Unlock()
		diagnosticRecordAttempt("olcrtc", "go", "start_failed", attemptID)
		return -2
	}
	ktalk.runtime = runtime
	ktalk.Unlock()

	retries := cfg.Retries
	if retries <= 0 {
		retries = 3
	}
	result := -2
	for attempt := 0; attempt < retries; attempt++ {
		ktalk.Lock()
		if ktalk.runtime != runtime {
			ktalk.Unlock()
			return -3
		}
		err := runtime.Start()
		ktalk.Unlock()
		if err != nil {
			result = -2
			diagnosticRecordAttempt("olcrtc", "go", "proxy_retry_failed", attemptID)
			continue
		}
		waitErr := runtime.WaitReady(cfg.ReadyTimeoutMs)
		ktalk.Lock()
		if ktalk.runtime != runtime {
			ktalk.Unlock()
			return -3
		}
		if waitErr == nil && runtime.IsRunning() {
			ktalk.port = cfg.SocksPort
			ktalk.Unlock()
			diagnosticRecordAttempt("olcrtc", "go", "proxy_ready", attemptID)
			return 0
		}
		_ = runtime.Stop(ktalkStopTimeoutMs)
		ktalk.Unlock()
		result = -3
		diagnosticRecordAttempt("olcrtc", "go", "proxy_retry_timeout", attemptID)
	}

	ktalk.Lock()
	if ktalk.runtime == runtime {
		ktalk.runtime = nil
	}
	ktalk.Unlock()
	if result == -3 {
		diagnosticRecordAttempt("olcrtc", "go", "proxy_timeout", attemptID)
	} else {
		diagnosticRecordAttempt("olcrtc", "go", "start_failed", attemptID)
	}
	return result
}

func stopKtalk() {
	ktalk.Lock()
	defer ktalk.Unlock()
	if ktalk.runtime != nil {
		_ = ktalk.runtime.Stop(ktalkStopTimeoutMs)
		ktalk.runtime = nil
		ktalk.port = 0
	}
}

func isKtalkRunning() bool {
	ktalk.Lock()
	defer ktalk.Unlock()
	return ktalk.runtime != nil && ktalk.runtime.IsRunning()
}

func ktalkSocksPort() int {
	ktalk.Lock()
	defer ktalk.Unlock()
	if ktalk.runtime == nil || !ktalk.runtime.IsRunning() {
		return 0
	}
	return ktalk.port
}
