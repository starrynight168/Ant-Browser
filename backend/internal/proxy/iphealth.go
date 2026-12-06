package proxy

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"

	"ant-chrome/backend/internal/config"
)

const (
	DefaultIPHealthURL     = "https://my.ippure.com/v1/info"
	ipHealthIPWhoisURL     = "https://ipwho.is/"
	ipHealthIPWhoisSource  = "ipwhois"
	ipHealthTraceURL       = "https://www.cloudflare.com/cdn-cgi/trace"
	ipHealthTraceParser    = "cloudflare_trace"
	ipHealthPrimaryLimit   = 2 * time.Second
	ipHealthTotalLimit     = 5 * time.Second
	maxIPHealthResponseLen = 256 * 1024
)

var errIPHealthChallenge = errors.New("IP 检测接口要求浏览器验证")

type IPHealthConfig struct {
	URL     string
	Source  string
	Name    string
	Parser  string
	Timeout time.Duration
}

// FetchDefaultIPHealthInfo 使用传入的检测目标查询出口 IP 健康信息。
// 返回值为第三方接口原始 JSON（map 形式），不做本地评分计算。
func FetchDefaultIPHealthInfo(
	proxyId string,
	proxies []config.BrowserProxy,
	xrayMgr *XrayManager,
	singboxMgr *SingBoxManager,
) (map[string]interface{}, error) {
	return FetchIPHealthInfo(proxyId, proxies, xrayMgr, singboxMgr, nil, nil, config.BrowserConnectorXray, nil)
}

func FetchIPHealthInfo(
	proxyId string,
	proxies []config.BrowserProxy,
	xrayMgr *XrayManager,
	singboxMgr *SingBoxManager,
	clashMgr *ClashManager,
	mieruMgr *MieruManager,
	connectorType string,
	cfg *IPHealthConfig,
) (map[string]interface{}, error) {
	if cfg == nil {
		cfg = &IPHealthConfig{}
	}
	target := *cfg
	target.URL = strings.TrimSpace(target.URL)
	useDefaultTarget := target.URL == ""
	if useDefaultTarget {
		target.URL = DefaultIPHealthURL
	}
	if target.Timeout <= 0 {
		target.Timeout = 20 * time.Second
	}
	target.Source = resolveIPHealthSource(cfg, target.URL)
	target.Parser = resolveIPHealthParser(target.Parser)
	meta := ipHealthTargetMetadata(target)

	src := resolveProxyConfig("", proxies, proxyId)
	if src == "" {
		meta["error"] = "未找到代理配置"
		return meta, fmt.Errorf("未找到代理配置")
	}

	ctx, cancel := context.WithTimeout(context.Background(), ipHealthTotalLimit)
	defer cancel()
	client, releaseClient, err := buildIPHealthHTTPClient(ctx, src, proxyId, proxies, xrayMgr, singboxMgr, clashMgr, mieruMgr, connectorType, target.Timeout)
	if err != nil {
		meta["error"] = err.Error()
		return meta, fmt.Errorf("创建 IP 健康检测客户端失败（source=%s）: %w", target.Source, err)
	}
	defer func() { go releaseClient() }()

	return fetchIPHealthConcurrent(ctx, client, target, ipHealthPrimaryLimit)
}

func ipHealthTargetMetadata(target IPHealthConfig) map[string]interface{} {
	name := strings.TrimSpace(target.Name)
	if name == "" {
		switch target.Source {
		case "ip_health":
			name = "IPPure"
		case ipHealthIPWhoisSource:
			name = "IPWhois"
		case ipHealthTraceParser:
			name = "Cloudflare Trace"
		default:
			name = target.Source
		}
	}
	return map[string]interface{}{"_source": target.Source, "_sourceName": name, "_targetUrl": target.URL, "_parser": target.Parser}
}

