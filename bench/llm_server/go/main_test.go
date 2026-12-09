package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

const prompt = `"messages":[{"role":"system","content":"test"},{"role":"user","content":"old"},{"role":"assistant","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{}"}}]},{"role":"tool","tool_call_id":"a","content":"out"},{"role":"user","content":"hello"}]`

func send(t *testing.T, server, method, path, body, key string) *http.Response {
	t.Helper()
	req, err := http.NewRequest(method, server+path, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	if key != "" {
		req.Header.Set("Authorization", "Bearer "+key)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { resp.Body.Close() })
	return resp
}

func TestFake(t *testing.T) {
	s := httptest.NewServer(handler(config{tokens: 2, apiKey: "secret"}))
	defer s.Close()
	cases := []struct {
		method, path, body, key string
		status                  int
		needle                  string
	}{
		{"GET", "/v1/models", "", "", 401, `"code":"invalid_api_key"`},
		{"GET", "/v1/models", "", "wrong", 401, `"code":"invalid_api_key"`},
		{"GET", "/v1/models", "", "secret", 200, `"id":"fake"`},
		{"POST", "/v1/chat/completions", `{`, "secret", 400, `"code":"invalid_request"`},
		{"POST", "/v1/chat/completions", `{"model":"fake"}`, "secret", 400, `"code":"invalid_request"`},
		{"POST", "/v1/chat/completions", `{"model":"other",` + prompt + `}`, "secret", 404, `"code":"model_not_found"`},
		{"POST", "/v1/chat/completions", `{"model":"fake","extra":{},"temperature":0.5,"max_tokens":1,` + prompt + `}`, "secret", 200, `"completion_tokens":1`},
		{"POST", "/v1/chat/completions", `{"model":"fake","messages":[{"role":"user","content":"call bash: echo hé"}]}`, "secret", 200, `"finish_reason":"tool_calls"`},
	}
	for _, c := range cases {
		r := send(t, s.URL, c.method, c.path, c.body, c.key)
		body, err := io.ReadAll(r.Body)
		if err != nil || r.StatusCode != c.status || !strings.Contains(string(body), c.needle) {
			t.Fatalf("%+v: %d %s %v", c, r.StatusCode, body, err)
		}
	}
}

func TestProxy(t *testing.T) {
	stopped := make(chan struct{}, 1)
	fake := handler(config{tokens: 2, interval: 200 * time.Millisecond})
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fake.ServeHTTP(w, r)
		if r.Context().Err() != nil {
			stopped <- struct{}{}
		}
	}))
	defer up.Close()
	base, _ := url.Parse(up.URL)
	s := httptest.NewServer(handler(config{upstream: base}))
	defer s.Close()
	for _, tool := range []bool{false, true} {
		text := "hello"
		if tool {
			text = "call bash: echo hé"
		}
		body := fmt.Sprintf(`{"model":"fake","stream":true,"messages":[{"role":"user","content":%q}]}`, text)
		r := send(t, s.URL, "POST", "/v1/chat/completions", body, "")
		if r.StatusCode != 200 || r.Header.Get("Content-Type") != "text/event-stream" {
			t.Fatal(r.Status, r.Header)
		}
		lines := bufio.NewReader(r.Body)
		var arguments strings.Builder
		n := 0
		for {
			line, err := lines.ReadString('\n')
			if err != nil {
				t.Fatal(err)
			}
			blank, err := lines.ReadString('\n')
			if blank != "\n" || err != nil {
				t.Fatalf("missing event separator: %q %v", blank, err)
			}
			if line == "data: [DONE]\n" {
				break
			}
			var chunk struct {
				Choices []struct {
					Delta struct {
						ToolCalls []struct{ Function struct{ Arguments string } } `json:"tool_calls"`
					}
				}
			}
			if !strings.HasPrefix(line, "data: ") || json.Unmarshal([]byte(line[6:]), &chunk) != nil || len(chunk.Choices) != 1 {
				t.Fatal(line)
			}
			for _, part := range chunk.Choices[0].Delta.ToolCalls {
				arguments.WriteString(part.Function.Arguments)
			}
			n++
			if !tool {
				break
			}
		}
		r.Body.Close()
		if tool {
			if n != 6 || arguments.String() != `{"command":"echo hé"}` {
				t.Fatal(n, arguments.String())
			}
		} else {
			select {
			case <-stopped:
			case <-time.After(2 * time.Second):
				t.Fatal("upstream not canceled")
			}
		}
	}
}
