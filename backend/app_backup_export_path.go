package backend

import (
	"ant-chrome/backend/internal/backup"
	"context"
	"fmt"
	"strings"
	"time"
)

func (a *App) backupExportPackageToPath(savePath string) (map[string]interface{}, error) {
	return a.backupExportPackageWithContext(context.Background(), savePath)
}

func (a *App) backupExportPackageWithContext(ctx context.Context, savePath string) (map[string]interface{}, error) {
	if strings.TrimSpace(savePath) == `` {
		return nil, fmt.Errorf(`backup export path is empty`)
	}
	a.backupEmitExportProgress(`starting`, 0, `正在检查运行中的实例`)
	if runningNames := a.backupRunningProfileNames(); len(runningNames) > 0 {
		message := fmt.Sprintf(`stop running profiles before export: %s`, strings.Join(runningNames, `, `))
		a.backupEmitExportProgress(`error`, 100, message)
		return nil, fmt.Errorf(`%s`, message)
	}
	a.backupEmitExportProgress(`preparing`, 8, `正在收集备份范围`)
	if err := a.backupCheckpointSQLiteWAL(); err != nil {
		a.backupEmitExportProgress(`error`, 100, fmt.Sprintf(`backup export failed: %v`, err))
		return nil, err
	}

	scope, err := a.backupBuildScope()
	if err != nil {
		a.backupEmitExportProgress(`error`, 100, fmt.Sprintf(`backup export failed: %v`, err))
		return nil, err
	}
	manifest := backup.BuildManifest(scope, a.appName(), a.appVersion(), time.Now())
	includedEntries, skippedEntries, fileCount, err := backupWritePackageZipWithContext(ctx, savePath, scope, manifest, a.backupEmitExportProgressMeta)
	if err != nil {
		if ctx.Err() == nil {
			a.backupEmitExportProgress(`error`, 100, fmt.Sprintf(`备份失败：%v`, err))
		}
		return nil, err
	}

	return map[string]interface{}{
		`cancelled`:              false,
		`zipPath`:                savePath,
		`includedEntries`:        includedEntries,
		`skippedEntries`:         skippedEntries,
		`fileCount`:              fileCount,
		`portableSessionWarning`: `全量备份不会迁移跨电脑登录态；如需保留登录 Cookie，请选择实例备份并设置登录态迁移密码。`,
		`message`:                `backup export complete`,
	}, nil
}

func (a *App) backupExportProfilePackageToPath(savePath string, profileIDs []string, portableSessionPasswords ...string) (map[string]interface{}, error) {
	password := ""
	if len(portableSessionPasswords) > 0 {
		password = portableSessionPasswords[0]
	}
	return a.backupExportProfilePackageWithContext(context.Background(), savePath, profileIDs, password)
}

func (a *App) backupExportProfilePackageWithContext(ctx context.Context, savePath string, profileIDs []string, portableSessionPassword string) (map[string]interface{}, error) {
	if strings.TrimSpace(savePath) == `` {
		return nil, fmt.Errorf(`backup export path is empty`)
	}
	ids := normalizeProfilePackageIDs(profileIDs)
	if len(ids) == 0 {
		return nil, fmt.Errorf(`请选择要备份的实例`)
	}

	a.backupEmitExportProgress(`starting`, 0, `正在检查选中的实例...`)
	profiles, err := a.collectProfilesForPackage(ids)
	if err != nil {
		a.backupEmitExportProgress(`error`, 100, fmt.Sprintf(`实例备份失败: %v`, err))
		return nil, err
	}
	a.backupEmitExportProgress(`preparing`, 10, fmt.Sprintf(`正在准备 %d 个实例...`, len(profiles)))
	fileCount, portableSessionProfileCount, err := a.writeProfilePackageWithContext(ctx, savePath, profiles, portableSessionPassword, a.backupEmitExportProgressMeta)
	if err != nil {
		if ctx.Err() == nil {
			a.backupEmitExportProgress(`error`, 100, fmt.Sprintf(`实例备份失败: %v`, err))
		}
		return nil, err
	}
	result := map[string]interface{}{
		`cancelled`:                   false,
		`zipPath`:                     savePath,
		`profileCount`:                len(profiles),
		`profileNames`:                profilePackageProfileNames(profiles),
		`fileCount`:                   fileCount,
		`packageType`:                 `profile`,
		`portableSessionProfileCount`: portableSessionProfileCount,
		`message`:                     `实例备份完成`,
	}
	if portableSessionPassword == "" {
		result[`portableSessionWarning`] = `未迁移跨电脑登录态；如需保留登录 Cookie，请使用登录态迁移密码备份。`
	}
	return result, nil
}
