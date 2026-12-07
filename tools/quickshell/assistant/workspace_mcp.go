package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os/exec"
	"strings"
	"sync"
	"time"
)

const (
	calendarAPIDefaultBase = "https://www.googleapis.com/calendar/v3"
	tasksAPIDefaultBase    = "https://tasks.googleapis.com/tasks/v1"
	workspaceMaxResponse   = 40 << 20 // 40 MiB (covers base64-encoded 25 MiB Gmail attachments)
)

type workspaceService struct {
	name         string
	defaultBase  string
	instructions string
}

var workspaceServices = map[string]workspaceService{
	"gmail": {
		name:         "gmail",
		defaultBase:  gmailAPIDefaultBase,
		instructions: "Direct Gmail REST MCP bridge using the authenticated Google account. Prefer search_threads followed by get_thread/get_message for reading emails, and create_draft before send_message unless explicitly asked to send.",
	},
	"calendar": {
		name:         "calendar",
		defaultBase:  calendarAPIDefaultBase,
		instructions: "Direct Google Calendar REST MCP bridge using the authenticated Google account. Use list_calendars to discover shared/secondary calendar IDs (such as family or partner calendars) before querying them with list_events or search_events.",
	},
	"tasks": {
		name:         "tasks",
		defaultBase:  tasksAPIDefaultBase,
		instructions: "Direct Google Tasks REST MCP bridge using the authenticated Google account. list_tasks without taskListId returns tasks across all task lists.",
	},
	"beeper": {
		name:         "beeper",
		defaultBase:  beeperAPIDefaultBase,
		instructions: "Beeper Desktop messages (WhatsApp, Messenger, Instagram, Telegram, SMS…). Use search_chats to find the chat, then list_messages or search_messages. send_message needs the chat title returned by search_chats.",
	},
}

// googleCredentials is the « Desktop app » OAuth client and its refresh token,
// stored together in the GNOME keyring by `quickshell-workspace-mcp login`.
type googleCredentials struct {
	ClientID     string `json:"client_id"`
	ClientSecret string `json:"client_secret"`
	RefreshToken string `json:"refresh_token"`
}

var googleSecretAttributes = []string{"application", "quickshell-assistant", "service", "google-oauth"}

func loadGoogleCredentials(ctx context.Context) (googleCredentials, error) {
	var creds googleCredentials
	raw, err := exec.CommandContext(ctx, "secret-tool", append([]string{"lookup"}, googleSecretAttributes...)...).Output()
	if err != nil || json.Unmarshal(raw, &creds) != nil || creds.ClientID == "" || creds.RefreshToken == "" {
		return creds, errors.New("Google account not connected. Run: quickshell-workspace-mcp login CLIENT.json")
	}
	return creds, nil
}

type workspaceMCPServer struct {
	mu      sync.Mutex
	service workspaceService
	// credentials replaces the keyring lookup in tests.
	credentials  func(context.Context) (googleCredentials, error)
	tokenURL     string
	cachedToken  string
	cachedExpiry time.Time
	apiBase      string
	httpClient   *http.Client
	now          func() time.Time
	// readToken replaces the keyring lookup of the Beeper token in tests.
	readToken func(context.Context) (string, error)
	// panelDraft replaces the Messages panel (IPC and saved drafts) in tests.
	panelDraft func(ctx context.Context, chatID, request string) (string, error)
}

func newWorkspaceMCPServer(serviceName string) (*workspaceMCPServer, error) {
	svc, ok := workspaceServices[strings.ToLower(strings.TrimSpace(serviceName))]
	if !ok {
		return nil, fmt.Errorf("unknown workspace MCP service %q (expected gmail, calendar, tasks, or beeper)", serviceName)
	}
	apiBase := svc.defaultBase
	if svc.name == "beeper" {
		apiBase = beeperBase()
	}
	return &workspaceMCPServer{
		service:     svc,
		credentials: loadGoogleCredentials,
		tokenURL:    googleTokenEndpoint,
		apiBase:     apiBase,
		httpClient:  &http.Client{Timeout: 60 * time.Second},
		now:         time.Now,
	}, nil
}

func serveWorkspaceMCP(ctx context.Context, serviceName string, in io.Reader, out io.Writer) error {
	srv, err := newWorkspaceMCPServer(serviceName)
	if err != nil {
		return err
	}
	return srv.serve(ctx, in, out)
}

