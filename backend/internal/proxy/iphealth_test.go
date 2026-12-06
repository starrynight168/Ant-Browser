package proxy

import (
	"ant-chrome/backend/internal/config"
	"context"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

func TestIPHealthRejectsInvalidIP(t *testing.T) {
	for _, body := range []string{`{}`, `{"ip":"invalid"}`} {
		client := &http.Client{Transport: ipHealthTestTransport(func(*http.Request) (*http.Response, error) {
			return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(body))}, nil
		})}
		_, err := fetchIPHealthTarget(context.Background(), client, IPHealthConfig{URL: DefaultIPHealthURL, Source: "ip_health", Parser: "json"})
		if err == nil || !strings.Contains(err.Error(), "有效出口 IP") {
			t.Fatalf("body %s: got error %v", body, err)
		}
	}
}

func TestFindCheckTargetMatchesType(t *testing.T) {
	targets := []config.ProxyCheckTarget{
		{ID: "speed", Type: "speed", URL: "https://speed.example"},
		{ID: "health", Type: "ip_health", URL: "https://health.example"},
	}
	if got := FindCheckTarget(targets, "speed", "ip_health"); got.ID != "health" {
		t.Fatalf("wrong target for health: %+v", got)
	}
	if got := FindCheckTarget(targets, "health", "speed"); got.ID != "speed" {
		t.Fatalf("wrong target for speed: %+v", got)
	}
}

type ipHealthTestTransport func(*http.Request) (*http.Response, error)

func (transport ipHealthTestTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	return transport(req)
}

func TestIPHealthConcurrentPreference(t *testing.T) {
	tests := []struct {
		name           string
		primaryDelay   time.Duration
		primaryFailure bool
		backupDelay    time.Duration
		preference     time.Duration
		want           string
	}{
		{"primary wins despite faster backup", 30 * time.Millisecond, false, 5 * time.Millisecond, 100 * time.Millisecond, "ip_health"},
		{"backup wins after preference", 250 * time.Millisecond, false, 5 * time.Millisecond, 40 * time.Millisecond, "ipwhois"},
		{"backup wins after primary failure", 5 * time.Millisecond, true, 20 * time.Millisecond, 100 * time.Millisecond, "ipwhois"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			client := &http.Client{Transport: ipHealthTestTransport(func(req *http.Request) (*http.Response, error) {
				delay := tc.backupDelay
				if req.URL.String() == DefaultIPHealthURL {
					delay = tc.primaryDelay
				}
				if req.URL.String() == ipHealthTraceURL {
					delay = 200 * time.Millisecond
				}
				select {
				case <-time.After(delay):
				case <-req.Context().Done():
					return nil, req.Context().Err()
				}
				if req.URL.String() == DefaultIPHealthURL && tc.primaryFailure {
					return nil, errors.New("unavailable")
				}
				body := `{"ip":"203.0.113.42"}`
				if req.URL.String() == ipHealthTraceURL {
					body = "ip=203.0.113.42\nloc=KR\n"
				}
				return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(body))}, nil
			})}
			ctx, cancel := context.WithTimeout(context.Background(), time.Second)
			defer cancel()
			result, err := fetchIPHealthConcurrent(ctx, client, IPHealthConfig{URL: DefaultIPHealthURL, Source: "ip_health", Parser: "json"}, tc.preference)
			if err != nil || result["_source"] != tc.want {
				t.Fatalf("result=%v error=%v, want source %s", result, err, tc.want)
			}
		})
	}
}

