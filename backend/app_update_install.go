package backend

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"ant-chrome/backend/internal/config"
	"ant-chrome/backend/internal/logger"
)

const (
	updateProgressEvent  = "app:update:progress"
	updatePendingEvent   = "app:update:pending"
	updatePendingFile    = "update-pending.json"
	downloadedUpdateFile = "downloaded-update.json"

	// 代理链路经常在单个连接中途断开；按 Range 续传比整包重下稳定得多。
	updateDownloadMaxAttempts    = 8
	updateDownloadRetryBaseDelay = 1500 * time.Millisecond
	updateDownloadRetryMaxDelay  = 10 * time.Second
)

// UpdateProgress 是更新下载/安装进度事件的数据。
type UpdateProgress struct {
	Phase    string `json:"phase"`
	Progress int    `json:"progress"`
	Message  string `json:"message"`
}

// UpdatePendingInfo 记录“已下载、等待退出后安装”的状态。
type UpdatePendingInfo struct {
	Version       string `json:"version"`
	InstallerPath string `json:"installerPath"`
	PID           int    `json:"pid"`
	CreatedAt     string `json:"createdAt"`
	// Missing 表示安装包已不存在（被删除或移动），前端据此显示明确失败提示，而不是静默隐藏。
	Missing bool `json:"missing"`
}

type downloadedUpdateInfo struct {
	Version   string `json:"version"`
	AssetName string `json:"assetName"`
}

// AppDownloadedUpdate 描述已下载、尚未安装的更新包，供重启后继续安装。
type AppDownloadedUpdate struct {
	Version       string `json:"version"`
	AssetName     string `json:"assetName"`
	InstallerPath string `json:"installerPath"`
}

func (a *App) downloadedUpdatePath() string {
	return a.updateDataPath("updates", downloadedUpdateFile)
}

