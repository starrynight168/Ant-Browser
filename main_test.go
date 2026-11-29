package main

import "testing"

func TestResolveBuildVersionPrefersLinkerVersion(t *testing.T) {
	oldVersion := appVersion
	oldConfig := wailsConfigJSON
	t.Cleanup(func() {
		appVersion = oldVersion
		wailsConfigJSON = oldConfig
	})

	appVersion = "1.9.8"
	wailsConfigJSON = []byte(`{"info":{"productVersion":"1.9.7"}}`)
	if got := resolveBuildVersion(); got != "1.9.8" {
		t.Fatalf("resolveBuildVersion() = %q, want linker version 1.9.8", got)
	}
}
