package main

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/netip"
	"net/url"
	"sync"
	"sync/atomic"
	"time"

	clcore "github.com/crossloom/crossloom/core"
	"github.com/crossloom/crossloom/pkg/crossloom"
	"github.com/crossloom/crossloom/proto/handshake"
	"github.com/crossloom/crossloom/proto/record"
	"github.com/crossloom/crossloom/transport/webrtc"
	"github.com/xtls/xray-core/common"
	"github.com/xtls/xray-core/common/buf"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/net/cnc"
	"github.com/xtls/xray-core/common/serial"
	"github.com/xtls/xray-core/common/session"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/features/outbound"
	"github.com/xtls/xray-core/features/policy"
	"github.com/xtls/xray-core/features/stats"
	xjson "github.com/xtls/xray-core/infra/conf/json"
	"github.com/xtls/xray-core/transport"
)

const crossloomTag = "crossloom"

type crossloomProfile struct {
	RoomURL   string
	ClientKey string
	ServerKey string
	ProbeURL  string
}

// installCrossloom registers an outbound on this Xray instance only. Its pool
// is owned by Xray's outbound manager and closes with the instance.
func installCrossloom(server *core.Instance, config []byte) error {
	var envelope struct {
		Crossloom json.RawMessage
	}
	reader := &xjson.Reader{Reader: bytes.NewReader(config)}
	if err := json.NewDecoder(reader).Decode(&envelope); err != nil {
		return err
	}
	if len(envelope.Crossloom) == 0 {
		return nil
	}
	var profile crossloomProfile
	if err := json.Unmarshal(envelope.Crossloom, &profile); err != nil {
		return errors.New("invalid Crossloom profile")
	}
	room, err := url.Parse(profile.RoomURL)
	if err != nil || room.Scheme != "https" || room.Hostname() == "" || room.User != nil {
		return errors.New("Crossloom requires an HTTPS room URL")
	}
	if profile.ProbeURL == "" {
		profile.ProbeURL = defaultCrossloomProbe
	}
	probe, err := url.Parse(profile.ProbeURL)
	if err != nil || probe.Scheme != "https" || probe.Hostname() == "" || probe.User != nil {
		return errors.New("Crossloom requires an HTTPS probe URL without credentials")
	}
	privateBytes, err := decodeCrossloomKey(profile.ClientKey)
	if err != nil {
		return err
	}
	defer clear(privateBytes)
	clientKey, err := ecdh.X25519().NewPrivateKey(privateBytes)
	if err != nil {
		return err
	}
	publicBytes, err := decodeCrossloomKey(profile.ServerKey)
	if err != nil {
		return err
	}
	serverKey, err := ecdh.X25519().NewPublicKey(publicBytes)
	if err != nil {
		return err
	}

	client, err := (webrtc.Transport{}).NewClient(crossloom.Config{
		Settings: map[string]any{
			"mode": "sfu", "provider": "jitsi", "room_url": profile.RoomURL,
			"carrier": "datachannel", "datagrams": true,
		},
	})
	if err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(context.Background())
	attempt := diagnosticCurrentAttempt()
	carrier := crossloomCarrier{Client: client, attempt: attempt}
	pool, err := clcore.NewPool(ctx, []crossloom.Client{carrier}, clcore.ClientAuth{
		AuthConfig: clcore.AuthConfig{
			Profile: handshake.Hybrid, Static: clientKey, MaxRecord: record.DefaultBodySize,
			Features: clcore.FeatureDatagram | clcore.FeaturePadding,
		},
		ServerKey: serverKey,
	}, 1, "failover")
	if err != nil {
		cancel()
		_ = client.Close()
		return err
	}

	handler := &crossloomOutbound{
		client: client, pool: pool, ctx: ctx, cancel: cancel,
		server: server, probeURL: profile.ProbeURL, attempt: attempt,
	}
	system := server.GetFeature(policy.ManagerType()).(policy.Manager).ForSystem()
	counters := server.GetFeature(stats.ManagerType()).(stats.Manager)
	if system.Stats.OutboundUplink {
		handler.uplink, _ = counters.GetOrRegisterCounter("outbound>>>" + crossloomTag + ">>>traffic>>>uplink")
	}
	if system.Stats.OutboundDownlink {
		handler.downlink, _ = counters.GetOrRegisterCounter("outbound>>>" + crossloomTag + ">>>traffic>>>downlink")
	}

	manager := server.GetFeature(outbound.ManagerType()).(outbound.Manager)
	if err := manager.AddHandler(context.Background(), handler); err != nil {
		_ = handler.Close()
		return err
	}
	activeCrossloom.Store(handler)
	return nil
}

func decodeCrossloomKey(value string) ([]byte, error) {
	for _, enc := range []*base64.Encoding{base64.RawURLEncoding.Strict(), base64.StdEncoding.Strict()} {
		decoded, err := enc.DecodeString(value)
		if err == nil && len(decoded) == 32 {
			return decoded, nil
		}
		clear(decoded)
	}
	return nil, errors.New("Crossloom requires base64 X25519 keys")
}

type crossloomOutbound struct {
	client           crossloom.Client
	pool             *clcore.Pool
	uplink, downlink stats.Counter
	ctx              context.Context
	cancel           context.CancelFunc
	server           *core.Instance
	probeURL         string
	attempt          uint64
	readiness        atomic.Uint32
}