func fetchIPHealthConcurrent(ctx context.Context, client *http.Client, target IPHealthConfig, preference time.Duration) (map[string]interface{}, error) {
	targets := []IPHealthConfig{target}
	for _, fallback := range []IPHealthConfig{
		{URL: DefaultIPHealthURL, Source: "ip_health", Name: "IPPure", Parser: "json"},
		{URL: ipHealthIPWhoisURL, Source: ipHealthIPWhoisSource, Name: "IPWhois", Parser: "json"},
		{URL: ipHealthTraceURL, Source: ipHealthTraceParser, Name: "Cloudflare Trace", Parser: ipHealthTraceParser},
	} {
		if !sameIPHealthURL(target.URL, fallback.URL) {
			targets = append(targets, fallback)
		}
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	type response struct {
		index int
		data  map[string]interface{}
		err   error
	}
	responses := make(chan response, len(targets))
	for i, candidate := range targets {
		go func(index int, candidate IPHealthConfig) {
			data, err := fetchIPHealthTarget(ctx, client, candidate)
			responses <- response{index: index, data: data, err: err}
		}(i, candidate)
	}
	timer := time.NewTimer(preference)
	defer timer.Stop()
	var backup map[string]interface{}
	primary := ipHealthTargetMetadata(target)
	var primaryErr error
	var failures []error
	primaryPending := true
	for remaining := len(targets); remaining > 0; {
		select {
		case item := <-responses:
			remaining--
			if item.index == 0 {
				primaryPending = false
				primary = item.data
				primaryErr = item.err
				if item.err == nil {
					return item.data, nil
				}
				if backup != nil {
					return backup, nil
				}
			} else if item.err == nil {
				if !primaryPending {
					return item.data, nil
				}
				if backup == nil {
					backup = item.data
				}
			} else {
				failures = append(failures, fmt.Errorf("%s：%w", targets[item.index].Source, item.err))
			}
		case <-timer.C:
			primaryPending = false
			if backup != nil {
				return backup, nil
			}
		case <-ctx.Done():
			if backup != nil {
				return backup, nil
			}
			failures = append(failures, ctx.Err())
			remaining = 0
		}
	}
	if primaryErr == nil {
		primaryErr = ctx.Err()
	}
	combined := fmt.Errorf("%s 查询失败：%v；其他检测接口均失败：%w", ipHealthTargetMetadata(target)["_sourceName"], primaryErr, errors.Join(failures...))
	primary["error"] = combined.Error()
	return primary, combined
}

func sameIPHealthURL(a, b string) bool {
	left, errLeft := url.Parse(strings.TrimSpace(a))
	right, errRight := url.Parse(strings.TrimSpace(b))
	if errLeft != nil || errRight != nil {
		return strings.EqualFold(strings.TrimRight(a, "/"), strings.TrimRight(b, "/"))
	}
	return strings.EqualFold(left.Scheme, right.Scheme) && strings.EqualFold(left.Host, right.Host) && strings.TrimRight(left.EscapedPath(), "/") == strings.TrimRight(right.EscapedPath(), "/") && left.RawQuery == right.RawQuery
}

func fetchIPHealthTarget(ctx context.Context, client *http.Client, target IPHealthConfig) (map[string]interface{}, error) {
	meta := ipHealthTargetMetadata(target)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, target.URL, nil)
	if err != nil {
		meta["error"] = err.Error()
		return meta, fmt.Errorf("创建 IP 健康检测请求失败（source=%s）: %w", target.Source, err)
	}
	if target.Parser == ipHealthTraceParser {
		req.Header.Set("Accept", "text/plain")
	} else {
		req.Header.Set("Accept", "application/json")
	}
	req.Header.Set("User-Agent", "AntChrome/1.0")

	resp, err := client.Do(req)
	if err != nil {
		meta["error"] = err.Error()
		return meta, fmt.Errorf("调用 IP 健康检测接口失败（source=%s）: %w", target.Source, err)
	}
	defer resp.Body.Close()

	if strings.EqualFold(strings.TrimSpace(resp.Header.Get("cf-mitigated")), "challenge") {
		meta["_statusCode"] = resp.StatusCode
		return meta, fmt.Errorf("%w（HTTP %d，source=%s）", errIPHealthChallenge, resp.StatusCode, target.Source)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxIPHealthResponseLen+1))
	if err != nil {
		meta["error"] = err.Error()
		return meta, fmt.Errorf("读取 IP 健康检测响应失败（source=%s）: %w", target.Source, err)
	}
	if len(body) > maxIPHealthResponseLen {
		return meta, fmt.Errorf("IP 健康检测响应过大（source=%s）", target.Source)
	}
	bodyText := strings.ToLower(strings.TrimSpace(string(body)))
	isHTML := strings.Contains(strings.ToLower(resp.Header.Get("Content-Type")), "text/html") ||
		strings.HasPrefix(bodyText, "<!doctype html") || strings.HasPrefix(bodyText, "<html")
	if isHTML && strings.Contains(bodyText, "<title>just a moment") {
		meta["_statusCode"] = resp.StatusCode
		return meta, fmt.Errorf("%w（HTTP %d，source=%s）", errIPHealthChallenge, resp.StatusCode, target.Source)
	}
	if isHTML {
		meta["_statusCode"] = resp.StatusCode
		return meta, fmt.Errorf("IP 检测接口返回了网页（HTTP %d，source=%s）", resp.StatusCode, target.Source)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		snippet := bodySnippet(body, 180)
		meta["error"] = fmt.Sprintf("HTTP %d", resp.StatusCode)
		meta["_statusCode"] = resp.StatusCode
		if snippet != "" {
			meta["_bodySnippet"] = snippet
			return meta, fmt.Errorf("IP 健康检测 HTTP %d（source=%s）: %s", resp.StatusCode, target.Source, snippet)
		}
		return meta, fmt.Errorf("IP 健康检测 HTTP %d（source=%s）", resp.StatusCode, target.Source)
	}

	result, err := parseIPHealthBody(body, target.Parser)
	if err == nil && net.ParseIP(mapString(result, "ip")) == nil {
		err = fmt.Errorf("响应缺少有效出口 IP")
	}
	if err != nil {
		snippet := bodySnippet(body, 180)
		meta["error"] = err.Error()
		if snippet != "" {
			meta["_bodySnippet"] = snippet
		}
		return meta, fmt.Errorf("IP 健康检测响应解析失败（source=%s, parser=%s）: %w", target.Source, target.Parser, err)
	}
	for key, value := range meta {
		result[key] = value
	}
	return result, nil
}

