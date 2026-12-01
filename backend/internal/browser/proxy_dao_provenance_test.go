package browser

import (
	"path/filepath"
	"testing"

	"ant-chrome/backend/internal/database"
)

func TestProxySpeedResultProvenancePersistsAndInvalidates(t *testing.T) {
	db, err := database.NewDB(filepath.Join(t.TempDir(), "proxy.db"))
	if err != nil {
		t.Fatalf("NewDB returned error: %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if err := db.Migrate(); err != nil {
		t.Fatalf("Migrate returned error: %v", err)
	}

	dao := NewSQLiteProxyDAO(db.GetConn())
	if err := dao.Upsert(Proxy{ProxyId: "proxy-1", ProxyName: "proxy", ProxyConfig: "http://127.0.0.1:8080"}); err != nil {
		t.Fatalf("Upsert returned error: %v", err)
	}
	if err := dao.UpdateSpeedResultWithProvenance("proxy-1", true, 35, "2026-10-17T12:00:00Z", "native", "xray", "fingerprint"); err != nil {
		t.Fatalf("UpdateSpeedResultWithProvenance returned error: %v", err)
	}

	proxies, err := dao.List()
	if err != nil {
		t.Fatalf("List returned error: %v", err)
	}
	if len(proxies) != 1 || proxies[0].LastTestFingerprint != "fingerprint" || proxies[0].LastTestConnectorType != "xray" || proxies[0].LastTestEngine != "native" {
		t.Fatalf("persisted speed provenance = %#v", proxies)
	}

	if err := dao.InvalidateSpeedResult("proxy-1"); err != nil {
		t.Fatalf("InvalidateSpeedResult returned error: %v", err)
	}
	proxies, err = dao.List()
	if err != nil {
		t.Fatalf("List after invalidation returned error: %v", err)
	}
	if proxies[0].LastTestOk || proxies[0].LastLatencyMs != -1 || proxies[0].LastTestedAt != "" || proxies[0].LastTestFingerprint != "" {
		t.Fatalf("invalidated speed result was not cleared: %#v", proxies[0])
	}
}

func TestSQLiteProxyDAOReplaceAllReplacesTheWholeList(t *testing.T) {
	db, err := database.NewDB(filepath.Join(t.TempDir(), "replace-all.db"))
	if err != nil {
		t.Fatalf("NewDB returned error: %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if err := db.Migrate(); err != nil {
		t.Fatalf("Migrate returned error: %v", err)
	}

	dao := NewSQLiteProxyDAO(db.GetConn())
	if err := dao.Upsert(Proxy{ProxyId: "old", ProxyName: "Old", ProxyConfig: "http://old:8080"}); err != nil {
		t.Fatalf("Upsert returned error: %v", err)
	}
	if err := dao.ReplaceAll([]Proxy{{ProxyId: "new", ProxyName: "New", ProxyConfig: "http://new:8080"}}); err != nil {
		t.Fatalf("ReplaceAll returned error: %v", err)
	}
	proxies, err := dao.List()
	if err != nil {
		t.Fatalf("List returned error: %v", err)
	}
	if len(proxies) != 1 || proxies[0].ProxyId != "new" {
		t.Fatalf("proxies after ReplaceAll = %#v, want new only", proxies)
	}
}

func TestSQLiteProxyDAOReplaceAllKeepsSpeedResults(t *testing.T) {
	db, err := database.NewDB(filepath.Join(t.TempDir(), "replace-all-speed.db"))
	if err != nil {
		t.Fatalf("NewDB returned error: %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if err := db.Migrate(); err != nil {
		t.Fatalf("Migrate returned error: %v", err)
	}

	dao := NewSQLiteProxyDAO(db.GetConn())
	if err := dao.Upsert(Proxy{ProxyId: "keep", ProxyName: "Keep", ProxyConfig: "http://keep:8080"}); err != nil {
		t.Fatalf("Upsert returned error: %v", err)
	}
	if err := dao.UpdateSpeedResultWithProvenance("keep", true, 88, "2026-10-24T10:00:00Z", "xray", "", ""); err != nil {
		t.Fatalf("UpdateSpeedResultWithProvenance returned error: %v", err)
	}
	if err := dao.UpdateIPHealthResult("keep", `{"ok":true}`); err != nil {
		t.Fatalf("UpdateIPHealthResult returned error: %v", err)
	}

	if err := dao.ReplaceAll([]Proxy{
		{ProxyId: "keep", ProxyName: "Keep Edited", ProxyConfig: "http://keep:8080"},
		{ProxyId: "fresh", ProxyName: "Fresh", ProxyConfig: "http://fresh:8080"},
	}); err != nil {
		t.Fatalf("ReplaceAll returned error: %v", err)
	}
	proxies, err := dao.List()
	if err != nil {
		t.Fatalf("List returned error: %v", err)
	}
	if len(proxies) != 2 {
		t.Fatalf("proxies after ReplaceAll = %#v, want 2 rows", proxies)
	}
	for _, item := range proxies {
		if item.ProxyId != "keep" {
			continue
		}
		if !item.LastTestOk || item.LastLatencyMs != 88 || item.LastTestedAt != "2026-10-24T10:00:00Z" || item.LastTestEngine != "xray" {
			t.Fatalf("speed result was lost across ReplaceAll: %#v", item)
		}
		if item.LastIPHealthJSON != `{"ok":true}` {
			t.Fatalf("ip health result was lost across ReplaceAll: %#v", item)
		}
	}
}

func TestProxyConfigurationChangeClearsHealthAndSpeed(t *testing.T) {
	db, err := database.NewDB(filepath.Join(t.TempDir(), "changed.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if err := db.Migrate(); err != nil {
		t.Fatal(err)
	}
	dao := NewSQLiteProxyDAO(db.GetConn())
	p := Proxy{ProxyId: "p", ProxyConfig: "http://old:8080"}
	if err := dao.Upsert(p); err != nil {
		t.Fatal(err)
	}
	for _, replace := range []bool{false, true} {
		old := p
		revision, err := dao.IPHealthRevision(old)
		if err != nil {
			t.Fatal(err)
		}
		if err := dao.UpdateSpeedResult("p", true, 20, "2026-12-02T00:00:00Z"); err != nil {
			t.Fatal(err)
		}
		if err := dao.UpdateIPHealthResult("p", `{"ok":true}`); err != nil {
			t.Fatal(err)
		}
		p.ProxyConfig += "x"
		if replace {
			err = dao.ReplaceAll([]Proxy{p})
		} else {
			err = dao.Upsert(p)
		}
		if err != nil {
			t.Fatal(err)
		}
		updated, err := dao.UpdateIPHealthResultIfUnchanged(old, revision, `{"ip":"old"}`)
		if err != nil || updated {
			t.Fatalf("stale update accepted: %v, %v", updated, err)
		}
		rows, err := dao.List()
		if err != nil {
			t.Fatal(err)
		}
		if len(rows) != 1 || rows[0].LastIPHealthJSON != "" || rows[0].LastTestedAt != "" || rows[0].LastTestOk {
			t.Fatalf("stale results: %+v", rows)
		}
	}
}

func TestIPHealthRevisionRejectsRevertedConfiguration(t *testing.T) {
	db, err := database.NewDB(filepath.Join(t.TempDir(), "revision.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if err := db.Migrate(); err != nil {
		t.Fatal(err)
	}
	dao := NewSQLiteProxyDAO(db.GetConn())
	p := Proxy{ProxyId: "p", ProxyConfig: "http://a:80"}
	if err := dao.Upsert(p); err != nil {
		t.Fatal(err)
	}
	revision, err := dao.IPHealthRevision(p)
	if err != nil {
		t.Fatal(err)
	}
	changed := p
	changed.ProxyConfig = "http://b:80"
	if err := dao.Upsert(changed); err != nil {
		t.Fatal(err)
	}
	if err := dao.Upsert(p); err != nil {
		t.Fatal(err)
	}
	updated, err := dao.UpdateIPHealthResultIfUnchanged(p, revision, `{"ip":"old"}`)
	if err != nil || updated {
		t.Fatalf("stale result accepted: %v, %v", updated, err)
	}
}

func TestIPHealthRevisionSurvivesUnchangedReplaceAll(t *testing.T) {
	db, err := database.NewDB(filepath.Join(t.TempDir(), "stable.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if err := db.Migrate(); err != nil {
		t.Fatal(err)
	}
	dao := NewSQLiteProxyDAO(db.GetConn())
	p := Proxy{ProxyId: "p", ProxyConfig: "http://a:80"}
	if err := dao.Upsert(p); err != nil {
		t.Fatal(err)
	}
	revision, err := dao.IPHealthRevision(p)
	if err != nil {
		t.Fatal(err)
	}
	p.ProxyName = "renamed"
	if err := dao.ReplaceAll([]Proxy{p, {ProxyId: "other", ProxyConfig: "http://b:80"}}); err != nil {
		t.Fatal(err)
	}
	updated, err := dao.UpdateIPHealthResultIfUnchanged(p, revision, `{"ip":"new"}`)
	if err != nil || !updated {
		t.Fatalf("unchanged proxy rejected: %v, %v", updated, err)
	}
}