func (*crossloomOutbound) Tag() string                          { return crossloomTag }
func (*crossloomOutbound) SenderSettings() *serial.TypedMessage { return nil }
func (*crossloomOutbound) ProxySettings() *serial.TypedMessage  { return nil }
func (h *crossloomOutbound) Start() error {
	go h.verifyTraffic()
	return nil
}

func (h *crossloomOutbound) Close() error {
	activeCrossloom.CompareAndSwap(h, nil)
	h.cancel()
	return errors.Join(h.pool.Close(), h.client.Close())
}

func (h *crossloomOutbound) Dispatch(ctx context.Context, link *transport.Link) {
	defer common.Interrupt(link.Reader)
	defer common.Close(link.Writer)
	outbounds := session.OutboundsFromContext(ctx)
	if len(outbounds) == 0 {
		return
	}
	target := outbounds[len(outbounds)-1].Target
	if !target.IsValid() {
		return
	}
	dest := crossloomDestination(target)
	openCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	switch target.Network {
	case xnet.Network_TCP:
		tunnel, err := h.pool.OpenTCP(openCtx, dest)
		cancel()
		if err != nil {
			return
		}
		_ = clcore.RelayTCPMetered(ctx, newCrossloomStream(link), tunnel, h.count)
	case xnet.Network_UDP:
		tunnel, err := h.pool.OpenUDP(openCtx, dest)
		cancel()
		if err != nil {
			return
		}
		packets := &crossloomPackets{link: link}
		defer func() { buf.ReleaseMulti(packets.pending) }()
		_ = clcore.RelayUDP(ctx, packets, tunnel, clcore.UDPConfig{Default: dest, Meter: h.count})
	}
}

func (h *crossloomOutbound) count(n int, towardTunnel bool) {
	counter := h.downlink
	if towardTunnel {
		counter = h.uplink
	}
	if counter != nil {
		counter.Add(int64(n))
	}
}

func crossloomDestination(dest xnet.Destination) crossloom.Address {
	address := crossloom.Address{Port: uint16(dest.Port)}
	if dest.Address.Family().IsDomain() {
		address.Domain = dest.Address.Domain()
	} else {
		ip, _ := netip.AddrFromSlice(dest.Address.IP())
		address.IP = ip.Unmap()
	}
	return address
}

type crossloomStream struct {
	net.Conn
	closeWrite func() error
}

func newCrossloomStream(link *transport.Link) *crossloomStream {
	options := []cnc.ConnectionOption{
		cnc.ConnectionOutputMulti(link.Reader), cnc.ConnectionInputMulti(link.Writer),
	}
	closeWrite := func() error { return common.Close(link.Writer) }
	// Xray's TUN hands the dispatcher a gVisor TCP stream. Its buffer
	// wrappers do not implement close or half-close on the underlying socket.
	if writer, ok := link.Writer.(*buf.SequentialWriter); ok {
		if conn, ok := writer.Writer.(interface {
			io.Closer
			CloseWrite() error
		}); ok {
			options = append(options, cnc.ConnectionOnClose(conn))
			closeWrite = conn.CloseWrite
		}
	}
	return &crossloomStream{Conn: cnc.NewConnection(options...), closeWrite: closeWrite}
}

func (c *crossloomStream) CloseWrite() error { return c.closeWrite() }

type crossloomPackets struct {
	link    *transport.Link
	pending buf.MultiBuffer
	readErr error
	once    sync.Once
}

func (p *crossloomPackets) ReadPacket(data []byte) (int, crossloom.Address, error) {
	for p.pending.IsEmpty() {
		if p.readErr != nil {
			return 0, crossloom.Address{}, p.readErr
		}
		p.pending, p.readErr = p.link.Reader.ReadMultiBuffer()
	}
	var packet *buf.Buffer
	p.pending, packet = buf.SplitFirst(p.pending)
	defer packet.Release()
	var dest crossloom.Address
	if packet.UDP != nil && packet.UDP.IsValid() {
		dest = crossloomDestination(*packet.UDP)
	}
	if int(packet.Len()) > len(data) {
		return 0, dest, io.ErrShortBuffer
	}
	return copy(data, packet.Bytes()), dest, nil
}

func (p *crossloomPackets) WritePacket(data []byte, source crossloom.Address) (int, error) {
	pkt := buf.FromBytes(append([]byte(nil), data...))
	if source.IP.IsValid() {
		dest := xnet.UDPDestination(xnet.IPAddress(source.IP.AsSlice()), xnet.Port(source.Port))
		pkt.UDP = &dest
	} else if source.Domain != "" {
		dest := xnet.UDPDestination(xnet.DomainAddress(source.Domain), xnet.Port(source.Port))
		pkt.UDP = &dest
	}
	if err := p.link.Writer.WriteMultiBuffer(buf.MultiBuffer{pkt}); err != nil {
		return 0, err
	}
	return len(data), nil
}

func (p *crossloomPackets) Close() error {
	p.once.Do(func() {
		common.Interrupt(p.link.Reader)
		common.Interrupt(p.link.Writer)
		if writer, ok := p.link.Writer.(*buf.SequentialWriter); ok {
			_ = common.Close(writer.Writer)
		}
	})
	return nil
}
