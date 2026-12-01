package backend

import (
	"ant-chrome/backend/internal/backup"
	"ant-chrome/backend/internal/config"
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestBackupCancelCreationWhileWaiting(t *testing.T) {
	app := NewApp(t.TempDir())
	app.maintenanceMu.Lock()
	defer app.maintenanceMu.Unlock()
	done := make(chan map[string]interface{}, 1)
	go func() {
		result, err := app.BackupCreatePackage(map[string]string{"operationId": "backup-1", "local": "true"})
		if err != nil {
			t.Error(err)
		}
		done <- result
	}()
	deadline := time.Now().Add(3 * time.Second)
	for app.BackupActiveCreation() == "" && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	if app.BackupCancelCreation("another-backup") || !app.BackupCancelCreation("backup-1") {
		t.Fatal("cancellation must only stop the matching active backup")
	}
	select {
	case result := <-done:
		if result["cancelled"] != true || app.BackupActiveCreation() != "" {
			t.Fatalf("backup did not stop: %v", result)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("cancelled backup is still waiting for maintenance")
	}
}

func TestBackupPackingCancellationDiscardsTemporaryArchive(t *testing.T) {
	root := t.TempDir()
	source := filepath.Join(root, "source.bin")
	zipPath := filepath.Join(root, "backup.zip")
	if err := os.WriteFile(source, make([]byte, 128<<10), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(zipPath, []byte("existing backup"), 0o600); err != nil {
		t.Fatal(err)
	}
	scope := backup.Scope{Entries: []backup.ScopeEntry{{ID: "source", SourcePath: source, ArchivePath: "source.bin", Required: true}}}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	_, _, _, err := backupWritePackageZipWithContext(ctx, zipPath, scope, backup.Manifest{}, func(phase string, progress int, message string, _ *backupProgressMeta) {
		if phase == "packing" && progress > 0 && strings.HasPrefix(message, "已读取 ") {
			cancel()
		}
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("packing error = %v, want cancellation after reading started", err)
	}
	if _, err := os.Stat(zipPath + ".tmp"); !os.IsNotExist(err) {
		t.Fatalf("temporary archive still exists: %v", err)
	}
	if contents, err := os.ReadFile(zipPath); err != nil || string(contents) != "existing backup" {
		t.Fatalf("existing backup was changed: %q, %v", contents, err)
	}
}

func TestBackupDeleteLocalRemovesOnlySelectedBackup(t *testing.T) {
	root := t.TempDir()
	app := NewApp(root)
	app.config = config.DefaultConfig()
	app.config.Backup.LocalDirectory = root
	for file, contents := range map[string]string{
		"selected.zip": "backup", "unrelated.zip": "keep",
		"selected.json": `{"format":"ant-chrome-backup-metadata","version":1,"backupFile":"selected.zip"}`,
	} {
		if err := os.WriteFile(filepath.Join(root, file), []byte(contents), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := app.BackupDelete("local", "../selected.zip", false, true); err == nil {
		t.Fatal("deletion accepted a path outside the backup directory")
	}
	if _, err := app.BackupDelete("local", "selected.zip", false, true); err != nil {
		t.Fatal(err)
	}
	entries, err := os.ReadDir(root)
	if err != nil || len(entries) != 1 || entries[0].Name() != "unrelated.zip" {
		t.Fatalf("unexpected files after deletion: %v, %v", entries, err)
	}
}

func TestBackupDeleteRemoteTargetsPackageAndMetadata(t *testing.T) {
	var mu sync.Mutex
	var requests []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		requests = append(requests, r.Method+" "+r.URL.Path)
		mu.Unlock()
		if r.Method == http.MethodGet {
			_, _ = w.Write([]byte(`{"format":"ant-chrome-backup-metadata","version":1,"backupFile":"selected.zip"}`))
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	app := NewApp(t.TempDir())
	app.config = config.DefaultConfig()
	app.config.Backup.Channels.OpenList = config.OpenListChannelConfig{BaseURL: server.URL + "/dav/", RemotePath: "backups", Token: "test-token"}
	app.config.Backup.Channels.S3 = config.S3ChannelConfig{Endpoint: server.URL, Bucket: "test-bucket", Prefix: "backups", AccessKeyID: "test-key", SecretAccessKey: "test-secret", ForcePathStyle: true}
	for _, channel := range []string{"openlist", "s3"} {
		if _, err := app.BackupDelete(channel, "selected.zip", false, true); err != nil {
			t.Fatal(err)
		}
	}
	expected := []string{"GET /dav/backups/selected.json", "DELETE /dav/backups/selected.zip", "DELETE /dav/backups/selected.json", "GET /test-bucket/backups/selected.json", "DELETE /test-bucket/backups/selected.zip", "DELETE /test-bucket/backups/selected.json"}
	mu.Lock()
	defer mu.Unlock()
	if !reflect.DeepEqual(requests, expected) {
		t.Fatalf("requests = %v, want %v", requests, expected)
	}
}

func TestBackupDeleteRemoteRechecksMetadata(t *testing.T) {
	var requests []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests = append(requests, r.Method+" "+r.URL.Path)
		if r.Method == http.MethodGet {
			_, _ = w.Write([]byte(`{"format":"ant-chrome-backup-metadata","version":1,"backupFile":"selected.zip"}`))
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	app := NewApp(t.TempDir())
	app.config = config.DefaultConfig()
	app.config.Backup.Channels.OpenList = config.OpenListChannelConfig{BaseURL: server.URL + "/dav/", RemotePath: "backups", Token: "test-token"}
	if _, err := app.BackupDelete("openlist", "selected.zip", false, false); err != nil {
		t.Fatal(err)
	}
	expected := []string{"GET /dav/backups/selected.json", "DELETE /dav/backups/selected.zip", "DELETE /dav/backups/selected.json"}
	if !reflect.DeepEqual(requests, expected) {
		t.Fatalf("requests = %v, want %v", requests, expected)
	}
}

func TestBackupDeleteKeepsReplacedMetadata(t *testing.T) {
	var requests []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests = append(requests, r.Method+" "+r.URL.Path)
		if r.Method == http.MethodGet {
			_, _ = w.Write([]byte(`{"unrelated":true}`))
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	app := NewApp(t.TempDir())
	app.config = config.DefaultConfig()
	app.config.Backup.Channels.OpenList = config.OpenListChannelConfig{BaseURL: server.URL + "/dav/", RemotePath: "backups", Token: "test-token"}
	result, err := app.BackupDelete("openlist", "selected.zip", false, true)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(requests, []string{"GET /dav/backups/selected.json", "DELETE /dav/backups/selected.zip"}) {
		t.Fatalf("unexpected requests: %v", requests)
	}
	if !strings.Contains(result["message"].(string), "未能确认") {
		t.Fatalf("missing warning: %v", result)
	}
}

func TestBackupMetadataDoesNotOverwriteUnrelatedFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "report.json")
	original := []byte(`{"important":"data"}`)
	if err := os.WriteFile(path, original, 0600); err != nil {
		t.Fatal(err)
	}
	err := writeBackupMetadataFile(path, []byte(`{"format":"ant-chrome-backup-metadata","version":1,"backupFile":"report.zip"}`))
	if err == nil {
		t.Fatal("unrelated file was accepted")
	}
	got, err := os.ReadFile(path)
	if err != nil || string(got) != string(original) {
		t.Fatalf("file changed: %q, %v", got, err)
	}
}

func TestBackupPackingPreservesExistingTemporaryFile(t *testing.T) {
	zipPath := filepath.Join(t.TempDir(), "backup.zip")
	tmp := zipPath + ".tmp"
	if err := os.WriteFile(tmp, []byte("existing"), 0600); err != nil {
		t.Fatal(err)
	}
	_, _, _, err := backupWritePackageZipWithContext(context.Background(), zipPath, backup.Scope{}, backup.Manifest{}, nil)
	if err == nil {
		t.Fatal("existing temporary file accepted")
	}
	data, err := os.ReadFile(tmp)
	if err != nil || string(data) != "existing" {
		t.Fatalf("temporary file changed: %q, %v", data, err)
	}
}