func (a *App) saveDownloadedUpdate(info downloadedUpdateInfo) error {
	path := a.downloadedUpdatePath()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	data, err := json.MarshalIndent(info, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}

func (a *App) loadDownloadedUpdate() *downloadedUpdateInfo {
	data, err := os.ReadFile(a.downloadedUpdatePath())
	if err != nil {
		return nil
	}
	var info downloadedUpdateInfo
	if err := json.Unmarshal(data, &info); err != nil {
		return nil
	}
	if strings.TrimSpace(info.Version) == "" || strings.TrimSpace(info.AssetName) == "" {
		return nil
	}
	return &info
}

// GetDownloadedAppUpdate 返回本地已下载、待安装的更新包，供重启后继续安装。
// 更新功能已关闭、版本已安装或安装包已丢失时返回 nil：这几种情况都无需再提示安装。
func (a *App) GetDownloadedAppUpdate() *AppDownloadedUpdate {
	if a == nil || a.config == nil || !a.config.Update.IsEnabled() {
		return nil
	}
	downloaded := a.loadDownloadedUpdate()
	if downloaded == nil {
		return nil
	}
	if comparison, err := compareUpdateVersions(a.appVersion(), downloaded.Version); err != nil || comparison >= 0 {
		return nil
	}
	installerPath, err := a.safeUpdatePackagePath(downloaded.Version, downloaded.AssetName)
	if err != nil {
		return nil
	}
	if _, err := os.Stat(installerPath); err != nil {
		return nil
	}
	return &AppDownloadedUpdate{
		Version:       strings.TrimSpace(downloaded.Version),
		AssetName:     strings.TrimSpace(downloaded.AssetName),
		InstallerPath: installerPath,
	}
}

// OpenUpdatePackageLocation 在系统文件管理器中定位已下载的更新包，方便用户直接运行。
func (a *App) OpenUpdatePackageLocation() error {
	downloaded := a.loadDownloadedUpdate()
	if downloaded == nil {
		return fmt.Errorf("没有已下载的更新包")
	}
	installerPath, err := a.safeUpdatePackagePath(downloaded.Version, downloaded.AssetName)
	if err != nil {
		return err
	}
	if _, err := os.Stat(installerPath); err != nil {
		return fmt.Errorf("更新包不存在，请重新下载")
	}
	return revealFileInFileManager(installerPath)
}

// ClearDownloadedAppUpdate 丢弃已下载待安装的更新包，同时清掉安装文件避免占用磁盘。
func (a *App) ClearDownloadedAppUpdate() error {
	downloaded := a.loadDownloadedUpdate()
	if err := os.Remove(a.downloadedUpdatePath()); err != nil && !os.IsNotExist(err) {
		return err
	}
	if downloaded == nil {
		return nil
	}
	installerPath, err := a.safeUpdatePackagePath(downloaded.Version, downloaded.AssetName)
	if err != nil {
		return nil
	}
	_ = os.Remove(installerPath)
	_ = os.Remove(filepath.Dir(installerPath))
	return nil
}

func validateUpdatePathSegment(label string, value string) error {
	trimmed := strings.TrimSpace(value)
	if trimmed == "" || trimmed != value {
		return fmt.Errorf("%s 不能为空或包含首尾空白", label)
	}
	if trimmed == "." || trimmed == ".." ||
		strings.Contains(trimmed, "..") ||
		strings.ContainsAny(trimmed, `/\:`+"\x00") ||
		filepath.VolumeName(trimmed) != "" ||
		filepath.Base(trimmed) != trimmed ||
		filepath.Clean(trimmed) != trimmed {
		return fmt.Errorf("%s 包含非法路径字符", label)
	}
	return nil
}

// safeUpdatePackagePath 校验版本号与资源文件名，并将目标路径严格限制在 updates 数据目录内。
func (a *App) safeUpdatePackagePath(version string, assetName string) (string, error) {
	version = strings.TrimSpace(version)
	assetName = strings.TrimSpace(assetName)
	if _, err := parseUpdateVersion(version); err != nil {
		return "", err
	}
	if err := validateUpdatePathSegment("更新版本号", version); err != nil {
		return "", err
	}
	if err := validateUpdatePathSegment("更新包文件名", assetName); err != nil {
		return "", err
	}
	updatesRoot, err := filepath.Abs(a.updateDataPath("updates"))
	if err != nil {
		return "", fmt.Errorf("解析更新目录失败: %w", err)
	}
	targetPath, err := filepath.Abs(filepath.Join(updatesRoot, version, assetName))
	if err != nil {
		return "", fmt.Errorf("解析更新包路径失败: %w", err)
	}
	rel, err := filepath.Rel(updatesRoot, targetPath)
	if err != nil || rel == "." || rel == ".." ||
		strings.HasPrefix(rel, ".."+string(filepath.Separator)) ||
		filepath.IsAbs(rel) {
		return "", fmt.Errorf("更新包路径越出更新目录")
	}
	return targetPath, nil
}

func updateAssetKey() string {
	return runtime.GOOS + "-" + runtime.GOARCH
}

func (a *App) updateDataPath(parts ...string) string {
	root := "data"
	if a != nil && a.config != nil && strings.TrimSpace(a.config.Browser.UserDataRoot) != "" {
		root = strings.TrimSpace(a.config.Browser.UserDataRoot)
	}
	segments := append([]string{root}, parts...)
	return a.resolveAppPath(filepath.Join(segments...))
}

func (a *App) emitUpdateProgress(ctx context.Context, phase string, progress int, message string) {
	payload := UpdateProgress{Phase: phase, Progress: progress, Message: message}
	a.emitRuntimeEventWithContext(ctx, updateProgressEvent, payload)
}

func (a *App) updateAsset(version string, assetKey string, proxyConfig string, proxyID string) (AppUpdateAsset, string, error) {
	if a == nil || a.config == nil || !a.config.Update.IsEnabled() {
		return AppUpdateAsset{}, "", fmt.Errorf("更新检查已关闭")
	}
	version = strings.TrimSpace(version)
	assetKey = strings.TrimSpace(assetKey)
	if assetKey == "" {
		assetKey = updateAssetKey()
	}
	client, err := a.updateHTTPClientForSelection(updateResolveTimeout, proxyConfig, proxyID)
	if err != nil {
		return AppUpdateAsset{}, "", fmt.Errorf("更新代理配置错误: %w", err)
	}
	info := fetchAppUpdateInfo(context.Background(), a.appVersion(), a.updateReleaseAPIURL(), client)
	if !info.OK {
		return AppUpdateAsset{}, "", fmt.Errorf("获取更新信息失败: %s", info.Error)
	}
	if version != "" && normalizeUpdateVersion(version) != normalizeUpdateVersion(info.LatestVersion) {
		return AppUpdateAsset{}, "", fmt.Errorf("指定版本与最新版本不一致")
	}
	if !info.UpdateAvailable {
		return AppUpdateAsset{}, "", fmt.Errorf("当前已是最新版本")
	}
	version = info.LatestVersion
	asset, ok := info.Assets[assetKey]
	if !ok || strings.TrimSpace(asset.URL) == "" {
		return AppUpdateAsset{}, "", fmt.Errorf("没有适用于 %s 的更新包，请前往发布页手动下载", assetKey)
	}
	return asset, version, nil
}

// DownloadAppUpdate 使用配置里的代理后台下载更新包。
func (a *App) DownloadAppUpdate(version string, assetKey string) error {
	return a.downloadAppUpdate(version, assetKey, a.updateProxyConfig(), "")
}

// DownloadAppUpdateWithProxy 允许前端临时指定代理下载更新包，不写入配置。
func (a *App) DownloadAppUpdateWithProxy(version string, assetKey string, proxyConfig string) error {
	return a.downloadAppUpdate(version, assetKey, proxyConfig, "")
}

// DownloadAppUpdateWithProxySelection 允许前端指定代理地址或代理池节点 ID 下载更新包。
func (a *App) DownloadAppUpdateWithProxySelection(version string, assetKey string, proxyConfig string, proxyID string) error {
	return a.downloadAppUpdate(version, assetKey, proxyConfig, proxyID)
}

func (a *App) downloadAppUpdate(version string, assetKey string, proxyConfig string, proxyID string) error {
	asset, version, err := a.updateAsset(version, assetKey, proxyConfig, proxyID)
	if err != nil {
		return err
	}
	targetPath, err := a.safeUpdatePackagePath(version, asset.Name)
	if err != nil {
		return err
	}
	if !a.updateDownloading.CompareAndSwap(false, true) {
		return fmt.Errorf("更新正在下载")
	}
	client, releaseProxy, err := a.updatePinnedDownloadHTTPClientFor(proxyConfig, proxyID)
	if err != nil {
		a.updateDownloading.Store(false)
		return fmt.Errorf("更新代理配置错误: %w", err)
	}
	taskErr := a.startBackgroundTask(func(ctx context.Context) {
		defer a.updateDownloading.Store(false)
		defer releaseProxy()
		log := logger.New("AppUpdate")
		emit := func(phase string, progress int, message string) {
			a.emitUpdateProgress(ctx, phase, progress, message)
		}
		log.Info("开始下载应用更新", logger.F("version", version), logger.F("asset", asset.Name))
		if err := a.downloadUpdatePackage(ctx, version, asset, client, emit); err != nil {
			emit("error", 0, err.Error())
			return
		}
		log.Info("应用更新包已下载", logger.F("version", version), logger.F("path", targetPath))
	})
	if taskErr != nil {
		a.updateDownloading.Store(false)
		releaseProxy()
	}
	return taskErr
}

// downloadUpdatePackage 下载安装包并做 SHA256 校验与落盘；返回的错误文本直接展示给用户。
func (a *App) downloadUpdatePackage(ctx context.Context, version string, asset AppUpdateAsset, client *http.Client, emit func(phase string, progress int, message string)) error {
	emit("resolving", 5, "准备下载更新包")

	targetPath, err := a.safeUpdatePackagePath(version, asset.Name)
	if err != nil {
		return err
	}
	targetDir := filepath.Dir(targetPath)
	if err := os.MkdirAll(targetDir, 0o755); err != nil {
		return fmt.Errorf("创建更新目录失败: %s", err.Error())
	}
	tempPath := targetPath + ".part"
	// 网络中断时保留 .part 供下次续传；协议/校验错误仍按原行为清理。
	keepPartial := false
	defer func() {
		if !keepPartial {
			_ = os.Remove(tempPath)
		}
	}()

	log := logger.New("AppUpdate")
	total := int64(0)
	written := int64(0)
	lastPercent := -1
	var lastErr error
	completed := false

	for attempt := 1; attempt <= updateDownloadMaxAttempts && !completed; attempt++ {
		resume, err := partialDownloadSize(tempPath)
		if err != nil {
			return fmt.Errorf("读取已下载进度失败: %s", err.Error())
		}
		written = resume

		request, err := http.NewRequestWithContext(ctx, http.MethodGet, asset.URL, nil)
		if err != nil {
			return fmt.Errorf("创建下载请求失败: %s", err.Error())
		}
		request.Header.Set("User-Agent", "Ant-Browser-Updater/"+a.appVersion())
		if resume > 0 {
			request.Header.Set("Range", fmt.Sprintf("bytes=%d-", resume))
		}
		response, err := client.Do(request)
		if err != nil {
			lastErr = err
			keepPartial = true
			log.Warn("下载更新请求失败，准备重试", logger.F("attempt", attempt), logger.F("error", err.Error()))
			if attempt == updateDownloadMaxAttempts {
				break
			}
			if waitErr := waitForDownloadRetry(ctx, attempt); waitErr != nil {
				return fmt.Errorf("下载更新包失败: %s", waitErr.Error())
			}
			continue
		}

		restart := false
		switch response.StatusCode {
		case http.StatusOK:
			// 服务端忽略了 Range，只能从头开始。
			restart = resume > 0
		case http.StatusPartialContent:
			rangeStart, ok := parseContentRangeStart(response.Header.Get("Content-Range"))
			restart = !ok || rangeStart != resume
		case http.StatusRequestedRangeNotSatisfiable:
			restart = true
		default:
			_ = response.Body.Close()
			return fmt.Errorf("下载更新包失败: HTTP %d", response.StatusCode)
		}
		if restart {
			_ = response.Body.Close()
			if err := os.Truncate(tempPath, 0); err != nil && !os.IsNotExist(err) {
				return fmt.Errorf("重置下载进度失败: %s", err.Error())
			}
			written = 0
			total = 0
			lastPercent = -1
			lastErr = fmt.Errorf("续传位置不被接受，已从头重试")
			if attempt == updateDownloadMaxAttempts {
				break
			}
			if waitErr := waitForDownloadRetry(ctx, attempt); waitErr != nil {
				return fmt.Errorf("下载更新包失败: %s", waitErr.Error())
			}
			continue
		}

		out, err := os.OpenFile(tempPath, os.O_CREATE|os.O_WRONLY, 0o644)
		if err != nil {
			_ = response.Body.Close()
			return fmt.Errorf("创建临时文件失败: %s", err.Error())
		}
		if _, err := out.Seek(resume, io.SeekStart); err != nil {
			_ = out.Close()
			_ = response.Body.Close()
			return fmt.Errorf("定位下载进度失败: %s", err.Error())
		}
		if response.StatusCode == http.StatusPartialContent {
			total = resume + response.ContentLength
		} else {
			total = response.ContentLength
		}

		buffer := make([]byte, 128*1024)
		attemptCompleted := false
		for {
			readCount, readErr := response.Body.Read(buffer)
			if readCount > 0 {
				count, writeErr := out.Write(buffer[:readCount])
				written += int64(count)
				if writeErr != nil {
					_ = out.Close()
					_ = response.Body.Close()
					return fmt.Errorf("写入更新包失败: %s", writeErr.Error())
				}
				if total > 0 {
					percent := 5 + int(written*70/total)
					if percent > lastPercent {
						lastPercent = percent
						emit("downloading", percent, fmt.Sprintf("下载中 %d%%", percent))
					}
				}
			}
			if readErr != nil {
				if errors.Is(readErr, io.EOF) {
					attemptCompleted = true
				} else {
					lastErr = readErr
				}
				break
			}
		}
		syncErr := out.Sync()
		closeErr := out.Close()
		_ = response.Body.Close()
		if syncErr != nil {
			return fmt.Errorf("写入更新包失败: %s", syncErr.Error())
		}
		if closeErr != nil {
			return fmt.Errorf("关闭更新包失败: %s", closeErr.Error())
		}

		if attemptCompleted && (total <= 0 || written >= total) {
			completed = true
			break
		}
		keepPartial = true
		if attemptCompleted {
			lastErr = fmt.Errorf("下载不完整：%d/%d 字节", written, total)
		}
		log.Warn("下载更新连接中断，准备续传",
			logger.F("attempt", attempt),
			logger.F("resume_bytes", written),
			logger.F("error", lastErr),
		)
		emit("downloading", maxInt(lastPercent, 5), fmt.Sprintf("连接中断，正在续传（%d/%d）", attempt+1, updateDownloadMaxAttempts))
		if attempt == updateDownloadMaxAttempts {
			break
		}
		if waitErr := waitForDownloadRetry(ctx, attempt); waitErr != nil {
			return fmt.Errorf("下载更新包失败: %s", waitErr.Error())
		}
	}

	if !completed {
		keepPartial = true
		return fmt.Errorf("下载更新包失败（已重试 %d 次，保留 %d 字节续传进度）：%v", updateDownloadMaxAttempts, written, lastErr)
	}
	// 下载已完整，进入校验/落盘阶段：此前重试可能把 keepPartial 置为 true，
	// 这里复位，保证 SHA256 校验失败或落盘失败时按协议错误清理 .part，不留坏包。
	keepPartial = false

	emit("verifying", 80, "校验更新包")
	if a.config.Update.VerifySHA256() {
		expectedSHA256 := strings.TrimSpace(asset.SHA256)
		if expectedSHA256 == "" {
			return fmt.Errorf("校验更新包失败：缺少 SHA256 校验值")
		}
		sum, hashErr := sha256File(tempPath)
		if hashErr != nil {
			return fmt.Errorf("校验更新包失败: %s", hashErr.Error())
		}
		if !strings.EqualFold(sum, expectedSHA256) {
			return fmt.Errorf("校验更新包失败：SHA256 不匹配")
		}
	}
	// Windows 上目标文件已存在时 Rename 会失败，先清掉旧包
	if err := os.Remove(targetPath); err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("清理旧更新包失败: %s", err.Error())
	}
	if err := os.Rename(tempPath, targetPath); err != nil {
		return fmt.Errorf("保存更新包失败: %s", err.Error())
	}
	if err := a.saveDownloadedUpdate(downloadedUpdateInfo{Version: version, AssetName: asset.Name}); err != nil {
		return fmt.Errorf("记录更新包信息失败: %s", err.Error())
	}
	emit("done", 100, "更新包已就绪，可以退出并安装")
	return nil
}

