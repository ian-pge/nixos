package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestGmailMCPServerToolsAndAutoRefresh(t *testing.T) {
	refreshCount := 0
	var createdDraftRaw string

	oauthSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if err := r.ParseForm(); err != nil {
			http.Error(w, "bad form", 400)
			return
		}
		if r.FormValue("grant_type") != "refresh_token" || r.FormValue("refresh_token") != "ref-1" {
			http.Error(w, "bad refresh", 400)
			return
		}
		refreshCount++
		jsonResponse(w, object{
			"access_token": "fresh-tok",
			"token_type":   "Bearer",
			"expires_in":   3600,
		})
	}))
	defer oauthSrv.Close()

	gmailSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer fresh-tok" {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/threads":
			jsonResponse(w, object{
				"threads":            []object{{"id": "th-1", "snippet": "Bonjour &amp; bienvenue"}},
				"resultSizeEstimate": 1,
			})
		case r.Method == http.MethodGet && r.URL.Path == "/threads/th-1":
			htmlData := base64.RawURLEncoding.EncodeToString([]byte("<style>body{color:red}</style><p>Salut <b>Ian</b></p><p>Ligne 2</p>"))
			jsonResponse(w, object{
				"id": "th-1",
				"messages": []object{{
					"id":       "msg-1",
					"threadId": "th-1",
					"labelIds": []string{"INBOX", "UNREAD"},
					"snippet":  "Salut Ian",
					"payload": object{
						"mimeType": "multipart/mixed",
						"headers": []object{
							{"name": "From", "value": "Alice <alice@example.com>"},
							{"name": "To", "value": "ian@example.com"},
							{"name": "Subject", "value": "Facture été"},
							{"name": "Date", "value": "Fri, 04 Dec 2026 10:00:00 +0100"},
							{"name": "Message-ID", "value": "<m1@example.com>"},
						},
						"parts": []object{
							{"mimeType": "text/html", "body": object{"data": htmlData}},
							{"mimeType": "application/pdf", "filename": "facture.pdf", "body": object{"size": 4200}},
						},
					},
				}},
			})
		case r.Method == http.MethodGet && r.URL.Path == "/messages/msg-1":
			jsonResponse(w, object{
				"id":       "msg-1",
				"threadId": "th-1",
				"payload": object{
					"headers": []object{
						{"name": "From", "value": "Alice <alice@example.com>"},
						{"name": "Subject", "value": "Facture été"},
						{"name": "Message-ID", "value": "<m1@example.com>"},
					},
				},
			})
		case r.Method == http.MethodPost && r.URL.Path == "/drafts":
			var body struct {
				Message struct {
					Raw      string `json:"raw"`
					ThreadID string `json:"threadId"`
				} `json:"message"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			createdDraftRaw = decodeBase64URL(body.Message.Raw)
			if body.Message.ThreadID != "th-1" {
				t.Errorf("expected draft threadId=th-1, got %q", body.Message.ThreadID)
			}
			jsonResponse(w, object{
				"id":      "dr-1",
				"message": object{"id": "m-draft", "threadId": "th-1"},
			})
		default:
			http.Error(w, "not found: "+r.Method+" "+r.URL.Path, 404)
		}
	}))
	defer gmailSrv.Close()

	keyringReads := 0
	srv := &workspaceMCPServer{
		service: workspaceServices["gmail"],
		credentials: func(context.Context) (googleCredentials, error) {
			keyringReads++
			return googleCredentials{ClientID: "cid", ClientSecret: "csec", RefreshToken: "ref-1"}, nil
		},
		tokenURL: oauthSrv.URL,
		// An expired access token from an earlier call must be refreshed.
		cachedToken:  "expired-tok",
		cachedExpiry: time.Now().Add(-10 * time.Minute),
		apiBase:      gmailSrv.URL,
		httpClient:   &http.Client{Timeout: 5 * time.Second},
		now:          time.Now,
	}

	requests := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}`,
		`{"jsonrpc":"2.0","method":"notifications/initialized"}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}`,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_threads","arguments":{"query":"in:inbox","pageSize":5}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_thread","arguments":{"threadId":"th-1"}}}`,
		`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"create_draft","arguments":{"replyToMessageId":"msg-1","body":"Merci !"}}}`,
	}, "\n") + "\n"

	var out bytes.Buffer
	if err := srv.serve(context.Background(), strings.NewReader(requests), &out); err != nil {
		t.Fatal(err)
	}

	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 5 {
		t.Fatalf("expected 5 JSON-RPC responses (notification ignored), got %d:\n%s", len(lines), out.String())
	}

	// One refresh for the whole session: the fresh access token stays in memory.
	if refreshCount != 1 || keyringReads != 1 || srv.cachedToken != "fresh-tok" {
		t.Fatalf("expected 1 refresh and 1 keyring read, got %d/%d (token %q)", refreshCount, keyringReads, srv.cachedToken)
	}

	extractToolText := func(line string) string {
		t.Helper()
		var resp struct {
			Result struct {
				IsError bool `json:"isError"`
				Content []struct {
					Text string `json:"text"`
				} `json:"content"`
			} `json:"result"`
		}
		if err := json.Unmarshal([]byte(line), &resp); err != nil || len(resp.Result.Content) == 0 {
			t.Fatalf("bad MCP tool response: %s", line)
		}
		if resp.Result.IsError {
			t.Fatalf("unexpected MCP tool error: %s", resp.Result.Content[0].Text)
		}
		return resp.Result.Content[0].Text
	}

	// Verify search_threads response.
	searchText := extractToolText(lines[2])
	if !strings.Contains(searchText, `"Facture été"`) || !strings.Contains(searchText, `alice@example.com`) {
		t.Fatalf("unexpected search_threads result: %s", searchText)
	}

	// Verify get_thread stripped HTML styles and reported attachment metadata.
	threadText := extractToolText(lines[3])
	if !strings.Contains(threadText, `Salut Ian`) || strings.Contains(threadText, `color:red`) || !strings.Contains(threadText, `facture.pdf`) {
		t.Fatalf("unexpected get_thread result: %s", threadText)
	}

	// Verify create_draft succeeded and set Reply headers.
	if draftText := extractToolText(lines[4]); !strings.Contains(draftText, `"dr-1"`) {
		t.Fatalf("unexpected create_draft result: %s", draftText)
	}
	if !strings.Contains(createdDraftRaw, "In-Reply-To: <m1@example.com>") || !strings.Contains(createdDraftRaw, "To: Alice <alice@example.com>") || !strings.Contains(createdDraftRaw, "Merci !") {
		t.Fatalf("unexpected draft MIME:\n%s", createdDraftRaw)
	}
}

func extractMCPToolText(t *testing.T, line string) string {
	t.Helper()
	var resp struct {
		Result struct {
			IsError bool `json:"isError"`
			Content []struct {
				Text string `json:"text"`
			} `json:"content"`
		} `json:"result"`
	}
	if err := json.Unmarshal([]byte(line), &resp); err != nil || len(resp.Result.Content) == 0 {
		t.Fatalf("bad MCP tool response: %s", line)
	}
	if resp.Result.IsError {
		t.Fatalf("unexpected MCP tool error: %s", resp.Result.Content[0].Text)
	}
	return resp.Result.Content[0].Text
}

func TestCalendarMCPServerTools(t *testing.T) {
	var createdBody map[string]any
	var rsvpBody map[string]any

	calSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer cal-tok" {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/users/me/calendarList":
			jsonResponse(w, object{
				"items": []object{
					{"id": "ian@example.com", "summary": "Ian", "primary": true, "accessRole": "owner", "timeZone": "Europe/Paris"},
					{"id": "lucie@example.com", "summary": "Lucie", "primary": false, "accessRole": "reader", "timeZone": "Europe/Paris"},
				},
			})
		case r.Method == http.MethodGet && r.URL.Path == "/calendars/lucie@example.com/events":
			if r.URL.Query().Get("singleEvents") != "true" || r.URL.Query().Get("timeMin") == "" || r.URL.Query().Get("timeMax") == "" {
				http.Error(w, "missing expected query params: "+r.URL.RawQuery, 400)
				return
			}
			jsonResponse(w, object{
				"summary":  "Lucie",
				"timeZone": "Europe/Paris",
				"items": []object{{
					"id":      "ev-1",
					"summary": "Dîner",
					"start":   object{"dateTime": "2026-12-05T19:30:00+01:00"},
					"end":     object{"dateTime": "2026-12-05T21:30:00+01:00"},
				}},
			})
		case r.Method == http.MethodPost && r.URL.Path == "/calendars/primary/events":
			_ = json.NewDecoder(r.Body).Decode(&createdBody)
			jsonResponse(w, object{
				"id":      "ev-new",
				"summary": "Courses",
				"start":   object{"date": "2026-12-06"},
				"end":     object{"date": "2026-12-07"},
			})
		case r.Method == http.MethodGet && r.URL.Path == "/calendars/primary/events/ev-inv":
			jsonResponse(w, object{
				"id":      "ev-inv",
				"summary": "Réunion",
				"attendees": []object{
					{"email": "boss@example.com", "responseStatus": "accepted"},
					{"email": "ian@example.com", "responseStatus": "needsAction", "self": true},
				},
			})
		case r.Method == http.MethodPatch && r.URL.Path == "/calendars/primary/events/ev-inv":
			_ = json.NewDecoder(r.Body).Decode(&rsvpBody)
			jsonResponse(w, object{
				"id":      "ev-inv",
				"summary": "Réunion",
				"attendees": []object{
					{"email": "boss@example.com", "responseStatus": "accepted"},
					{"email": "ian@example.com", "responseStatus": "accepted", "self": true},
				},
			})
		default:
			http.Error(w, "not found: "+r.Method+" "+r.URL.Path, 404)
		}
	}))
	defer calSrv.Close()

	accessTok := "cal-tok"

	srv := &workspaceMCPServer{
		service:     workspaceServices["calendar"],
		cachedToken: accessTok, cachedExpiry: time.Now().Add(time.Hour),
		apiBase:    calSrv.URL,
		httpClient: &http.Client{Timeout: 5 * time.Second},
		now:        time.Now,
	}

	requests := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_calendars","arguments":{}}}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_events","arguments":{"calendarId":"lucie@example.com","startTime":"2026-12-05T00:00:00","endTime":"2026-12-06","timeZone":"Europe/Paris"}}}`,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"create_event","arguments":{"summary":"Courses","startTime":"2026-12-06","endTime":"2026-12-07","allDay":true}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"respond_to_event","arguments":{"eventId":"ev-inv","responseStatus":"accepted","comment":"OK !"}}}`,
	}, "\n") + "\n"

	var out bytes.Buffer
	if err := srv.serve(context.Background(), strings.NewReader(requests), &out); err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 4 {
		t.Fatalf("expected 4 responses, got %d", len(lines))
	}
	if txt := extractMCPToolText(t, lines[0]); !strings.Contains(txt, "lucie@example.com") {
		t.Fatalf("unexpected list_calendars: %s", txt)
	}
	if txt := extractMCPToolText(t, lines[1]); !strings.Contains(txt, "Dîner") {
		t.Fatalf("unexpected list_events: %s", txt)
	}
	if txt := extractMCPToolText(t, lines[2]); !strings.Contains(txt, `"allDay":true`) || createdBody == nil {
		t.Fatalf("unexpected create_event: %s", txt)
	}
	if txt := extractMCPToolText(t, lines[3]); !strings.Contains(txt, `"accepted"`) || rsvpBody == nil {
		t.Fatalf("unexpected respond_to_event: %s", txt)
	}
}

func TestTasksMCPServerTools(t *testing.T) {
	var createdTask map[string]any
	deleted := false

	tasksSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer tasks-tok" {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/users/@me/lists":
			jsonResponse(w, object{
				"items": []object{
					{"id": "list-1", "title": "Perso"},
					{"id": "list-2", "title": "Courses"},
				},
			})
		case r.Method == http.MethodGet && r.URL.Path == "/lists/list-1/tasks":
			jsonResponse(w, object{"items": []object{{"id": "t-1", "title": "Appeler dentiste", "status": "needsAction"}}})
		case r.Method == http.MethodGet && r.URL.Path == "/lists/list-2/tasks":
			jsonResponse(w, object{"items": []object{{"id": "t-2", "title": "Pain", "status": "needsAction"}}})
		case r.Method == http.MethodPost && r.URL.Path == "/lists/@default/tasks":
			_ = json.NewDecoder(r.Body).Decode(&createdTask)
			jsonResponse(w, object{"id": "t-3", "title": "Payer loyer", "status": "needsAction", "due": "2026-12-10T00:00:00Z"})
		case r.Method == http.MethodPatch && r.URL.Path == "/lists/@default/tasks/t-3":
			jsonResponse(w, object{"id": "t-3", "title": "Payer loyer", "status": "completed"})
		case r.Method == http.MethodDelete && r.URL.Path == "/lists/@default/tasks/t-3":
			deleted = true
			w.WriteHeader(http.StatusNoContent)
		default:
			http.Error(w, "not found: "+r.Method+" "+r.URL.Path, 404)
		}
	}))
	defer tasksSrv.Close()

	accessTok := "tasks-tok"

	srv := &workspaceMCPServer{
		service:     workspaceServices["tasks"],
		cachedToken: accessTok, cachedExpiry: time.Now().Add(time.Hour),
		apiBase:    tasksSrv.URL,
		httpClient: &http.Client{Timeout: 5 * time.Second},
		now:        time.Now,
	}

	requests := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_tasks","arguments":{}}}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_task","arguments":{"title":"Payer loyer","due":"2026-12-10"}}}`,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"complete_task","arguments":{"taskId":"t-3"}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"delete_task","arguments":{"taskId":"t-3"}}}`,
	}, "\n") + "\n"

	var out bytes.Buffer
	if err := srv.serve(context.Background(), strings.NewReader(requests), &out); err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 4 {
		t.Fatalf("expected 4 responses, got %d", len(lines))
	}
	allTasks := extractMCPToolText(t, lines[0])
	if !strings.Contains(allTasks, "Appeler dentiste") || !strings.Contains(allTasks, "Pain") {
		t.Fatalf("list_tasks did not aggregate all lists: %s", allTasks)
	}
	if txt := extractMCPToolText(t, lines[1]); !strings.Contains(txt, "2026-12-10T00:00:00Z") || createdTask["due"] != "2026-12-10T00:00:00Z" {
		t.Fatalf("unexpected create_task: %s (body=%v)", txt, createdTask)
	}
	if txt := extractMCPToolText(t, lines[2]); !strings.Contains(txt, `"completed"`) {
		t.Fatalf("unexpected complete_task: %s", txt)
	}
	if txt := extractMCPToolText(t, lines[3]); !strings.Contains(txt, `"deleted":true`) || !deleted {
		t.Fatalf("unexpected delete_task: %s", txt)
	}
}

func TestGmailAdvancedAttachmentsHTMLSignatureForwardAndFilters(t *testing.T) {
	attachDir := t.TempDir()
	t.Setenv("QUICKSHELL_WORKSPACE_MCP_ATTACH_DIR", attachDir)
	localFile := filepath.Join(t.TempDir(), "notes.txt")
	if err := os.WriteFile(localFile, []byte("Contenu joint local"), 0600); err != nil {
		t.Fatal(err)
	}

	var sentMIMEs []string
	var lastSpamPayload map[string]any
	var createdFilter map[string]any

	gmailSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/settings/sendAs":
			jsonResponse(w, object{
				"sendAs": []object{{"sendAsEmail": "ian@example.com", "isPrimary": true, "signature": "<b>Ian</b> — NixOS"}},
			})
		case r.Method == http.MethodGet && r.URL.Path == "/profile":
			jsonResponse(w, object{"emailAddress": "ian@example.com"})
		case r.Method == http.MethodGet && r.URL.Path == "/messages/m-orig":
			jsonResponse(w, object{
				"id":       "m-orig",
				"threadId": "th-orig",
				"payload": object{
					"mimeType": "multipart/mixed",
					"headers": []object{
						{"name": "From", "value": "Alice <alice@example.com>"},
						{"name": "To", "value": "ian@example.com, bob@example.com"},
						{"name": "Cc", "value": "lucie@example.com"},
						{"name": "Subject", "value": "Contrat"},
						{"name": "Date", "value": "Fri, 04 Dec 2026 10:00:00 +0100"},
						{"name": "Message-ID", "value": "<orig@example.com>"},
					},
					"parts": []object{
						{"mimeType": "text/plain", "body": object{"data": base64.RawURLEncoding.EncodeToString([]byte("Voici le contrat."))}},
						{"mimeType": "text/plain", "filename": "contrat.txt", "body": object{"attachmentId": "att-1", "size": 12}},
					},
				},
			})
		case r.Method == http.MethodGet && r.URL.Path == "/messages/m-orig/attachments/att-1":
			jsonResponse(w, object{"size": 12, "data": base64.RawURLEncoding.EncodeToString([]byte("PDF_OR_TEXT!"))})
		case r.Method == http.MethodPost && (r.URL.Path == "/drafts" || r.URL.Path == "/messages/send"):
			var body struct {
				Message struct {
					Raw string `json:"raw"`
				} `json:"message"`
				Raw string `json:"raw"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			raw := body.Raw
			if raw == "" {
				raw = body.Message.Raw
			}
			sentMIMEs = append(sentMIMEs, decodeBase64URL(raw))
			if r.URL.Path == "/drafts" {
				jsonResponse(w, object{"id": "dr-2", "message": object{"id": "m-d2", "threadId": "th-2"}})
			} else {
				jsonResponse(w, object{"id": "m-sent", "threadId": "th-orig"})
			}
		case r.Method == http.MethodPost && r.URL.Path == "/threads/th-spam/modify":
			_ = json.NewDecoder(r.Body).Decode(&lastSpamPayload)
			jsonResponse(w, object{"id": "th-spam"})
		case r.Method == http.MethodPost && r.URL.Path == "/settings/filters":
			_ = json.NewDecoder(r.Body).Decode(&createdFilter)
			jsonResponse(w, object{"id": "flt-1", "criteria": createdFilter["criteria"], "action": createdFilter["action"]})
		case r.Method == http.MethodGet && r.URL.Path == "/settings/filters":
			jsonResponse(w, object{"filter": []object{{"id": "flt-1"}}})
		case r.Method == http.MethodDelete && r.URL.Path == "/settings/filters/flt-1":
			w.WriteHeader(http.StatusNoContent)
		default:
			http.Error(w, "not found: "+r.Method+" "+r.URL.Path, 404)
		}
	}))
	defer gmailSrv.Close()

	accessTok := "tok"

	srv := &workspaceMCPServer{
		service:     workspaceServices["gmail"],
		cachedToken: accessTok, cachedExpiry: time.Now().Add(time.Hour),
		apiBase:    gmailSrv.URL,
		httpClient: &http.Client{Timeout: 5 * time.Second},
		now:        time.Now,
	}

	draftArgs, _ := json.Marshal(object{
		"to":               []string{"dest@example.com"},
		"subject":          "Avec PJ",
		"htmlBody":         "<p>Bonjour <b>Lucie</b></p>",
		"attachments":      []string{localFile},
		"includeSignature": true,
	})
	requests := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_draft","arguments":` + string(draftArgs) + `}}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"download_attachment","arguments":{"messageId":"m-orig","attachmentId":"att-1"}}}`,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"reply","arguments":{"messageId":"m-orig","replyAll":true,"body":"Reçu !"}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"forward","arguments":{"messageId":"m-orig","to":["boss@example.com"],"body":"FYI"}}}`,
		`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"mark_spam","arguments":{"threadId":"th-spam","spam":true}}}`,
		`{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"create_filter","arguments":{"from":"news@shop.com","removeLabelIds":["INBOX"]}}}`,
		`{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"delete_filter","arguments":{"filterId":"flt-1"}}}`,
	}, "\n") + "\n"

	var out bytes.Buffer
	if err := srv.serve(context.Background(), strings.NewReader(requests), &out); err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 7 {
		t.Fatalf("expected 7 responses, got %d", len(lines))
	}
	extractMCPToolText(t, lines[0])
	dlText := extractMCPToolText(t, lines[1])
	if !strings.Contains(dlText, `"textPreview":"PDF_OR_TEXT!"`) || !strings.Contains(dlText, "contrat.txt") {
		t.Fatalf("unexpected download_attachment: %s", dlText)
	}
	extractMCPToolText(t, lines[2])
	fwdText := extractMCPToolText(t, lines[3])
	if !strings.Contains(fwdText, `"attachmentsIncluded":1`) {
		t.Fatalf("forward did not re-attach original attachment: %s", fwdText)
	}
	extractMCPToolText(t, lines[4])
	extractMCPToolText(t, lines[5])
	extractMCPToolText(t, lines[6])

	if len(sentMIMEs) != 3 {
		t.Fatalf("expected 3 MIME payloads (draft, reply, forward), got %d", len(sentMIMEs))
	}
	if !strings.Contains(sentMIMEs[0], "multipart/mixed") || !strings.Contains(sentMIMEs[0], "multipart/alternative") || !strings.Contains(sentMIMEs[0], `filename="notes.txt"`) {
		t.Fatalf("draft MIME missing multipart/attachment:\n%s", sentMIMEs[0])
	}
	if !strings.Contains(sentMIMEs[1], "bob@example.com") || !strings.Contains(sentMIMEs[1], "lucie@example.com") || strings.Contains(sentMIMEs[1], "ian@example.com") {
		t.Fatalf("replyAll recipients wrong:\n%s", sentMIMEs[1])
	}
	if !strings.Contains(sentMIMEs[2], "Fwd: Contrat") || !strings.Contains(sentMIMEs[2], `filename="contrat.txt"`) {
		t.Fatalf("forward MIME missing Fwd/attachment:\n%s", sentMIMEs[2])
	}
	if lastSpamPayload == nil || createdFilter == nil {
		t.Fatalf("spam or filter endpoint not hit")
	}
}

