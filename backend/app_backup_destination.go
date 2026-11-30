package backend

import (
	"ant-chrome/backend/internal/backup/channels"
	"ant-chrome/backend/internal/backup/channels/openlist"
	"ant-chrome/backend/internal/backup/channels/s3"
	"ant-chrome/backend/internal/config"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// BackupCreatePackage 创建一份备份包，并按目的地选择保存到本地和/或上传到远程渠道。
func (a *App) BackupCreatePackage(input map[string]string) (map[string]interface{}, error) {
	if a == nil {
		return nil, fmt.Errorf("应用未初始化")
	}
	parent := a.ctx
	if parent == nil {
		parent = context.Background()
	}
	a.backupCreationMu.Lock()
	if a.backupCreationCancel != nil {
		a.backupCreationMu.Unlock()
		return nil, fmt.Errorf("已有备份任务正在运行")
	}
	ctx, cancel := context.WithCancel(parent)
	a.backupCreationID = input["operationId"]
	a.backupCreationCancel = cancel
	a.backupCreationMu.Unlock()
	creationProgress := func(phase string, progress int, message string) {
		a.backupEmitProgressWithTransfer("backup:export:progress", phase, progress, message, nil, nil, input["operationId"])
	}
	locked := false
	defer func() {
		a.backupCreationMu.Lock()
		a.backupCreationID = ""
		a.backupCreationCancel = nil
		a.backupCreationOwnsLock = false
		a.backupCreationMu.Unlock()
		cancel()
		if locked {
			a.maintenanceMu.Unlock()
		}
	}()

	err := a.lockMaintenanceWithNoticeContext(ctx, func() {
		creationProgress("preparing", 0, "等待其他维护任务完成…")
	})
	var result map[string]interface{}
	if err == nil {
		locked = true
		a.backupCreationMu.Lock()
		a.backupCreationOwnsLock = true
		a.backupCreationMu.Unlock()
		result, err = a.backupCreatePackage(ctx, input)
	}
	if ctx.Err() != nil && err != nil {
		message := "已取消备份"
		if result["localSaved"] == true || result["remoteUploaded"] == true {
			message += "，已保存的备份文件已保留"
		}
		creationProgress("cancelled", 0, message)
		return map[string]interface{}{"cancelled": true, "message": message}, nil
	}
	if !locked && err != nil {
		creationProgress("error", 0, err.Error())
	}
	return result, err
}

func (a *App) BackupActiveCreation() string {
	a.backupCreationMu.Lock()
	defer a.backupCreationMu.Unlock()
	return a.backupCreationID
}

func (a *App) BackupCancelCreation(operationID string) bool {
	a.backupCreationMu.Lock()
	defer a.backupCreationMu.Unlock()
	if operationID == "" || a.backupCreationID != operationID || a.backupCreationCancel == nil {
		return false
	}
	a.backupCreationCancel()
	return true
}

func (a *App) backupCreatePackage(ctx context.Context, input map[string]string) (map[string]interface{}, error) {
	localEnabled := backupDestinationFlag(input, "local", "localEnabled")
	openListEnabled := backupDestinationFlag(input, "openList", "openlist", "openListEnabled")
	s3Enabled := backupDestinationFlag(input, "s3", "s3Enabled")
	if !localEnabled && !openListEnabled && !s3Enabled {
		err := fmt.Errorf("至少选择一个备份位置")
		a.backupEmitExportProgress("error", 100, fmt.Sprintf("备份失败: %v", err))
		return nil, err
	}
	profileIDs, err := backupProfileIDsFromInput(input)
	if err != nil {
		a.backupEmitExportProgress("error", 100, fmt.Sprintf("备份失败: %v", err))
		return nil, err
	}
	profileNames := []string(nil)
	if len(profileIDs) > 0 {
		profiles, collectErr := a.collectProfilesForPackage(profileIDs)
		if collectErr != nil {
			return nil, collectErr
		}
		profileNames = profilePackageProfileNames(profiles)
	}
	if localEnabled && a.ctx == nil {
		err := fmt.Errorf("应用上下文未初始化")
		a.backupEmitExportProgress("error", 100, fmt.Sprintf("备份失败: %v", err))
		return nil, err
	}

	var openListClient channels.Client
	var openListConfig config.OpenListChannelConfig
	var s3Client channels.Client
	if openListEnabled {
		openListConfig, openListClient, err = a.backupOpenListClientWithConfig(input)
		if err != nil {
			a.backupEmitExportProgress("error", 100, fmt.Sprintf("备份失败: %v", err))
			return nil, err
		}
	}
	if s3Enabled {
		s3Client, err = a.backupS3Client(input)
		if err != nil {
			a.backupEmitExportProgress("error", 100, fmt.Sprintf("备份失败: %v", err))
			return nil, err
		}
	}

	var packagePath string
	var temporaryRoot string
	if localEnabled {
		a.backupEmitExportProgress("starting", 0, "等待选择本地备份路径...")
		defaultName := backupPackageDefaultName(len(profileIDs) > 0, profileNames, time.Now())
		var cancelled bool
		packagePath, cancelled, err = a.backupResolveLocalPackagePath(defaultName, "保存本地备份")
		if err != nil {
			a.backupEmitExportProgress("error", 100, fmt.Sprintf("打开保存对话框失败: %v", err))
			return nil, fmt.Errorf("打开保存对话框失败: %w", err)
		}
		if cancelled || strings.TrimSpace(packagePath) == "" {
			a.backupEmitExportProgress("cancelled", 0, "已取消备份")
			return map[string]interface{}{
				"cancelled": true,
				"message":   "已取消备份",
			}, nil
		}
	} else {
		temporaryRoot, err = os.MkdirTemp("", "ant-chrome-backup-")
		if err != nil {
			a.backupEmitExportProgress("error", 100, fmt.Sprintf("创建临时备份目录失败: %v", err))
			return nil, fmt.Errorf("创建临时备份目录失败: %w", err)
		}
		defer os.RemoveAll(temporaryRoot)
		packagePath = filepath.Join(temporaryRoot, backupTemporaryPackageName(len(profileIDs) > 0, profileNames, time.Now()))
	}

	var result map[string]interface{}
	portableSessionPassword := input["portableSessionPassword"]
	if len(profileIDs) > 0 {
		result, err = a.backupExportProfilePackageWithContext(ctx, packagePath, profileIDs, portableSessionPassword)
	} else {
		result, err = a.backupExportPackageWithContext(ctx, packagePath)
	}
	if err != nil {
		return nil, err
	}
	result["localSaved"] = localEnabled
	result["remoteUploaded"] = false

	remoteTargets := make([]backupRemoteUploadTarget, 0, 2)
	if openListEnabled {
		remoteTargets = append(remoteTargets, backupRemoteUploadTarget{
			label:               "OpenList",
			client:              openListClient,
			timeout:             openlist.TransferTimeout,
			uploadRateLimitMBps: openListConfig.UploadRateLimitMBps,
			skipMetadata:        false,
		})
	}
	if s3Enabled {
		remoteTargets = append(remoteTargets, backupRemoteUploadTarget{
			label:        "S3",
			client:       s3Client,
			timeout:      s3.TransferTimeout,
			skipMetadata: false,
		})
	}
	remoteErrors := make([]string, 0, len(remoteTargets))
	remoteWarnings := make([]string, 0, len(remoteTargets))
	remoteNames := make([]string, 0, len(remoteTargets))
	remoteFileName := filepath.Base(packagePath)
	if len(profileIDs) > 0 {
		remoteFileName = backupProfilePackageFileName(profileNames, time.Now(), true)
	}
	for _, target := range remoteTargets {
		if err := ctx.Err(); err != nil {
			return result, err
		}
		outcome, uploadErr := a.backupUploadRemoteArtifactsWithContext(ctx, target, packagePath, remoteFileName)
		if uploadErr != nil {
			if ctx.Err() != nil {
				return result, uploadErr
			}
			remoteErrors = append(remoteErrors, fmt.Sprintf("%s: %v", target.label, uploadErr))
			continue
		}
		remoteFile := outcome.File
		result["remoteUploaded"] = true
		if strings.TrimSpace(outcome.Warning) != "" {
			remoteWarnings = append(remoteWarnings, fmt.Sprintf("%s: %s", target.label, strings.TrimSpace(outcome.Warning)))
		}
		remoteNames = append(remoteNames, fmt.Sprintf("%s:%s", target.label, remoteFile.Name))
		if _, exists := result["remoteName"]; !exists {
			result["remoteName"] = remoteFile.Name
			result["remoteSize"] = remoteFile.Size
		}
	}
	if err := ctx.Err(); err != nil {
		return result, err
	}
	if len(remoteWarnings) > 0 {
		result["remoteWarning"] = strings.Join(remoteWarnings, "; ")
	}
	if len(remoteErrors) > 0 {
		result["partial"] = true
		result["remoteError"] = strings.Join(remoteErrors, "; ")
		if len(remoteNames) > 0 {
			result["remoteNames"] = remoteNames
		}
		if len(remoteNames) == 0 && !localEnabled {
			a.backupEmitExportProgress("error", 100, result["remoteError"].(string))
			return nil, fmt.Errorf("远程备份失败: %s", result["remoteError"].(string))
		}
		if !localEnabled {
			delete(result, "zipPath")
		}
		result["message"] = fmt.Sprintf("备份已完成，但部分远程渠道失败: %s", result["remoteError"].(string))
		a.backupEmitExportProgress("error", 100, result["message"].(string))
		return result, nil
	}
	if !localEnabled {
		delete(result, "zipPath")
	}
	switch {
	case localEnabled && openListEnabled && s3Enabled:
		result["message"] = "\u672c\u5730\u3001OpenList \u548c S3 \u5907\u4efd\u5b8c\u6210"
	case openListEnabled && s3Enabled:
		result["message"] = "OpenList \u548c S3 \u5907\u4efd\u5b8c\u6210"
	case localEnabled && s3Enabled:
		result["message"] = "\u672c\u5730\u548c S3 \u5907\u4efd\u5b8c\u6210"
	case s3Enabled:
		result["message"] = "S3 \u5907\u4efd\u5b8c\u6210"
	case localEnabled && openListEnabled:
		result["message"] = "本地和 OpenList 备份完成"
	case localEnabled:
		result["message"] = "本地备份完成"
	default:
		result["message"] = "OpenList 备份完成"
	}
	a.backupEmitExportProgress("done", 100, result["message"].(string))
	return result, nil
}

const backupMaintenanceWaitTimeout = time.Minute

func (a *App) lockBackupMaintenance() error {
	return a.lockMaintenanceWithNotice(func() {
		a.backupEmitExportProgress("preparing", 0, "等待其他维护任务完成...")
	})
}

func (a *App) lockBackupImportMaintenance() error {
	return a.lockMaintenanceWithNotice(func() {
		a.backupEmitImportProgress("preparing", 0, "等待其他维护任务完成...")
	})
}

func (a *App) lockMaintenanceWithNotice(notice func()) error {
	return a.lockMaintenanceWithNoticeContext(context.Background(), notice)
}

func (a *App) lockMaintenanceWithNoticeContext(ctx context.Context, notice func()) error {
	if a == nil {
		return fmt.Errorf("应用未初始化")
	}
	startedAt := time.Now()
	waitingNotified := false
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		if a.maintenanceMu.TryLock() {
			return nil
		}
		if !waitingNotified && notice != nil {
			notice()
			waitingNotified = true
		}
		if time.Since(startedAt) >= backupMaintenanceWaitTimeout {
			return fmt.Errorf("已有维护任务正在执行，请稍后重试")
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(250 * time.Millisecond):
		}
	}
}

