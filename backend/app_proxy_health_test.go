package backend

import (
	"testing"

	"ant-chrome/backend/internal/config"
)

func TestSaveProxyCheckSettingsClearsSelectedTargets(t *testing.T) {
	app := newVirtualGroupHealthTestApp(t)
	t.Cleanup(func() {
		if app.speedScheduler != nil {
			app.speedScheduler.Stop()
		}
	})
	settings := app.GetProxyCheckSettings()
	settings.SpeedTargetID = "custom-speed"
	settings.IPHealthTargetID = "ipwhois"
	settings.Targets = []ProxyCheckTarget{
		{ID: "custom-speed", Type: "speed", URL: "https://example.com/speed"},
		{ID: "ipwhois", Type: "ip_health", URL: "https://example.com/ip"},
	}
	app.config.ProxyCheck = settings
	settings.Targets = []ProxyCheckTarget{}
	if err := app.SaveProxyCheckSettings(settings); err != nil {
		t.Fatal(err)
	}
	reloaded, err := config.Load(app.resolveAppPath("config.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	for _, saved := range []ProxyCheckSettings{app.GetProxyCheckSettings(), reloaded.ProxyCheck} {
		if saved.SpeedTargetID != "" || saved.IPHealthTargetID != "" || len(saved.Targets) != 0 {
			t.Fatalf("custom targets were retained: %+v", saved)
		}
	}
	if app.proxySpeedTestConfig().TargetID != "" || app.proxyIPHealthConfig().URL != "" {
		t.Fatal("built-in detection was not restored")
	}
}

func TestProxySpeedBatchConcurrencyClamp(t *testing.T) {
	app := NewApp("")
	cases := []struct {
		name      string
		requested int
		total     int
		want      int
	}{
		{"frontend default 20 runs at 20", 20, 100, 20},
		{"zero falls back to default 5", 0, 100, 5},
		{"oversized request clamps to 20", 100, 100, 20},
		{"never exceeds total", 20, 3, 3},
		{"empty total", 20, 0, 0},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := app.proxySpeedBatchConcurrency(tc.requested, tc.total); got != tc.want {
				t.Fatalf("proxySpeedBatchConcurrency(%d, %d) = %d, want %d", tc.requested, tc.total, got, tc.want)
			}
		})
	}
}
