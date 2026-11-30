package proxy

import (
	"ant-chrome/backend/internal/config"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

func TestDirectProxyDiagnosticsUseNetworkWithoutProxy(t *testing.T) {
	var speedRequests, ipRequests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/latency":
			speedRequests.Add(1)
			w.WriteHeader(http.StatusNoContent)
		case "/ip":
			ipRequests.Add(1)
			_, _ = w.Write([]byte(`{"ip":"203.0.113.42"}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	const id = "__direct__"
	proxies := []config.BrowserProxy{{ProxyId: id, ProxyConfig: "direct://"}}
	for _, connector := range []string{config.BrowserConnectorXray, config.BrowserConnectorMihomo} {
		t.Run(connector, func(t *testing.T) {
			client, err := BuildProxyHTTPClient("direct://", id, proxies, nil, nil, nil, nil, connector, time.Second)
			if err != nil {
				t.Fatal(err)
			}
			transport, ok := client.Transport.(*http.Transport)
			if !ok || transport.Proxy != nil {
				t.Fatal("the direct client must bypass the environment proxy")
			}
			previousSpeed := speedRequests.Load()
			result := SpeedTestWithConnector(id, proxies, nil, nil, nil, nil, connector, &SpeedTestConfig{URLs: []string{server.URL + "/latency"}})
			if !result.Ok || result.Engine != "direct" || speedRequests.Load() <= previousSpeed {
				t.Fatalf("direct speed probe did not reach the target: %+v", result)
			}
			previousIP := ipRequests.Load()
			info, err := FetchIPHealthInfo(id, proxies, nil, nil, nil, nil, connector, &IPHealthConfig{URL: server.URL + "/ip"})
			if err != nil || info["ip"] != "203.0.113.42" || ipRequests.Load() <= previousIP {
				t.Fatalf("direct IP probe did not reach the target: %v, %v", info, err)
			}
		})
	}
}

func TestDoSpeedTestRequestMeasuresSecondWarmRequest(t *testing.T) {
	var headRequests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if request.Method != http.MethodHead {
			t.Errorf("method = %s, want HEAD", request.Method)
			return
		}
		if headRequests.Add(1) == 1 {
			// 第一次请求模拟冷连接（TCP/代理握手）耗时，其延迟不应被报告。
			time.Sleep(300 * time.Millisecond)
		}
		writer.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()

	latency, statusCode, err := doSpeedTestRequest(server.Client(), server.URL)
	if err != nil {
		t.Fatalf("doSpeedTestRequest returned error: %v", err)
	}
	if statusCode != http.StatusNoContent {
		t.Fatalf("status = %d, want %d", statusCode, http.StatusNoContent)
	}
	if headRequests.Load() != 2 {
		t.Fatalf("request count = %d, want 2 (warm-up + measured)", headRequests.Load())
	}
	if latency < 0 || latency >= 200 {
		t.Fatalf("latency = %d, want the second (warm) request below 200ms", latency)
	}
}

func TestDoSpeedTestRequestFallsBackToGETWhenHEADUnsupported(t *testing.T) {
	var headRequests atomic.Int32
	var getRequests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		switch request.Method {
		case http.MethodHead:
			headRequests.Add(1)
			writer.WriteHeader(http.StatusMethodNotAllowed)
		case http.MethodGet:
			getRequests.Add(1)
			writer.WriteHeader(http.StatusNoContent)
		default:
			t.Fatalf("unexpected method = %s", request.Method)
		}
	}))
	defer server.Close()

	_, statusCode, err := doSpeedTestRequest(server.Client(), server.URL)
	if err != nil {
		t.Fatalf("doSpeedTestRequest returned error: %v", err)
	}
	if statusCode != http.StatusNoContent {
		t.Fatalf("status = %d, want %d", statusCode, http.StatusNoContent)
	}
	if headRequests.Load() != 1 || getRequests.Load() != 1 {
		t.Fatalf("request counts = HEAD %d, GET %d; want HEAD 1, GET 1", headRequests.Load(), getRequests.Load())
	}
}

func TestDoSpeedTestRequestFallsBackToGETWhenHEADNotImplemented(t *testing.T) {
	var headRequests atomic.Int32
	var getRequests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		switch request.Method {
		case http.MethodHead:
			headRequests.Add(1)
			writer.WriteHeader(http.StatusNotImplemented)
		case http.MethodGet:
			getRequests.Add(1)
			writer.WriteHeader(http.StatusNoContent)
		default:
			t.Fatalf("unexpected method = %s", request.Method)
		}
	}))
	defer server.Close()

	_, statusCode, err := doSpeedTestRequest(server.Client(), server.URL)
	if err != nil {
		t.Fatalf("doSpeedTestRequest returned error: %v", err)
	}
	if statusCode != http.StatusNoContent {
		t.Fatalf("status = %d, want %d", statusCode, http.StatusNoContent)
	}
	if headRequests.Load() != 1 || getRequests.Load() != 1 {
		t.Fatalf("request counts = HEAD %d, GET %d; want HEAD 1, GET 1", headRequests.Load(), getRequests.Load())
	}
}
