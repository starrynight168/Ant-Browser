package proxy

import (
	"ant-chrome/backend/internal/config"
	"context"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
	"testing"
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

func TestIPHealthFallbackAfterPrimaryTimeout(t *testing.T) {
	var calls []string
	client := &http.Client{Transport: ipHealthTestTransport(func(req *http.Request) (*http.Response, error) {
		calls = append(calls, req.URL.String())
		if req.URL.String() == DefaultIPHealthURL {
			return nil, context.DeadlineExceeded
		}
		return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(`{"ip":"203.0.113.42","city":"Incheon"}`))}, nil
	})}
	result, err := fetchIPHealthWithFallback(context.Background(), client, IPHealthConfig{URL: DefaultIPHealthURL, Source: "ip_health", Parser: "json"}, true)
	if err != nil || result["_source"] != "ipwhois" || !slices.Equal(calls, []string{DefaultIPHealthURL, ipHealthIPWhoisURL}) {
		t.Fatalf("result=%v calls=%v error=%v", result, calls, err)
	}
}

func TestIPHealthCustomTargetFallsBackInOrder(t *testing.T) {
	var calls []string
	client := &http.Client{Transport: ipHealthTestTransport(func(req *http.Request) (*http.Response, error) {
		calls = append(calls, req.URL.String())
		if req.URL.String() == ipHealthIPWhoisURL {
			return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(`{"ip":"203.0.113.42"}`))}, nil
		}
		return &http.Response{StatusCode: 503, Header: make(http.Header), Body: io.NopCloser(strings.NewReader("unavailable"))}, nil
	})}
	result, err := fetchIPHealthWithFallback(context.Background(), client, IPHealthConfig{URL: "https://custom.example/ip", Source: "custom", Parser: "json"}, false)
	if err != nil || result["_source"] != "ipwhois" || !slices.Equal(calls, []string{"https://custom.example/ip", DefaultIPHealthURL, ipHealthIPWhoisURL}) {
		t.Fatalf("result=%v calls=%v error=%v", result, calls, err)
	}
}

func TestIPHealthChallengeFallback(t *testing.T) {
	const challenge = `<!DOCTYPE html><html><head><title>Just a moment...</title></head></html>`
	const trace = "ip=203.0.113.42\nloc=KR\n"
	const ipwhois = `{"success":true,"ip":"203.0.113.42","country":"South Korea","city":"Incheon"}`
	const limited = `{"success":false,"message":"Rate limit exceeded"}`
	primary := IPHealthConfig{URL: DefaultIPHealthURL, Source: "ip_health", Parser: "json"}

	for _, tc := range []struct {
		name        string
		isDefault   bool
		status      int
		challenge   bool
		primary     string
		ipwhois     string
		trace       string
		wantTargets []string
		wantSource  string
		wantName    string
		wantError   string
	}{
		{name: "header challenge prefers city", isDefault: true, status: 403, challenge: true, primary: challenge, ipwhois: ipwhois, wantTargets: []string{ipHealthIPWhoisURL}, wantSource: ipHealthIPWhoisSource, wantName: "IPWhois"},
		{name: "HTML challenge and IPWhois rate limit", isDefault: true, status: 403, primary: challenge, ipwhois: limited, trace: trace, wantTargets: []string{ipHealthIPWhoisURL, ipHealthTraceURL}, wantSource: ipHealthTraceParser, wantName: "Cloudflare Trace"},
		{name: "IPWhois omits its IP", isDefault: true, status: 403, primary: challenge, ipwhois: `{"success":true,"city":"Incheon"}`, trace: trace, wantTargets: []string{ipHealthIPWhoisURL, ipHealthTraceURL}, wantSource: ipHealthTraceParser, wantName: "Cloudflare Trace"},
		{name: "explicit IPPure challenge", status: 403, challenge: true, primary: challenge, ipwhois: ipwhois, wantTargets: []string{ipHealthIPWhoisURL}, wantSource: ipHealthIPWhoisSource, wantName: "IPWhois"},
		{name: "ordinary forbidden HTML", isDefault: true, status: 403, primary: "<html>Forbidden</html>", ipwhois: ipwhois, wantTargets: []string{ipHealthIPWhoisURL}, wantSource: ipHealthIPWhoisSource, wantName: "IPWhois"},
		{name: "both alternate queries fail", isDefault: true, status: 403, primary: challenge, ipwhois: limited, trace: "loc=KR", wantTargets: []string{ipHealthIPWhoisURL, ipHealthTraceURL}, wantError: "其他检测接口均失败"},
		{name: "default success", isDefault: true, status: 200, primary: `{"ip":"198.51.100.10","fraudScore":12}`, wantSource: "ip_health", wantName: "IPPure"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var fallbackTargets []string
			client := &http.Client{Transport: ipHealthTestTransport(func(req *http.Request) (*http.Response, error) {
				header := make(http.Header)
				switch req.URL.String() {
				case DefaultIPHealthURL:
					if tc.challenge {
						header.Set("cf-mitigated", "challenge")
					}
					return &http.Response{StatusCode: tc.status, Header: header, Body: io.NopCloser(strings.NewReader(tc.primary))}, nil
				case ipHealthIPWhoisURL:
					fallbackTargets = append(fallbackTargets, ipHealthIPWhoisURL)
					return &http.Response{StatusCode: 200, Header: header, Body: io.NopCloser(strings.NewReader(tc.ipwhois))}, nil
				case ipHealthTraceURL:
					fallbackTargets = append(fallbackTargets, ipHealthTraceURL)
					return &http.Response{StatusCode: 200, Header: header, Body: io.NopCloser(strings.NewReader(tc.trace))}, nil
				default:
					return nil, fmt.Errorf("unexpected target: %s", req.URL)
				}
			})}

			result, err := fetchIPHealthWithFallback(context.Background(), client, primary, tc.isDefault)
			if !slices.Equal(fallbackTargets, tc.wantTargets) {
				t.Fatalf("fallback order = %v, want %v", fallbackTargets, tc.wantTargets)
			}
			if tc.wantError != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantError) || strings.Contains(err.Error(), "<html") || result["_statusCode"] != 403 {
					t.Fatalf("error = %v, data = %v", err, result)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if tc.wantSource != "" {
				if result["_source"] != tc.wantSource || result["_sourceName"] != tc.wantName {
					t.Fatalf("unexpected fallback data: %v", result)
				}
				if _, exists := result["_fallbackFrom"]; exists {
					t.Fatalf("fallback metadata should not be shown: %v", result)
				}
				if tc.wantSource != "ip_health" && result["ip"] != "203.0.113.42" {
					t.Fatalf("unexpected fallback IP: %v", result)
				}
				if tc.wantSource == ipHealthIPWhoisSource && result["city"] != "Incheon" {
					t.Fatalf("IPWhois city is missing: %v", result)
				}
				if tc.wantSource == ipHealthTraceParser && result["loc"] != "KR" {
					t.Fatalf("Cloudflare country is missing: %v", result)
				}
				if _, hasRisk := result["fraudScore"]; hasRisk && tc.wantSource != "ip_health" {
					t.Fatalf("fallback unexpectedly reported a risk score: %v", result)
				}
				if tc.wantSource == "ip_health" && (result["ip"] != "198.51.100.10" || result["fraudScore"] != float64(12)) {
					t.Fatalf("unexpected primary data: %v", result)
				}
			} else if result["ip"] != "198.51.100.10" || result["fraudScore"] != float64(12) {
				t.Fatalf("unexpected primary data: %v", result)
			}
		})
	}
}