func partialDownloadSize(path string) (int64, error) {
	info, err := os.Stat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil
		}
		return 0, err
	}
	return info.Size(), nil
}

func parseContentRangeStart(header string) (int64, bool) {
	value := strings.TrimSpace(header)
	if !strings.HasPrefix(strings.ToLower(value), "bytes ") {
		return 0, false
	}
	rangePart, size, ok := strings.Cut(value[len("bytes "):], "/")
	if !ok {
		return 0, false
	}
	startText, endText, ok := strings.Cut(rangePart, "-")
	if !ok {
		return 0, false
	}
	parseNumber := func(text string) (int64, bool) {
		if text == "" || strings.Trim(text, "0123456789") != "" {
			return 0, false
		}
		n, err := strconv.ParseInt(text, 10, 64)
		return n, err == nil
	}
	start, startOK := parseNumber(startText)
	end, endOK := parseNumber(endText)
	if !startOK || !endOK || end < start {
		return 0, false
	}
	if size != "*" {
		total, ok := parseNumber(size)
		if !ok || total <= end {
			return 0, false
		}
	}
	return start, true
}

func waitForDownloadRetry(ctx context.Context, attempt int) error {
	shift := attempt - 1
	if shift < 0 {
		shift = 0
	}
	if shift > 4 {
		shift = 4
	}
	delay := updateDownloadRetryBaseDelay * time.Duration(1<<shift)
	if delay > updateDownloadRetryMaxDelay {
		delay = updateDownloadRetryMaxDelay
	}
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-timer.C:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func maxInt(left int, right int) int {
	if left > right {
		return left
	}
	return right
}

func sha256File(path string) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer file.Close()
	hash := sha256.New()
	if _, err := io.Copy(hash, file); err != nil {
		return "", err
	}
	return hex.EncodeToString(hash.Sum(nil)), nil
}