func TestCalendarMeetFreeBusyAndTasksLists(t *testing.T) {
	var createdEv map[string]any
	var createdQuery string
	var movedQuery string

	srvHTTP := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/calendars/primary/events":
			createdQuery = r.URL.RawQuery
			_ = json.NewDecoder(r.Body).Decode(&createdEv)
			jsonResponse(w, object{
				"id":          "ev-meet",
				"summary":     "Sync",
				"hangoutLink": "https://meet.google.com/abc-defg-hij",
				"start":       object{"dateTime": "2026-12-07T10:00:00+01:00"},
				"end":         object{"dateTime": "2026-12-07T10:30:00+01:00"},
			})
		case r.Method == http.MethodPost && r.URL.Path == "/freeBusy":
			jsonResponse(w, object{
				"calendars": object{
					"primary": object{"busy": []object{{"start": "2026-12-07T09:00:00+01:00", "end": "2026-12-07T10:00:00+01:00"}}},
					"lucie@example.com": object{"busy": []object{
						{"start": "2026-12-07T09:30:00+01:00", "end": "2026-12-07T11:00:00+01:00"},
					}},
				},
			})
		case r.Method == http.MethodPost && r.URL.Path == "/users/@me/lists":
			jsonResponse(w, object{"id": "list-new", "title": "Voyage"})
		case r.Method == http.MethodPost && r.URL.Path == "/lists/list-new/tasks/t-1/move":
			movedQuery = r.URL.RawQuery
			jsonResponse(w, object{"id": "t-1", "title": "Billets", "status": "needsAction", "parent": "t-root"})
		default:
			http.Error(w, "not found: "+r.Method+" "+r.URL.Path, 404)
		}
	}))
	defer srvHTTP.Close()

	accessTok := "tok"

	calSrv := &workspaceMCPServer{service: workspaceServices["calendar"], cachedToken: accessTok, cachedExpiry: time.Now().Add(time.Hour), apiBase: srvHTTP.URL, httpClient: &http.Client{Timeout: 5 * time.Second}, now: time.Now}
	calReqs := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_event","arguments":{"summary":"Sync","startTime":"2026-12-07T10:00:00+01:00","endTime":"2026-12-07T10:30:00+01:00","addGoogleMeetUrl":true,"availability":"free","reminders":[{"method":"popup","minutes":15}]}}}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"suggest_time","arguments":{"attendees":["primary","lucie@example.com"],"durationMinutes":60,"startTime":"2026-12-07T09:00:00+01:00","endTime":"2026-12-07T13:00:00+01:00","timeZone":"Europe/Paris","maxSuggestions":2}}}`,
	}, "\n") + "\n"
	var calOut bytes.Buffer
	if err := calSrv.serve(context.Background(), strings.NewReader(calReqs), &calOut); err != nil {
		t.Fatal(err)
	}
	calLines := strings.Split(strings.TrimSpace(calOut.String()), "\n")
	if txt := extractMCPToolText(t, calLines[0]); !strings.Contains(txt, "meet.google.com/abc-defg-hij") || !strings.Contains(createdQuery, "conferenceDataVersion=1") {
		t.Fatalf("unexpected Meet creation: %s (query=%s)", txt, createdQuery)
	}
	if createdEv["transparency"] != "transparent" {
		t.Fatalf("expected transparency=transparent, got %v", createdEv["transparency"])
	}
	if txt := extractMCPToolText(t, calLines[1]); !strings.Contains(txt, "2026-12-07T11:00:00+01:00") {
		t.Fatalf("suggest_time should propose 11:00 after merged busy 09:00-11:00, got: %s", txt)
	}

	tasksSrv := &workspaceMCPServer{service: workspaceServices["tasks"], cachedToken: accessTok, cachedExpiry: time.Now().Add(time.Hour), apiBase: srvHTTP.URL, httpClient: &http.Client{Timeout: 5 * time.Second}, now: time.Now}
	taskReqs := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_task_list","arguments":{"title":"Voyage"}}}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"move_task","arguments":{"taskListId":"list-new","taskId":"t-1","parent":"t-root"}}}`,
	}, "\n") + "\n"
	var taskOut bytes.Buffer
	if err := tasksSrv.serve(context.Background(), strings.NewReader(taskReqs), &taskOut); err != nil {
		t.Fatal(err)
	}
	taskLines := strings.Split(strings.TrimSpace(taskOut.String()), "\n")
	if txt := extractMCPToolText(t, taskLines[0]); !strings.Contains(txt, "list-new") {
		t.Fatalf("unexpected create_task_list: %s", txt)
	}
	if txt := extractMCPToolText(t, taskLines[1]); !strings.Contains(txt, `"parent":"t-root"`) || !strings.Contains(movedQuery, "parent=t-root") {
		t.Fatalf("unexpected move_task: %s (query=%s)", txt, movedQuery)
	}
}