func parseIPHealthBody(body []byte, parser string) (map[string]interface{}, error) {
	if strings.EqualFold(strings.TrimSpace(parser), ipHealthTraceParser) {
		result := map[string]interface{}{}
		for _, line := range strings.Split(string(body), "\n") {
			key, value, ok := strings.Cut(strings.TrimSpace(line), "=")
			if ok && strings.TrimSpace(key) != "" {
				result[strings.TrimSpace(key)] = strings.TrimSpace(value)
			}
		}
		if net.ParseIP(mapString(result, "ip")) == nil {
			return nil, fmt.Errorf("Trace 响应缺少有效出口 IP")
		}
		return result, nil
	}
	var result map[string]interface{}
	if err := json.Unmarshal(body, &result); err != nil {
		return nil, err
	}
	if result == nil {
		return nil, fmt.Errorf("IP 检测接口没有返回 JSON 对象")
	}
	if success, exists := result["success"].(bool); exists && !success {
		message := mapString(result, "message")
		if message != "" {
			return nil, fmt.Errorf("IP 检测接口返回失败：%s", bodySnippet([]byte(message), 180))
		}
		return nil, fmt.Errorf("IP 检测接口返回失败")
	}
	return result, nil
}

func mapString(data map[string]interface{}, key string) string {
	value, ok := data[key]
	if !ok || value == nil {
		return ""
	}
	if text, ok := value.(string); ok {
		return text
	}
	return fmt.Sprint(value)
}

func buildIPHealthHTTPClient(
	ctx context.Context,
	src string,
	proxyId string,
	proxies []config.BrowserProxy,
	xrayMgr *XrayManager,
	singboxMgr *SingBoxManager,
	clashMgr *ClashManager,
	mieruMgr *MieruManager,
	connectorType string,
	timeout time.Duration,
) (*http.Client, func(), error) {
	type clientResult struct {
		client  *http.Client
		release func()
		err     error
	}
	results := make(chan clientResult, 1)
	go func() {
		client, release, err := buildProbeHTTPClientContext(ctx, src, proxyId, proxies, xrayMgr, singboxMgr, clashMgr, mieruMgr, connectorType, timeout)
		results <- clientResult{client, release, err}
	}()
	select {
	case result := <-results:
		return result.client, result.release, result.err
	case <-ctx.Done():
		go func() {
			if result := <-results; result.release != nil {
				result.release()
			}
		}()
		return nil, nil, ctx.Err()
	}
}

func resolveIPHealthSource(cfg *IPHealthConfig, targetURL string) string {
	if cfg != nil {
		if source := strings.TrimSpace(cfg.Source); source != "" {
			return source
		}
		if parser := strings.TrimSpace(cfg.Parser); parser != "" {
			return parser
		}
	}
	if DefaultIPHealthURL != "" && strings.EqualFold(strings.TrimSpace(targetURL), DefaultIPHealthURL) {
		return "ip_health"
	}
	if parsed, err := url.Parse(strings.TrimSpace(targetURL)); err == nil {
		if host := strings.ToLower(strings.TrimSpace(parsed.Hostname())); host != "" {
			return host
		}
	}
	return "ip_health"
}

func resolveIPHealthParser(parser string) string {
	normalized := strings.TrimSpace(parser)
	if normalized == "" {
		return "json"
	}
	return normalized
}

func bodySnippet(body []byte, max int) string {
	s := strings.TrimSpace(string(body))
	if len(s) <= max {
		return s
	}
	return s[:max] + "..."
}