// GetPendingAppUpdate 返回上次未完成的安装任务，供启动时提示。
// 该标记对应的版本已经装上时视为过期记录直接忽略；安装包丢失时仍返回状态并标记 Missing，
// 让前端给出“安装包已丢失，请重新下载”的明确提示，而不是静默隐藏。
func (a *App) GetPendingAppUpdate() *UpdatePendingInfo {
	path := a.updateDataPath(updatePendingFile)
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var pending UpdatePendingInfo
	if err := json.Unmarshal(data, &pending); err != nil || strings.TrimSpace(pending.InstallerPath) == "" {
		return nil
	}
	if comparison, compareErr := compareUpdateVersions(a.appVersion(), pending.Version); compareErr == nil && comparison >= 0 {
		return nil
	}
	if _, err := os.Stat(pending.InstallerPath); err != nil {
		pending.Missing = true
	}
	return &pending
}

// ClearPendingAppUpdate 清除未完成的安装标记，并同步使进程内粘性事件缓存失效。
func (a *App) ClearPendingAppUpdate() error {
	if err := os.Remove(a.updateDataPath(updatePendingFile)); err != nil && !os.IsNotExist(err) {
		return err
	}
	a.clearStickyRuntimeEvent(updatePendingEvent)
	return nil
}

func (a *App) SetUpdateAutoCheck(enabled bool) error {
	if a == nil || a.config == nil {
		return fmt.Errorf("update configuration is not initialized")
	}

	unlock := config.LockConfigWrite()
	previous := a.config.Update.AutoCheck
	value := enabled
	a.config.Update.AutoCheck = &value
	if err := a.config.SaveLocked(a.resolveAppPath("config.yaml")); err != nil {
		a.config.Update.AutoCheck = previous
		unlock()
		return err
	}
	a.setAutoUpdateCheckEnabled(enabled)
	unlock()
	return nil
}

