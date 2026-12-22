package backend

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"runtime"
	"time"
)

func (a *App) CoreHostPlatform() map[string]string {
	return map[string]string{"os": runtime.GOOS, "arch": runtime.GOARCH}
}

func (a *App) CoreRecommendationRelease() (map[string]interface{}, error) {
	req, err := http.NewRequest(http.MethodGet, "https://api.github.com/repos/adryfish/fingerprint-chromium/releases/latest", nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "AntBrowser")
	resp, err := (&http.Client{Timeout: 15 * time.Second}).Do(req)
	if err != nil {
		return nil, fmt.Errorf("获取内核发布信息失败: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("获取内核发布信息失败: HTTP %d", resp.StatusCode)
	}
	var release map[string]interface{}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 2<<20)).Decode(&release); err != nil {
		return nil, fmt.Errorf("解析内核发布信息失败: %w", err)
	}
	return release, nil
}