func (s *workspaceMCPServer) serve(ctx context.Context, in io.Reader, out io.Writer) error {
	var writeMu sync.Mutex
	writeJSON := func(v any) error {
		data, err := json.Marshal(v)
		if err != nil {
			return err
		}
		writeMu.Lock()
		defer writeMu.Unlock()
		_, err = out.Write(append(data, '\n'))
		return err
	}

	reader := bufio.NewReaderSize(in, 64*1024)
	for {
		line, err := reader.ReadBytes('\n')
		if trimmed := bytes.TrimSpace(line); len(trimmed) > 0 {
			if resp := s.handleMessage(ctx, trimmed); resp != nil {
				if wErr := writeJSON(resp); wErr != nil {
					return wErr
				}
			}
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
	}
}

func (s *workspaceMCPServer) handleMessage(ctx context.Context, line []byte) object {
	var req struct {
		JSONRPC string          `json:"jsonrpc"`
		ID      json.RawMessage `json:"id"`
		Method  string          `json:"method"`
		Params  json.RawMessage `json:"params"`
	}
	if err := json.Unmarshal(line, &req); err != nil {
		return object{"jsonrpc": "2.0", "id": nil, "error": object{"code": -32700, "message": "Parse error"}}
	}
	if len(req.ID) == 0 || string(bytes.TrimSpace(req.ID)) == "null" {
		return nil
	}
	okResp := func(result any) object {
		return object{"jsonrpc": "2.0", "id": req.ID, "result": result}
	}
	errResp := func(code int, msg string) object {
		return object{"jsonrpc": "2.0", "id": req.ID, "error": object{"code": code, "message": msg}}
	}

	switch req.Method {
	case "initialize":
		var p struct {
			ProtocolVersion string `json:"protocolVersion"`
		}
		_ = json.Unmarshal(req.Params, &p)
		version := p.ProtocolVersion
		if version == "" {
			version = "2025-03-26"
		}
		return okResp(object{
			"protocolVersion": version,
			"capabilities":    object{"tools": object{}},
			"serverInfo":      object{"name": "quickshell-workspace-mcp-" + s.service.name, "version": "0.2.0"},
			"instructions":    s.service.instructions,
		})
	case "ping":
		return okResp(object{})
	case "tools/list":
		return okResp(object{"tools": s.toolDefinitions()})
	case "tools/call":
		var p struct {
			Name      string         `json:"name"`
			Arguments map[string]any `json:"arguments"`
		}
		if err := json.Unmarshal(req.Params, &p); err != nil || p.Name == "" {
			return errResp(-32602, "Invalid tool call parameters.")
		}
		result, err := s.callTool(ctx, p.Name, p.Arguments)
		if err != nil {
			return okResp(object{
				"content": []object{{"type": "text", "text": err.Error()}},
				"isError": true,
			})
		}
		encoded, err := json.Marshal(result)
		if err != nil {
			return okResp(object{
				"content": []object{{"type": "text", "text": err.Error()}},
				"isError": true,
			})
		}
		return okResp(object{
			"content": []object{{"type": "text", "text": string(encoded)}},
			"isError": false,
		})
	default:
		return errResp(-32601, "Method not found: "+req.Method)
	}
}

func (s *workspaceMCPServer) toolDefinitions() []object {
	switch s.service.name {
	case "gmail":
		return gmailToolDefinitions()
	case "calendar":
		return calendarToolDefinitions()
	case "tasks":
		return tasksToolDefinitions()
	case "beeper":
		return beeperToolDefinitions()
	default:
		return nil
	}
}

func (s *workspaceMCPServer) callTool(ctx context.Context, name string, args map[string]any) (any, error) {
	if args == nil {
		args = map[string]any{}
	}
	switch s.service.name {
	case "gmail":
		return s.callGmailTool(ctx, name, args)
	case "calendar":
		return s.callCalendarTool(ctx, name, args)
	case "tasks":
		return s.callTasksTool(ctx, name, args)
	case "beeper":
		return s.callBeeperTool(ctx, name, args)
	default:
		return nil, fmt.Errorf("unknown service: %s", s.service.name)
	}
}

// accessToken returns a cached access token, refreshing it from the keyring
// credentials when it is missing, close to expiry or rejected by Google. Each
// MCP process keeps its own access token in memory; nothing is written.
func (s *workspaceMCPServer) accessToken(ctx context.Context, forceRefresh bool) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !forceRefresh && s.cachedToken != "" && s.now().Add(2*time.Minute).Before(s.cachedExpiry) {
		return s.cachedToken, nil
	}
	if s.credentials == nil {
		return "", errors.New("Google credentials are not configured.")
	}
	creds, err := s.credentials(ctx)
	if err != nil {
		return "", err
	}
	form := url.Values{
		"grant_type":    {"refresh_token"},
		"client_id":     {creds.ClientID},
		"refresh_token": {creds.RefreshToken},
	}
	if creds.ClientSecret != "" {
		form.Set("client_secret", creds.ClientSecret)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.tokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := s.httpClient.Do(req)
	if err != nil {
		return "", fmt.Errorf("failed to refresh Google %s OAuth token: %w", s.service.name, err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("Google %s OAuth token refresh failed (HTTP %d); run: quickshell-workspace-mcp login CLIENT.json", s.service.name, resp.StatusCode)
	}
	var refreshed struct {
		AccessToken string `json:"access_token"`
		ExpiresIn   int64  `json:"expires_in"`
	}
	if err := json.Unmarshal(body, &refreshed); err != nil || refreshed.AccessToken == "" {
		return "", errors.New("invalid OAuth refresh response from Google")
	}
	s.cachedToken = refreshed.AccessToken
	s.cachedExpiry = s.now().Add(time.Duration(max(refreshed.ExpiresIn, 60)) * time.Second)
	return s.cachedToken, nil
}

func (s *workspaceMCPServer) apiDo(ctx context.Context, method, relPath string, query url.Values, payload any, out any) error {
	var bodyBytes []byte
	if payload != nil {
		var err error
		bodyBytes, err = json.Marshal(payload)
		if err != nil {
			return err
		}
	}
	fullURL := strings.TrimRight(s.apiBase, "/") + relPath
	if len(query) > 0 {
		fullURL += "?" + query.Encode()
	}

	for attempt := 0; attempt < 2; attempt++ {
		tok, err := s.accessToken(ctx, attempt > 0)
		if err != nil {
			return err
		}
		var bodyReader io.Reader
		if len(bodyBytes) > 0 {
			bodyReader = bytes.NewReader(bodyBytes)
		}
		req, err := http.NewRequestWithContext(ctx, method, fullURL, bodyReader)
		if err != nil {
			return err
		}
		req.Header.Set("Authorization", "Bearer "+tok)
		req.Header.Set("Accept", "application/json")
		if len(bodyBytes) > 0 {
			req.Header.Set("Content-Type", "application/json")
		}
		resp, err := s.httpClient.Do(req)
		if err != nil {
			return err
		}
		respBody, readErr := io.ReadAll(io.LimitReader(resp.Body, workspaceMaxResponse))
		resp.Body.Close()
		if readErr != nil {
			return readErr
		}
		if resp.StatusCode == http.StatusUnauthorized && attempt == 0 {
			continue
		}
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			var gErr struct {
				Error struct {
					Code    int    `json:"code"`
					Message string `json:"message"`
					Status  string `json:"status"`
				} `json:"error"`
			}
			if json.Unmarshal(respBody, &gErr) == nil && gErr.Error.Message != "" {
				return fmt.Errorf("Google %s API error (%d %s): %s", s.service.name, resp.StatusCode, gErr.Error.Status, gErr.Error.Message)
			}
			return fmt.Errorf("Google %s API HTTP %d", s.service.name, resp.StatusCode)
		}
		if out != nil && len(respBody) > 0 {
			return json.Unmarshal(respBody, out)
		}
		return nil
	}
	return fmt.Errorf("Google %s API authorization failed after token refresh", s.service.name)
}

// normalizeRFC3339 turns local timezone-less timestamps (e.g. "2026-12-04T10:00:00"
// or "2026-12-04") into valid RFC3339 strings required by Google REST APIs.
func normalizeRFC3339(raw, tzName string, endOfDay bool) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", nil
	}
	if _, err := time.Parse(time.RFC3339Nano, s); err == nil {
		return s, nil
	}
	loc := time.Local
	if tzName != "" {
		if loaded, err := time.LoadLocation(tzName); err == nil {
			loc = loaded
		}
	}
	for _, layout := range []string{"2006-01-02T15:04:05.999999999", "2006-01-02T15:04:05", "2006-01-02T15:04", "2006-01-02 15:04:05", "2006-01-02 15:04"} {
		if t, err := time.ParseInLocation(layout, s, loc); err == nil {
			return t.Format(time.RFC3339), nil
		}
	}
	if t, err := time.ParseInLocation("2006-01-02", s, loc); err == nil {
		if endOfDay {
			t = t.Add(24*time.Hour - time.Second)
		}
		return t.Format(time.RFC3339), nil
	}
	return "", fmt.Errorf("invalid timestamp %q (expected ISO 8601 / RFC 3339)", raw)
}