func (a *App) setAutoUpdateCheckEnabled(enabled bool) {
	a.autoUpdateCheckMu.Lock()
	a.autoUpdateCheckEnabled = enabled
	wake := a.autoUpdateCheckWake
	a.autoUpdateCheckMu.Unlock()

	if wake != nil {
		select {
		case wake <- struct{}{}:
		default:
		}
	}
}

func (a *App) isAutoUpdateCheckEnabled() bool {
	a.autoUpdateCheckMu.RLock()
	defer a.autoUpdateCheckMu.RUnlock()
	return a.autoUpdateCheckEnabled
}

// startupInitAutoUpdateCheck starts one scheduler that can be toggled while the app is running.
func (a *App) startupInitAutoUpdateCheck() {
	if a == nil || a.config == nil || !a.config.Update.IsEnabled() {
		return
	}

	enabled := a.config.Update.ShouldAutoCheck()
	wake := make(chan struct{}, 1)
	a.autoUpdateCheckMu.Lock()
	a.autoUpdateCheckEnabled = enabled
	a.autoUpdateCheckWake = wake
	a.autoUpdateCheckMu.Unlock()

	_ = a.startBackgroundTask(func(ctx context.Context) {
		var checkTimer <-chan time.Time
		if enabled {
			checkTimer = time.After(2 * time.Minute)
		}

		interval := time.Duration(a.config.Update.IntervalHours()) * time.Hour
		for {
			select {
			case <-ctx.Done():
				return
			case <-wake:
				if a.isAutoUpdateCheckEnabled() {
					checkTimer = time.After(2 * time.Minute)
				} else {
					checkTimer = nil
				}
			case <-checkTimer:
				if !a.isAutoUpdateCheckEnabled() {
					checkTimer = nil
					continue
				}

				var info AppUpdateInfo
				client, err := a.updateHTTPClient()
				if err != nil {
					logger.New("AppUpdate").Warn("自动检查更新代理配置失败", logger.F("error", err.Error()))
				} else {
					info = fetchAppUpdateInfo(ctx, a.appVersion(), a.updateReleaseAPIURL(), client)
				}
				if ctx.Err() != nil {
					return
				}
				if info.OK && info.UpdateAvailable {
					a.emitRuntimeEventWithContext(ctx, "app:update:available", info)
				}
				if a.isAutoUpdateCheckEnabled() {
					checkTimer = time.After(interval)
				} else {
					checkTimer = nil
				}
			}
		}
	})
}

