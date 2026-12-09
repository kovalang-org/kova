package main

import (
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"math"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strings"
	"time"
	"unicode/utf8"
)

const model = "fake"
const bodyLimit = 1 << 20

var words = [...]string{" ember", " fern", " slate", " cloud", " shore", " dawn", " frost", " moss"}

type config struct {
	tokens   int
	interval time.Duration
	apiKey   string
	upstream *url.URL
}

type message struct {
	Role       string  `json:"role"`
	Content    *string `json:"content"`
	ToolCalls  *[]call `json:"tool_calls"`
	ToolCallID *string `json:"tool_call_id"`
}

type call struct {
	ID       *string `json:"id"`
	Type     *string `json:"type"`
	Function *struct {
		Name      *string `json:"name"`
		Arguments *string `json:"arguments"`
	} `json:"function"`
}

type incoming struct {
	Model       string          `json:"model"`
	Messages    []message       `json:"messages"`
	Stream      json.RawMessage `json:"stream"`
	MaxTokens   *float64        `json:"max_tokens"`
	Temperature *float64        `json:"temperature"`
}

type obj = map[string]any

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(encode(value))
}

func encode(value any) []byte {
	var b bytes.Buffer
	e := json.NewEncoder(&b)
	e.SetEscapeHTML(false)
	if err := e.Encode(value); err != nil {
		panic(err)
	}
	return bytes.TrimSuffix(b.Bytes(), []byte("\n"))
}

func problem(w http.ResponseWriter, status int, message, kind, code string) {
	writeJSON(w, status, obj{"error": obj{"message": message, "type": kind, "code": code}})
}

func invalid(w http.ResponseWriter) {
	problem(w, 400, "Invalid chat request", "invalid_request_error", "invalid_request")
}

func handler(c config) http.Handler {
	var proxy *httputil.ReverseProxy
	if c.upstream != nil {
		proxy = &httputil.ReverseProxy{
			Rewrite: func(r *httputil.ProxyRequest) { r.SetURL(c.upstream) },
			ErrorHandler: func(w http.ResponseWriter, _ *http.Request, _ error) {
				problem(w, 502, "Upstream unavailable", "server_error", "bad_gateway")
			},
		}
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if proxy == nil && !(r.Method == "GET" && r.URL.Path == "/v1/models" || r.Method == "POST" && r.URL.Path == "/v1/chat/completions") {
			w.WriteHeader(404)
			return
		}
		if c.apiKey != "" && r.Header.Get("Authorization") != "Bearer "+c.apiKey {
			problem(w, 401, "Invalid or missing API key", "invalid_request_error", "invalid_api_key")
			return
		}
		if proxy != nil {
			body, err := readBody(w, r)
			if err != nil {
				invalid(w)
				return
			}
			r.Body = http.NoBody
			if len(body) > 0 {
				r.Body = io.NopCloser(bytes.NewReader(body))
			}
			r.ContentLength = int64(len(body))
			r.TransferEncoding = nil
			proxy.ServeHTTP(w, r)
		} else if r.Method == "GET" {
			writeJSON(w, 200, obj{"object": "list", "data": []obj{{"id": model, "object": "model", "created": 0, "owned_by": "local"}}})
		} else {
			chat(w, r, c)
		}
	})
}

func lastUser(in incoming) *string {
	var last *string
	for _, m := range in.Messages {
		if m.ToolCalls != nil {
			for _, t := range *m.ToolCalls {
				if t.ID == nil || t.Type == nil || t.Function == nil || t.Function.Name == nil || t.Function.Arguments == nil {
					return nil
				}
			}
		}
		switch m.Role {
		case "user", "system":
			if m.Content == nil {
				return nil
			}
			if m.Role == "user" {
				last = m.Content
			}
		case "assistant":
			if m.Content == nil && m.ToolCalls == nil {
				return nil
			}
		case "tool":
			if m.Content == nil || m.ToolCallID == nil {
				return nil
			}
		default:
			return nil
		}
	}
	return last
}

func hash(s string) uint32 {
	h := uint32(2166136261)
	for i := 0; i < len(s); i++ {
		h = (h ^ uint32(s[i])) * 16777619
	}
	return h
}

func token(key uint32, i int) string { return words[((key>>((i%8)*4))+uint32(i%8))%8] }

func pause(ctx context.Context, d time.Duration) bool {
	if d == 0 {
		return ctx.Err() == nil
	}
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-t.C:
		return true
	case <-ctx.Done():
		return false
	}
}

func readBody(w http.ResponseWriter, r *http.Request) ([]byte, error) {
	return io.ReadAll(http.MaxBytesReader(w, r.Body, bodyLimit))
}

