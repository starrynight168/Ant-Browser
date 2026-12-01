package backend

import (
	"ant-chrome/backend/internal/backup/channels"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type backupRemoteDeleter interface {
	DeleteBackupFile(context.Context, string) error
}

func (a *App) BackupDelete(channel, fileName string, metadataOrphan, hasMetadata bool) (map[string]interface{}, error) {
	name, err := normalizeRemoteBackupRestoreName(fileName)
	if err != nil || strings.ContainsAny(name, `:*?"<>|`) {
		return nil, fmt.Errorf("备份文件名无效")
	}
	if err := a.lockMaintenanceWithNotice(nil); err != nil {
		return nil, err
	}
	defer a.maintenanceMu.Unlock()

	metadataName := backupMetadataPath(name)
	message := "备份已删除"
	if channel == "local" {
		if a.config == nil || strings.TrimSpace(a.config.Backup.LocalDirectory) == "" {
			return nil, fmt.Errorf("尚未设置本地备份目录")
		}
		root := a.resolveAppPath(a.config.Backup.LocalDirectory)
		zipPath := filepath.Join(root, name)
		metadataPath := filepath.Join(root, metadataName)
		_, metadataErr := readBackupMetadataForFile(metadataPath, name)
		if metadataOrphan {
			if metadataErr != nil {
				return nil, fmt.Errorf("无法确认备份元数据：%w", metadataErr)
			}
			if err := removeRegularBackupFile(metadataPath); err != nil {
				return nil, err
			}
			return map[string]interface{}{"message": "备份元数据已删除"}, nil
		}
		if err := removeRegularBackupFile(zipPath); err != nil {
			return nil, err
		}
		if metadataErr == nil {
			if err := removeRegularBackupFile(metadataPath); err != nil {
				message += fmt.Sprintf("，元数据删除失败：%v", err)
			}
		}
		return map[string]interface{}{"message": message}, nil
	}

	var client channels.Client
	switch channel {
	case "openlist":
		client, err = a.backupOpenListClient(nil)
	case "s3":
		client, err = a.backupS3Client(nil)
	default:
		return nil, fmt.Errorf("无效的备份位置")
	}
	if err != nil {
		return nil, err
	}
	deleter, ok := client.(backupRemoteDeleter)
	if !ok {
		return nil, fmt.Errorf("当前备份位置无法删除文件")
	}
	metadataVerified := hasMetadata
	if !metadataVerified {
		temp, tempErr := os.MkdirTemp("", "ant-backup-delete-")
		if tempErr == nil {
			defer os.RemoveAll(temp)
			path := filepath.Join(temp, "metadata.json")
			metadataCtx, metadataCancel := a.backupRemoteContext(backupRemoteHistoryMetadataTimeout)
			downloadErr := client.DownloadMetadata(metadataCtx, metadataName, path)
			metadataCancel()
			if downloadErr == nil {
				_, tempErr = readBackupMetadataForFile(path, name)
				metadataVerified = tempErr == nil
			}
		}
	}
	ctx, cancel := a.backupRemoteContext(time.Minute)
	defer cancel()
	if err := deleter.DeleteBackupFile(ctx, name); err != nil {
		return nil, err
	}
	if metadataVerified {
		if err := deleter.DeleteBackupFile(ctx, metadataName); err != nil {
			message += fmt.Sprintf("，元数据删除失败：%v", err)
		}
	} else {
		message += "，未能确认远程元数据，请检查是否有残留文件"
	}
	return map[string]interface{}{"message": message}, nil
}

func removeRegularBackupFile(path string) error {
	info, err := os.Lstat(path)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("该路径不指向普通备份文件")
	}
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("删除本地备份失败：%w", err)
	}
	return nil
}