// NotifyPendingAppUpdate 供启动流程调用，把未完成的安装提示发给前端。
func (a *App) NotifyPendingAppUpdate() {
	pending := a.GetPendingAppUpdate()
	if pending == nil {
		return
	}
	a.emitRuntimeEvent(updatePendingEvent, pending)
}

// ApplyAppUpdate 写入安装标记并拉起脱离主进程的等待脚本；调用方随后退出应用。
func (a *App) ApplyAppUpdate(version string, assetKey string) error {
	if a == nil || a.config == nil || !a.config.Update.IsEnabled() {
		return fmt.Errorf("更新检查已关闭")
	}
	downloaded := a.loadDownloadedUpdate()
	if downloaded == nil {
		return fmt.Errorf("没有已下载的更新包，请先下载")
	}
	if requested := strings.TrimSpace(version); requested != "" &&
		normalizeUpdateVersion(requested) != normalizeUpdateVersion(downloaded.Version) {
		return fmt.Errorf("更新包版本与待安装版本不一致")
	}
	installerPath, err := a.safeUpdatePackagePath(downloaded.Version, downloaded.AssetName)
	if err != nil {
		return err
	}
	if _, err := os.Stat(installerPath); err != nil {
		return fmt.Errorf("更新包不存在，请先下载: %s", installerPath)
	}

	pending := UpdatePendingInfo{
		Version:       downloaded.Version,
		InstallerPath: installerPath,
		PID:           os.Getpid(),
		CreatedAt:     time.Now().Format(time.RFC3339),
	}
	// 同一进程、同一个安装包已经安排过等待脚本时直接复用，重复拉起会让安装包被执行两次。
	if previous := a.GetPendingAppUpdate(); previous != nil && !previous.Missing &&
		previous.PID == pending.PID && previous.InstallerPath == pending.InstallerPath {
		logger.New("AppUpdate").Info("退出后安装已安排，跳过重复拉起", logger.F("version", pending.Version), logger.F("path", installerPath))
		return nil
	}
	if err := a.savePendingUpdate(pending); err != nil {
		return err
	}
	if err := a.launchUpdateWaiter(pending); err != nil {
		_ = os.Remove(a.updateDataPath(updatePendingFile))
		return err
	}
	logger.New("AppUpdate").Info("已安排退出后安装", logger.F("version", version), logger.F("path", installerPath))
	return nil
}