func chat(w http.ResponseWriter, r *http.Request, c config) {
	var in incoming
	body, err := readBody(w, r)
	if err != nil || !utf8.Valid(body) || json.Unmarshal(body, &in) != nil || in.Model == "" {
		invalid(w)
		return
	}
	streaming := string(in.Stream) == "true"
	if !streaming && in.Stream != nil && string(in.Stream) != "false" {
		invalid(w)
		return
	}
	count := c.tokens
	if n := in.MaxTokens; n != nil {
		if *n < 0 || *n > 9007199254740991 || *n != math.Trunc(*n) {
			invalid(w)
			return
		}
		count = min(count, int(*n))
	}
	prompt := lastUser(in)
	if prompt == nil {
		invalid(w)
		return
	}
	if in.Model != model {
		problem(w, 404, "Unknown model", "invalid_request_error", "model_not_found")
		return
	}
	key := hash(*prompt)
	id := fmt.Sprintf("chatcmpl-%d", key)
	args := ""
	if command, tool := strings.CutPrefix(*prompt, "call bash:"); tool {
		args = string(encode(obj{"command": strings.Trim(command, " \t\r\n\v\f")}))
	}
	if streaming {
		stream(w, r.Context(), id, key, count, args, c.interval)
		return
	}
	answer := obj{"role": "assistant"}
	reason := "stop"
	if args != "" {
		if !pause(r.Context(), c.interval) {
			return
		}
		answer["content"] = nil
		answer["tool_calls"] = []obj{{"id": "call_0", "type": "function", "function": obj{"name": "bash", "arguments": args}}}
		reason, count = "tool_calls", 1
	} else {
		var text strings.Builder
		for i := 0; i < count; i++ {
			if i > 0 && !pause(r.Context(), c.interval) {
				return
			}
			text.WriteString(token(key, i))
		}
		answer["content"] = text.String()
	}
	writeJSON(w, 200, obj{"id": id, "object": "chat.completion", "created": 0, "model": model,
		"choices": []obj{{"index": 0, "message": answer, "finish_reason": reason}},
		"usage":   obj{"prompt_tokens": len(*prompt), "completion_tokens": count, "total_tokens": len(*prompt) + count}})
}

func stream(w http.ResponseWriter, ctx context.Context, id string, key uint32, count int, args string, interval time.Duration) {
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	control := http.NewResponseController(w)
	event := func(delta obj, reason any) bool {
		chunk := obj{"id": id, "object": "chat.completion.chunk", "created": 0, "model": model,
			"choices": []obj{{"index": 0, "delta": delta, "finish_reason": reason}}}
		_, err := fmt.Fprintf(w, "data: %s\n\n", encode(chunk))
		return err == nil && control.Flush() == nil
	}
	if !event(obj{"role": "assistant"}, nil) {
		return
	}
	reason := "stop"
	if args != "" {
		for i, part := range []string{"{", `"command":`, args[11 : len(args)-1], "}"} {
			if i > 0 && !pause(ctx, interval) {
				return
			}
			function := obj{"arguments": part}
			tool := obj{"index": 0, "function": function}
			if i == 0 {
				function["name"], tool["id"], tool["type"] = "bash", "call_0", "function"
			}
			if !event(obj{"tool_calls": []obj{tool}}, nil) {
				return
			}
		}
		reason = "tool_calls"
	} else {
		for i := 0; i < count; i++ {
			if i > 0 && !pause(ctx, interval) {
				return
			}
			if !event(obj{"content": token(key, i)}, nil) {
				return
			}
		}
	}
	if event(obj{}, reason) {
		_, _ = io.WriteString(w, "data: [DONE]\n\n")
		_ = control.Flush()
	}
}

func main() {
	listen := flag.String("listen", "127.0.0.1:8080", "listen address")
	tokens := flag.Int("tokens", 16, "tokens per reply")
	ms := flag.Int64("interval-ms", 0, "milliseconds between tokens")
	apiKey := flag.String("api-key", "", "required bearer key")
	raw := flag.String("upstream", "", "upstream base URL")
	flag.Parse()
	c := config{tokens: *tokens, interval: time.Duration(*ms) * time.Millisecond, apiKey: *apiKey}
	if *tokens < 0 || *ms < 0 || *ms > 4294967295 || flag.NArg() != 0 {
		log.Fatal("invalid arguments")
	}
	if *raw != "" {
		u, err := url.Parse(strings.TrimSuffix(*raw, "/"))
		if err != nil || u.Host == "" || (u.Scheme != "http" && u.Scheme != "https") {
			log.Fatal("invalid upstream URL")
		}
		c.upstream = u
	}
	l, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Fatal(err)
	}
	fmt.Printf("listening %d\n", l.Addr().(*net.TCPAddr).Port)
	srv := &http.Server{Handler: handler(c), ReadHeaderTimeout: 10 * time.Second}
	log.Fatal(srv.Serve(l))
}
