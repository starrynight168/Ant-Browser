package backend

import (
	"ant-chrome/backend/internal/backup"
	"archive/zip"
	"context"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"
)

func backupWritePackageZip(zipPath string, scope backup.Scope, manifest backup.Manifest, emitProgress func(phase string, progress int, message string, meta *backupProgressMeta)) (int, int, int, error) {
	return backupWritePackageZipWithContext(context.Background(), zipPath, scope, manifest, emitProgress)
}

func backupWritePackageZipWithContext(ctx context.Context, zipPath string, scope backup.Scope, manifest backup.Manifest, emitProgress func(phase string, progress int, message string, meta *backupProgressMeta)) (int, int, int, error) {
	emit := func(phase string, progress int, message string, meta *backupProgressMeta) {
		if emitProgress != nil {
			emitProgress(phase, progress, message, meta)
		}
	}
	if err := os.MkdirAll(filepath.Dir(zipPath), 0755); err != nil {
		return 0, 0, 0, fmt.Errorf("创建导出目录失败: %w", err)
	}
	if err := ctx.Err(); err != nil {
		return 0, 0, 0, err
	}
	emit("preparing", 0, "正在创建备份文件", nil)

	tmpPath := zipPath + ".tmp"
	f, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return 0, 0, 0, fmt.Errorf("创建导出文件失败: %w", err)
	}
	w := zip.NewWriter(f)

	includedEntries := 0
	skippedEntries := 0
	fileCount := 0
	metadataPath := backupMetadataPath(zipPath)

	writeErr := func() error {
		totalEntries := len(scope.Entries)
		if totalEntries == 0 {
			emit("preparing", 0, "没有可打包的组件", nil)
		}
		for i, entry := range scope.Entries {
			if err := ctx.Err(); err != nil {
				return err
			}
			meta := &backupProgressMeta{
				ComponentID:   entry.ID,
				ComponentName: backupResolveEntryComponentName(entry),
				EntryIndex:    i + 1,
				EntryTotal:    totalEntries,
			}
			startProgress := i * 100 / totalEntries
			endProgress := (i + 1) * 100 / totalEntries
			emit("packing", startProgress, "正在扫描文件", meta)

			info, err := os.Stat(entry.SourcePath)
			if err != nil {
				if os.IsNotExist(err) && !entry.Required {
					skippedEntries++
					emit("packing", endProgress, "已跳过（源路径不存在）", meta)
					continue
				}
				return fmt.Errorf("读取导出源失败(%s): %w", entry.ID, err)
			}
			entryAddedFiles := 0
			entryStats := newBackupArchiveStats()
			if info.IsDir() {
				entrySize, err := backupArchiveDirectorySize(ctx, entry.SourcePath, zipPath, metadataPath)
				if err != nil {
					return fmt.Errorf("扫描备份目录失败(%s): %w", entry.ID, err)
				}
				entryStats, err = backupZipAddDir(ctx, w, entry.SourcePath, entry.ArchivePath, zipPath, metadataPath, backupPackingProgress(entrySize, startProgress, endProgress, meta, emit))
				if err != nil {
					return fmt.Errorf("写入目录失败(%s): %w", entry.ID, err)
				}
				fileCount += entryStats.fileCount
				entryAddedFiles = entryStats.fileCount
			} else {
				if backupSamePath(entry.SourcePath, zipPath) || backupSamePath(entry.SourcePath, zipPath+".tmp") || backupSamePath(entry.SourcePath, metadataPath) || backupSamePath(entry.SourcePath, metadataPath+".tmp") {
					skippedEntries++
					emit("packing", endProgress, "已跳过（备份文件本身）", meta)
					continue
				}
				progress := backupPackingProgress(info.Size(), startProgress, endProgress, meta, emit)
				if err := backupZipAddFile(ctx, w, entry.SourcePath, strings.TrimSuffix(entry.ArchivePath, "/"), &entryStats, progress); err != nil {
					return fmt.Errorf("写入文件失败(%s): %w", entry.ID, err)
				}
				fileCount++
				entryAddedFiles = 1
			}
			for i := range manifest.Entries {
				if manifest.Entries[i].ID != entry.ID {
					continue
				}
				manifest.Entries[i].FileCount = entryStats.fileCount
				manifest.Entries[i].ByteSize = entryStats.byteSize
				manifest.Entries[i].SHA256 = entryStats.sha256()
				break
			}
			includedEntries++
			emit("packing", endProgress, fmt.Sprintf("已打包 %d 个文件", entryAddedFiles), meta)
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		emit("finalizing", 0, "正在写入备份清单", nil)
		manifestData, err := json.MarshalIndent(manifest, "", "  ")
		if err != nil {
			return err
		}
		mw, err := w.Create("manifest.json")
		if err != nil {
			return err
		}
		if _, err := mw.Write(manifestData); err != nil {
			return err
		}
		fileCount++
		return nil
	}()

	closeErr := w.Close()
	fileCloseErr := f.Close()
	if writeErr != nil {
		_ = os.Remove(tmpPath)
		return 0, 0, 0, writeErr
	}
	if closeErr != nil {
		emit("error", 100, closeErr.Error(), nil)
		_ = os.Remove(tmpPath)
		return 0, 0, 0, closeErr
	}
	if fileCloseErr != nil {
		emit("error", 100, fileCloseErr.Error(), nil)
		_ = os.Remove(tmpPath)
		return 0, 0, 0, fileCloseErr
	}
	if err := ctx.Err(); err != nil {
		_ = os.Remove(tmpPath)
		return 0, 0, 0, err
	}
	if err := os.Rename(tmpPath, zipPath); err != nil {
		emit("error", 100, err.Error(), nil)
		_ = os.Remove(tmpPath)
		return 0, 0, 0, fmt.Errorf("写入导出文件失败: %w", err)
	}
	if _, err := backupWriteMetadata(zipPath, manifest, includedEntries, skippedEntries); err != nil {
		emit("warning", 100, fmt.Sprintf("备份文件已生成，但元数据文件写入失败：%v", err), nil)
	}
	return includedEntries, skippedEntries, fileCount, nil
}