// launchUpdateWaiterFn 便于单测注入失败场景，生产环境始终调用 a.launchUpdateWaiter。
var launchUpdateWaiterFn = func(a *App, pending UpdatePendingInfo) error {
	return a.launchUpdateWaiter(pending)
}

// ApplyPendingAppUpdate 复用上次已下载的安装包，只读本地标记、不联网。
// 用于应用重启后“重新打开安装”，把等待 PID 更新为当前进程，避免旧 PID 已消失导致提前启动。
func (a *App) ApplyPendingAppUpdate() error {
	pending := a.GetPendingAppUpdate()
	if pending == nil {
		return fmt.Errorf("没有待安装的更新包")
	}
	if _, err := os.Stat(pending.InstallerPath); err != nil {
		return fmt.Errorf("待安装更新包不存在: %w", err)
	}
	// 当前进程已经安排过等待脚本：重复拉起会让同一个安装包被执行两次。
	if pending.PID == os.Getpid() {
		logger.New("AppUpdate").Info("退出后安装已安排，跳过重复拉起", logger.F("version", pending.Version), logger.F("path", pending.InstallerPath))
		return nil
	}

	previous := *pending
	pending.PID = os.Getpid()
	pending.CreatedAt = time.Now().Format(time.RFC3339)
	if err := a.savePendingUpdate(*pending); err != nil {
		return err
	}
	if err := launchUpdateWaiterFn(a, *pending); err != nil {
		_ = a.savePendingUpdate(previous)
		return err
	}
	logger.New("AppUpdate").Info("已重新安排退出后安装", logger.F("version", pending.Version), logger.F("path", pending.InstallerPath))
	return nil
}

func (a *App) savePendingUpdate(pending UpdatePendingInfo) error {
	path := a.updateDataPath(updatePendingFile)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	data, err := json.MarshalIndent(pending, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}
