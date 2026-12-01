package backend

import (
	"testing"
	"time"
)

func TestProxyIPHealthFreshness(t *testing.T) {
	now := time.Date(2026, 12, 2, 12, 0, 0, 0, time.UTC)
	for _, tc := range []struct {
		value string
		want  bool
	}{
		{now.Add(-time.Hour).Format(time.RFC3339), true},
		{now.Add(-13 * time.Hour).Format(time.RFC3339), false},
		{now.Add(2 * time.Minute).Format(time.RFC3339), false},
		{"invalid", false},
	} {
		if got := isProxyIPHealthFresh(tc.value, now); got != tc.want {
			t.Errorf("fresh(%q) = %v, want %v", tc.value, got, tc.want)
		}
	}
}

func TestProxyLocationCloudflareTrace(t *testing.T) {
	health := ProxyIPHealthResult{Ok: true, RawData: map[string]interface{}{"_parser": "cloudflare_trace", "loc": "KR"}}
	result := buildProxyLocationResolveResult("proxy-1", health, "ip_health", "")
	if !result.Ok || result.Timezone != "Asia/Seoul" || result.Lang != "ko-KR" {
		t.Fatalf("unexpected result: %+v", result)
	}
	health.RawData["loc"] = "XX"
	if resolveProxyLocationCountryCode(health) != "" {
		t.Fatal("unknown location should not resolve")
	}
}

func TestBuildProxyLocationResolveResultUsesRawCountryCode(t *testing.T) {
	health := ProxyIPHealthResult{
		ProxyId: "proxy-1",
		Ok:      true,
		Country: "Hong Kong SAR China",
		City:    "Hong Kong",
		RawData: map[string]interface{}{
			"countryCode": "HK",
		},
	}

	result := buildProxyLocationResolveResult("proxy-1", health, "ip_health", "2026-07-20T00:00:00Z")
	if !result.Ok {
		t.Fatalf("result.Ok = false, want true: %+v", result)
	}
	if result.Lang != "zh-HK" {
		t.Fatalf("result.Lang = %q, want %q", result.Lang, "zh-HK")
	}
	if result.Timezone != "Asia/Hong_Kong" {
		t.Fatalf("result.Timezone = %q, want %q", result.Timezone, "Asia/Hong_Kong")
	}
	if result.Error != "" {
		t.Fatalf("result.Error = %q, want empty", result.Error)
	}
}
