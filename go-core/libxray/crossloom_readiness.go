package main

import (
	"context"
	"errors"
	"net"
	"net/http"
	"sync/atomic"
	"time"

	"github.com/crossloom/crossloom/pkg/crossloom"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/session"
	"github.com/xtls/xray-core/core"
)

const (
	crossloomConnecting uint32 = iota
	crossloomReady
	crossloomFailed
)

const (
	crossloomStartupTimeout = 120 * time.Second
	crossloomProbeTimeout   = 8 * time.Second
	crossloomProbeInterval  = 2 * time.Second
	defaultCrossloomProbe   = "https://connectivitycheck.gstatic.com/generate_204"
)

var activeCrossloom atomic.Pointer[crossloomOutbound]

// The probe is dispatched to the same Xray outbound as TUN traffic. It
// cannot fall back to a direct network connection, even if routing changes.
func crossloomProbeClient(server *core.Instance) *http.Client {
	return &http.Client{
		Timeout: crossloomProbeTimeout,
		Transport: &http.Transport{
			DisableKeepAlives: true,
			DialContext: func(ctx context.Context, _, addr string) (net.Conn, error) {
				dest, err := xnet.ParseDestination("tcp:" + addr)
				if err != nil {
					return nil, err
				}
				return core.Dial(session.SetForcedOutboundTagToContext(ctx, crossloomTag), server, dest)
			},
		},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

func probeCrossloomTraffic(ctx context.Context, client *http.Client, probeURL string) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, probeURL, nil)
	if err != nil {
		return err
	}
	response, err := client.Do(req)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		return errors.New("Crossloom probe received an unsuccessful HTTP status")
	}
	return nil
}

func (h *crossloomOutbound) verifyTraffic() {
	ctx, cancel := context.WithTimeout(h.ctx, crossloomStartupTimeout)
	defer cancel()
	if _, err := h.pool.Acquire(ctx); err == nil {
		h.record("session_accepted")
		client := crossloomProbeClient(h.server)
		for ctx.Err() == nil {
			if err := probeCrossloomTraffic(ctx, client, h.probeURL); err == nil {
				if h.ctx.Err() == nil {
					h.record("proxy_ready")
					h.readiness.Store(crossloomReady)
				}
				return
			}
			h.record("proxy_retry_failed")
			timer := time.NewTimer(crossloomProbeInterval)
			select {
			case <-ctx.Done():
				timer.Stop()
			case <-timer.C:
			}
		}
	}
	if h.ctx.Err() == nil {
		h.cancel()
		h.record("proxy_timeout")
		h.readiness.Store(crossloomFailed)
	}
}

func (h *crossloomOutbound) record(code string) {
	diagnosticRecordAttempt("crossloom", "go", code, h.attempt)
}

type crossloomCarrier struct {
	crossloom.Client
	attempt uint64
}

func (c crossloomCarrier) Dial(ctx context.Context) (crossloom.Link, error) {
	diagnosticRecordAttempt("crossloom", "go", "carrier_connecting", c.attempt)
	link, err := c.Client.Dial(ctx)
	switch {
	case err == nil:
		diagnosticRecordAttempt("crossloom", "go", "link_connected", c.attempt)
	case errors.Is(ctx.Err(), context.DeadlineExceeded), errors.Is(err, context.DeadlineExceeded):
		diagnosticRecordAttempt("crossloom", "go", "carrier_timeout", c.attempt)
	case ctx.Err() == nil && !errors.Is(err, context.Canceled):
		diagnosticRecordAttempt("crossloom", "go", "carrier_failed", c.attempt)
	}
	return link, err
}

func crossloomStats() (uplink, downlink int64, readiness string) {
	h := activeCrossloom.Load()
	if h == nil {
		return 0, 0, ""
	}
	if h.uplink != nil {
		uplink = h.uplink.Value()
	}
	if h.downlink != nil {
		downlink = h.downlink.Value()
	}
	switch h.readiness.Load() {
	case crossloomReady:
		readiness = "ready"
	case crossloomFailed:
		readiness = "failed"
	default:
		readiness = "connecting"
	}
	return
}
