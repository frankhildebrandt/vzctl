package main

import (
	"context"
	"errors"
	"net"
	"testing"
	"testing/synctest"
	"time"
)

func TestConnectProbeDNSFailTCPOkBoth(t *testing.T) {
	io := connectProbeIO{
		lookup: func(context.Context, string) ([]net.IP, error) {
			return nil, &net.DNSError{Err: "no such host", Name: "main-node.core.neti.vz.test", IsNotFound: true}
		},
		dial: func(_ context.Context, _, address string) (net.Conn, error) {
			if address != "10.90.0.2:4222" {
				t.Fatalf("dialed %s", address)
			}
			return discardConn{}, nil
		},
	}
	result := runConnectProbe(context.Background(), networkProbeParams{
		Target:    "main-node.core.neti.vz.test:4222",
		Via:       "both",
		ConnectIP: "10.90.0.2",
	}, io)
	if result.DNS == nil || result.DNS.OK || result.DNS.ErrorStage != "dns" {
		t.Fatalf("dns leg = %#v", result.DNS)
	}
	if result.IP == nil || !result.IP.OK || result.IP.ChosenIP != "10.90.0.2" {
		t.Fatalf("ip leg = %#v", result.IP)
	}
	if result.ErrorStage != "dns" || result.ChosenIP != "10.90.0.2" {
		t.Fatalf("summary = %#v", result)
	}
}

func TestConnectProbeDNSTimeoutKeepsDirectIPResult(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		timeout := int64(100)
		start := time.Now()
		result := runConnectProbe(t.Context(), networkProbeParams{
			Target: "web.lan.lab.vz.test:80", Via: "both", ConnectIP: "10.80.0.10", TimeoutMS: &timeout,
		}, connectProbeIO{
			lookup: func(ctx context.Context, _ string) ([]net.IP, error) {
				<-ctx.Done()
				return nil, ctx.Err()
			},
			dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
				if err := ctx.Err(); err != nil {
					return nil, err
				}
				return discardConn{}, nil
			},
		})
		if result.DNS == nil || result.DNS.OK || result.DNS.ErrorStage != "timeout" {
			t.Fatalf("dns leg = %#v", result.DNS)
		}
		if result.IP == nil || !result.IP.OK || result.ChosenIP != "10.80.0.10" || result.ErrorStage != "timeout" {
			t.Fatalf("direct IP leg = %#v, summary = %#v", result.IP, result)
		}
		if elapsed := time.Since(start); elapsed != 100*time.Millisecond {
			t.Fatalf("probe took %s, expected one shared timeout", elapsed)
		}
	})
}

func TestConnectProbeParentCancelsBothLegs(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		start := time.Now()
		time.AfterFunc(5*time.Millisecond, cancel)
		waitForCancel := func(ctx context.Context) error {
			if ctx.Err() != nil {
				t.Error("both probes must start before cancellation")
			}
			<-ctx.Done()
			return ctx.Err()
		}
		result := runConnectProbe(ctx, networkProbeParams{
			Target: "web.lan.lab.vz.test:80", Via: "both", ConnectIP: "10.80.0.10",
		}, connectProbeIO{
			lookup: func(ctx context.Context, _ string) ([]net.IP, error) {
				return nil, waitForCancel(ctx)
			},
			dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return nil, waitForCancel(ctx)
			},
		})
		for _, leg := range []*probeLeg{result.DNS, result.IP} {
			if leg == nil || leg.OK || leg.ErrorStage != "timeout" {
				t.Fatalf("canceled leg = %#v", leg)
			}
		}
		if elapsed := time.Since(start); elapsed != 5*time.Millisecond {
			t.Fatalf("probe took %s after parent cancellation", elapsed)
		}
	})
}

func TestConnectProbeBothWithoutConnectIPStillReportsDNS(t *testing.T) {
	result := runConnectProbe(t.Context(), networkProbeParams{
		Target: "web.lan.lab.vz.test:80", Via: "both",
	}, connectProbeIO{
		lookup: func(context.Context, string) ([]net.IP, error) {
			return []net.IP{net.ParseIP("10.80.0.10")}, nil
		},
		dial: func(context.Context, string, string) (net.Conn, error) {
			return discardConn{}, nil
		},
	})
	if result.IP == nil || result.IP.OK || result.IP.ErrorStage != "dns" {
		t.Fatalf("ip without connect_ip = %#v", result.IP)
	}
	if result.DNS == nil || !result.DNS.OK || result.ChosenIP != "10.80.0.10" {
		t.Fatalf("dns leg = %#v, summary = %#v", result.DNS, result)
	}
}

func TestConnectProbeTCPTimeout(t *testing.T) {
	io := connectProbeIO{
		lookup: func(context.Context, string) ([]net.IP, error) {
			return []net.IP{net.ParseIP("10.90.0.2")}, nil
		},
		dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
			<-ctx.Done()
			return nil, ctx.Err()
		},
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	result := runConnectProbe(ctx, networkProbeParams{
		Target: "10.90.0.2:4222",
		Via:    "ip",
	}, io)
	if result.IP == nil || result.IP.OK || result.IP.ErrorStage != "timeout" {
		t.Fatalf("timeout leg = %#v", result.IP)
	}
}

func TestConnectProbeTCPOkViaDNS(t *testing.T) {
	io := connectProbeIO{
		lookup: func(context.Context, string) ([]net.IP, error) {
			return []net.IP{net.ParseIP("10.90.0.2")}, nil
		},
		dial: func(_ context.Context, _, address string) (net.Conn, error) {
			if address != "10.90.0.2:4222" {
				t.Fatalf("dialed %s", address)
			}
			return discardConn{}, nil
		},
	}
	result := runConnectProbe(context.Background(), networkProbeParams{
		Target: "main-node.core.neti.vz.test:4222",
		Via:    "dns",
	}, io)
	if result.DNS == nil || !result.DNS.OK || result.ChosenIP != "10.90.0.2" {
		t.Fatalf("dns ok result = %#v", result)
	}
}

func TestConnectProbeRejectsURLAndTargetTogether(t *testing.T) {
	_, _, _, _, err := validateConnectProbeParams(networkProbeParams{
		URL:    "https://example.test/",
		Target: "10.90.0.2:4222",
	})
	if err == nil {
		t.Fatal("expected validation error")
	}
}

func TestConnectProbeIPRequiresConnectIPForHostname(t *testing.T) {
	result := runConnectProbe(context.Background(), networkProbeParams{
		Target: "main-node.core.neti.vz.test:4222",
		Via:    "ip",
	}, connectProbeIO{
		dial: func(context.Context, string, string) (net.Conn, error) {
			t.Fatal("must not dial")
			return nil, errors.New("unused")
		},
	})
	if result.IP == nil || result.IP.OK || result.IP.ErrorStage != "dns" {
		t.Fatalf("ip without connect_ip = %#v", result.IP)
	}
}

type discardConn struct{ net.Conn }

func (discardConn) Close() error { return nil }

func (discardConn) Read([]byte) (int, error)         { return 0, errors.New("unused") }
func (discardConn) Write([]byte) (int, error)        { return 0, errors.New("unused") }
func (discardConn) LocalAddr() net.Addr              { return nil }
func (discardConn) RemoteAddr() net.Addr             { return nil }
func (discardConn) SetDeadline(time.Time) error      { return nil }
func (discardConn) SetReadDeadline(time.Time) error  { return nil }
func (discardConn) SetWriteDeadline(time.Time) error { return nil }