func backupPackingProgress(size int64, start, end int, meta *backupProgressMeta, emit func(string, int, string, *backupProgressMeta)) func(int64) {
	var last time.Time
	return func(read int64) {
		now := time.Now()
		if now.Sub(last) < 500*time.Millisecond {
			return
		}
		last = now
		progress := start
		if size > 0 && end > start {
			progress += min(end-start-1, int(float64(min(read, size))/float64(size)*float64(end-start)))
		}
		emit("packing", progress, fmt.Sprintf("已读取 %s / %s", formatBackupFileSize(read), formatBackupFileSize(max(size, read))), meta)
	}
}

func backupArchiveDirectorySize(ctx context.Context, root, zipPath, metadataPath string) (int64, error) {
	var size int64
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		if !entry.Type().IsRegular() || backupArchiveFileExcluded(path, zipPath, metadataPath) {
			return nil
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		size += info.Size()
		return nil
	})
	return size, err
}

func backupArchiveFileExcluded(path, zipPath, metadataPath string) bool {
	return backupSamePath(path, zipPath) || backupSamePath(path, zipPath+".tmp") || backupSamePath(path, metadataPath) || backupSamePath(path, metadataPath+".tmp")
}

func backupZipAddDir(ctx context.Context, w *zip.Writer, srcDir, archiveBase, outputZipPath, outputMetadataPath string, progress func(int64)) (backupArchiveStats, error) {
	base := strings.TrimSuffix(filepath.ToSlash(strings.TrimSpace(archiveBase)), "/")
	if base == "" {
		return backupArchiveStats{}, fmt.Errorf("archive base 不能为空")
	}
	stats := newBackupArchiveStats()
	if _, err := w.Create(base + "/"); err != nil {
		return backupArchiveStats{}, err
	}
	err := filepath.WalkDir(srcDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		if backupArchiveFileExcluded(path, outputZipPath, outputMetadataPath) {
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		rel, err := filepath.Rel(srcDir, path)
		if err != nil {
			return err
		}
		if rel == "." {
			return nil
		}
		rel = filepath.ToSlash(rel)
		targetName := base + "/" + rel
		if d.IsDir() {
			_, err := w.Create(strings.TrimSuffix(targetName, "/") + "/")
			return err
		}
		if err := backupZipAddFile(ctx, w, path, targetName, &stats, progress); err != nil {
			return err
		}
		return nil
	})
	return stats, err
}

func backupZipAddFile(ctx context.Context, w *zip.Writer, srcFile, archivePath string, stats *backupArchiveStats, progress func(int64)) error {
	info, err := os.Stat(srcFile)
	if err != nil {
		return err
	}
	if info.IsDir() {
		return fmt.Errorf("不支持将目录按文件写入: %s", srcFile)
	}
	header, err := zip.FileInfoHeader(info)
	if err != nil {
		return err
	}
	header.Name = strings.TrimPrefix(filepath.ToSlash(strings.TrimSpace(archivePath)), "/")
	header.Method = zip.Deflate
	if header.Name == "" {
		return fmt.Errorf("archivePath 不能为空")
	}
	writer, err := w.CreateHeader(header)
	if err != nil {
		return err
	}
	if stats == nil {
		return fmt.Errorf("备份条目统计器不能为空")
	}
	return stats.addFileWithProgress(ctx, header.Name, srcFile, writer, func(bytesWritten int64) {
		if progress != nil {
			progress(stats.byteSize + bytesWritten)
		}
	})
}