func backupProfileIDsFromInput(input map[string]string) ([]string, error) {
	raw := strings.TrimSpace(input["profileIds"])
	if raw == "" {
		return nil, nil
	}

	var profileIDs []string
	if err := json.Unmarshal([]byte(raw), &profileIDs); err != nil {
		return nil, fmt.Errorf("实例 ID 参数无效: %w", err)
	}
	profileIDs = normalizeProfilePackageIDs(profileIDs)
	if len(profileIDs) == 0 {
		return nil, fmt.Errorf("请选择要备份的实例")
	}
	return profileIDs, nil
}

func backupPackageDefaultName(profileOnly bool, profileNames []string, now time.Time) string {
	if profileOnly {
		return backupProfilePackageFileName(profileNames, now, false)
	}
	prefix := "ant-chrome-backup"
	return fmt.Sprintf("%s-%s.zip", prefix, now.Format("20060102-150405"))
}

func backupTemporaryPackageName(profileOnly bool, profileNames []string, now time.Time) string {
	if profileOnly {
		return backupProfilePackageFileName(profileNames, now, true)
	}
	prefix := "ant-chrome-backup"
	return fmt.Sprintf("%s-%s.zip", prefix, now.Format("20060102-150405.000000000"))
}

func backupDestinationFlag(input map[string]string, keys ...string) bool {
	for _, key := range keys {
		switch strings.ToLower(strings.TrimSpace(input[key])) {
		case "1", "true", "yes", "on":
			return true
		}
	}
	return false
}