func TestIPHealthConcurrentCancelsOtherRequests(t *testing.T) {
	canceled := make(chan string, 2)
	started := make(chan struct{}, 3)
	ready := make(chan struct{})
	go func() {
		for i := 0; i < 3; i++ {
			<-started
		}
		close(ready)
	}()
	client := &http.Client{Transport: ipHealthTestTransport(func(req *http.Request) (*http.Response, error) {
		started <- struct{}{}
		if req.URL.String() == ipHealthIPWhoisURL {
			<-ready
			return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(`{"ip":"203.0.113.42"}`))}, nil
		}
		<-req.Context().Done()
		canceled <- req.URL.String()
		return nil, req.Context().Err()
	})}
	result, err := fetchIPHealthConcurrent(context.Background(), client, IPHealthConfig{URL: DefaultIPHealthURL, Source: "ip_health", Parser: "json"}, 30*time.Millisecond)
	if err != nil || result["_source"] != "ipwhois" {
		t.Fatalf("result=%v error=%v", result, err)
	}
	for i := 0; i < 2; i++ {
		select {
		case <-canceled:
		case <-time.After(time.Second):
			t.Fatal("request was not canceled")
		}
	}
}

func TestIPHealthConcurrentCloudflareFallback(t *testing.T) {
	client := &http.Client{Transport: ipHealthTestTransport(func(req *http.Request) (*http.Response, error) {
		body := `{}`
		if req.URL.String() == ipHealthTraceURL {
			body = "ip=203.0.113.42\nloc=KR\n"
		}
		return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(body))}, nil
	})}
	result, err := fetchIPHealthConcurrent(context.Background(), client, IPHealthConfig{URL: DefaultIPHealthURL, Source: "ip_health", Parser: "json"}, time.Second)
	if err != nil || result["_source"] != ipHealthTraceParser || result["_sourceName"] != "Cloudflare Trace" || result["loc"] != "KR" {
		t.Fatalf("result=%v error=%v", result, err)
	}
}

func TestIPHealthConcurrentTimeout(t *testing.T) {
	client := &http.Client{Transport: ipHealthTestTransport(func(req *http.Request) (*http.Response, error) {
		<-req.Context().Done()
		return nil, req.Context().Err()
	})}
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	start := time.Now()
	result, err := fetchIPHealthConcurrent(ctx, client, IPHealthConfig{URL: DefaultIPHealthURL, Source: "ip_health", Parser: "json"}, 10*time.Millisecond)
	if err == nil || !strings.Contains(err.Error(), "其他检测接口均失败") || result["error"] == nil {
		t.Fatalf("result=%v error=%v", result, err)
	}
	if time.Since(start) > 500*time.Millisecond {
		t.Fatal("overall deadline was not respected")
	}
}

func TestIPHealthConcurrentCustomTarget(t *testing.T) {
	client := &http.Client{Transport: ipHealthTestTransport(func(req *http.Request) (*http.Response, error) {
		if req.URL.String() != "https://custom.example/ip" {
			<-req.Context().Done()
			return nil, req.Context().Err()
		}
		return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(`{"ip":"203.0.113.42"}`))}, nil
	})}
	result, err := fetchIPHealthConcurrent(context.Background(), client, IPHealthConfig{URL: "https://custom.example/ip", Source: "custom", Parser: "json"}, time.Second)
	if err != nil || result["_source"] != "custom" {
		t.Fatalf("result=%v error=%v", result, err)
	}
}

func TestIPHealthChallengeResponse(t *testing.T) {
	for _, challenge := range []bool{true, false} {
		client := &http.Client{Transport: ipHealthTestTransport(func(*http.Request) (*http.Response, error) {
			header := make(http.Header)
			if challenge {
				header.Set("cf-mitigated", "challenge")
			}
			return &http.Response{StatusCode: 403, Header: header, Body: io.NopCloser(strings.NewReader(`<!DOCTYPE html><html><head><title>Just a moment...</title></head></html>`))}, nil
		})}
		result, err := fetchIPHealthTarget(context.Background(), client, IPHealthConfig{URL: DefaultIPHealthURL, Source: "ip_health", Parser: "json"})
		if !errors.Is(err, errIPHealthChallenge) || result["_statusCode"] != 403 || strings.Contains(err.Error(), "<html") {
			t.Fatalf("result=%v error=%v", result, err)
		}
	}
}
