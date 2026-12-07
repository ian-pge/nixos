package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func testBeeperServer(t *testing.T, handler http.HandlerFunc) *workspaceMCPServer {
	t.Helper()
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer beeper-tok" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		handler(w, r)
	}))
	t.Cleanup(api.Close)
	s, err := newWorkspaceMCPServer("beeper")
	if err != nil {
		t.Fatal(err)
	}
	s.apiBase = api.URL
	s.readToken = func(context.Context) (string, error) { return "beeper-tok", nil }
	return s
}

func callBeeper(t *testing.T, s *workspaceMCPServer, name string, args object) (object, error) {
	t.Helper()
	result, err := s.callTool(context.Background(), name, args)
	if err != nil {
		return nil, err
	}
	raw, _ := json.Marshal(result)
	var out object
	_ = json.Unmarshal(raw, &out)
	return out, nil
}

func TestBeeperMCPSearchesChatsByTitleThenParticipants(t *testing.T) {
	var scopes []string
	s := testBeeperServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/chats/search" || r.URL.Query().Get("query") != "lucie" {
			t.Errorf("unexpected request %s", r.URL)
		}
		scope := r.URL.Query().Get("scope")
		scopes = append(scopes, scope)
		items := []object{{"id": "!dm", "title": "Lucie", "network": "WhatsApp", "type": "single", "unreadCount": 2}}
		if scope == "participants" {
			items = append(items, object{"id": "!group", "title": "Foot", "network": "Messenger", "type": "group", "participants": object{"total": 9}})
		}
		jsonResponse(w, object{"items": items})
	})
	out, err := callBeeper(t, s, "search_chats", object{"query": "lucie"})
	if err != nil {
		t.Fatal(err)
	}
	chats := out["chats"].([]any)
	if strings.Join(scopes, ",") != "titles,participants" || len(chats) != 2 {
		t.Fatalf("scopes=%v chats=%v", scopes, chats)
	}
	first, second := chats[0].(map[string]any), chats[1].(map[string]any)
	if first["chatID"] != "!dm" || first["unreadCount"] != float64(2) || second["participantCount"] != float64(9) {
		t.Fatalf("unexpected chats: %v", chats)
	}
}

func TestBeeperMCPListsMessagesOldestFirst(t *testing.T) {
	s := testBeeperServer(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.EscapedPath() {
		case "/chats/%21dm":
			jsonResponse(w, object{"id": "!dm", "title": "Lucie", "network": "WhatsApp", "type": "single"})
		case "/chats/%21dm/messages":
			if r.URL.Query().Get("cursor") != "c0" || r.URL.Query().Get("direction") != "before" {
				t.Errorf("cursor not passed: %s", r.URL.RawQuery)
			}
			jsonResponse(w, object{"hasMore": true, "oldestCursor": "c1", "items": []object{
				{"id": "2", "senderName": "Ian", "isSender": true, "timestamp": "2026-12-04T20:41:00Z", "type": "TEXT", "text": "Oui"},
				{"id": "1", "senderName": "Lucie", "timestamp": "2026-12-04T20:40:00Z", "type": "IMAGE", "attachments": []object{{"type": "img", "fileName": "photo.jpg"}}},
			}})
		default:
			t.Errorf("unexpected path %s", r.URL.EscapedPath())
		}
	})
	out, err := callBeeper(t, s, "list_messages", object{"chatID": "!dm", "olderCursor": "c0"})
	if err != nil {
		t.Fatal(err)
	}
	messages := out["messages"].([]any)
	first, last := messages[0].(map[string]any), messages[1].(map[string]any)
	if first["sender"] != "Lucie" || first["type"] != "image" || first["attachments"].([]any)[0] != "photo.jpg" || last["sender"] != "me" || last["text"] != "Oui" {
		t.Fatalf("unexpected messages: %v", messages)
	}
	if out["olderCursor"] != "c1" || out["chat"].(map[string]any)["title"] != "Lucie" {
		t.Fatalf("unexpected page: %v", out)
	}
}

func TestBeeperMCPSearchesMessagesWithChatTitles(t *testing.T) {
	s := testBeeperServer(t, func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if r.URL.Path != "/messages/search" || q.Get("query") != "resto" || q.Get("chatIDs") != "!dm" || q.Get("sender") != "others" {
			t.Errorf("unexpected request %s", r.URL)
		}
		jsonResponse(w, object{
			"items": []object{{"id": "7", "chatID": "!dm", "senderName": "Lucie", "timestamp": "2026-12-01T12:00:00Z", "type": "TEXT", "text": "Le resto ce soir ?"}},
			"chats": object{"!dm": object{"id": "!dm", "title": "Lucie", "network": "WhatsApp"}},
		})
	})
	out, err := callBeeper(t, s, "search_messages", object{"query": "resto", "chatID": "!dm", "sender": "others"})
	if err != nil {
		t.Fatal(err)
	}
	m := out["messages"].([]any)[0].(map[string]any)
	if m["chatTitle"] != "Lucie" || m["network"] != "WhatsApp" || m["text"] != "Le resto ce soir ?" {
		t.Fatalf("unexpected message: %v", m)
	}
}

func TestBeeperMCPSendsOnlyToTheConfirmedChat(t *testing.T) {
	var sent []map[string]any
	status := http.StatusOK
	s := testBeeperServer(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.EscapedPath() == "/chats/%21dm":
			jsonResponse(w, object{"id": "!dm", "title": "Lucie", "network": "WhatsApp"})
		case r.Method == http.MethodPost && r.URL.EscapedPath() == "/chats/%21dm/messages":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			sent = append(sent, body)
			w.WriteHeader(status)
			if status == http.StatusOK {
				jsonResponse(w, object{"pendingMessageID": "p1"})
			}
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL)
		}
	})
	if _, err := callBeeper(t, s, "send_message", object{"chatID": "!dm", "chatTitle": "Paul", "text": "Salut"}); err == nil || !strings.Contains(err.Error(), "Not sent") || len(sent) != 0 {
		t.Fatalf("a mismatched title must not send: err=%v sent=%v", err, sent)
	}
	out, err := callBeeper(t, s, "send_message", object{"chatID": "!dm", "chatTitle": "lucie", "text": "J'arrive", "replyToMessageID": "7"})
	if err != nil || out["sent"] != true || len(sent) != 1 || sent[0]["text"] != "J'arrive" || sent[0]["replyToMessageID"] != "7" {
		t.Fatalf("send failed: out=%v err=%v sent=%v", out, err, sent)
	}
	status = http.StatusInternalServerError
	if _, err := callBeeper(t, s, "send_message", object{"chatID": "!dm", "chatTitle": "Lucie", "text": "Encore"}); err == nil || !strings.Contains(err.Error(), "Do not retry") || len(sent) != 2 {
		t.Fatalf("a server error must be reported as uncertain, once: err=%v sent=%d", err, len(sent))
	}
}

func TestBeeperMCPDraftsOnlyInTheNamedChatWithoutOverwriting(t *testing.T) {
	s := testBeeperServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.EscapedPath() != "/chats/%21dm" {
			t.Errorf("a draft must never reach Beeper: %s %s", r.Method, r.URL)
		}
		jsonResponse(w, object{"id": "!dm", "title": "Lucie", "network": "WhatsApp"})
	})
	var requests []string
	result := "ok"
	s.panelDraft = func(_ context.Context, chatID, request string) (string, error) {
		requests = append(requests, chatID+" "+request)
		return result, nil
	}
	if _, err := callBeeper(t, s, "draft_message", object{"chatID": "!dm", "chatTitle": "Paul", "text": "Salut"}); err == nil || !strings.Contains(err.Error(), "Not drafted") || len(requests) != 0 {
		t.Fatalf("a mismatched title must not draft: err=%v requests=%v", err, requests)
	}
	out, err := callBeeper(t, s, "draft_message", object{"chatID": "!dm", "chatTitle": "lucie", "text": "-J'arrive\nà 8h", "replyToMessageID": "7"})
	if err != nil || out["drafted"] != true || len(requests) != 1 ||
		requests[0] != `!dm {"attachments":[],"chatID":"!dm","replyToMessageID":"7","text":"-J'arrive\nà 8h"}` {
		t.Fatalf("draft failed: out=%v err=%v requests=%q", out, err, requests)
	}
	photo := filepath.Join(t.TempDir(), "photo.png")
	if err := os.WriteFile(photo, []byte("png"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"photo.png", filepath.Dir(photo), photo + ".missing"} {
		if _, err := callBeeper(t, s, "draft_message", object{"chatID": "!dm", "chatTitle": "Lucie", "attachments": []any{bad}}); err == nil || !strings.Contains(err.Error(), "not a readable local file") || len(requests) != 1 {
			t.Fatalf("attachment %q must be refused before drafting: err=%v requests=%d", bad, err, len(requests))
		}
	}
	out, err = callBeeper(t, s, "draft_message", object{"chatID": "!dm", "chatTitle": "Lucie", "attachments": []any{photo}})
	if err != nil || out["attachments"] != float64(1) || len(requests) != 2 || !strings.Contains(requests[1], `"attachments":["`+photo+`"]`) {
		t.Fatalf("a file alone must be drafted: out=%v err=%v requests=%q", out, err, requests)
	}
	if _, err := callBeeper(t, s, "draft_message", object{"chatID": "!dm", "chatTitle": "Lucie"}); err == nil || len(requests) != 2 {
		t.Fatalf("an empty draft must be refused: %v", err)
	}
	result = "draft_exists"
	if _, err := callBeeper(t, s, "draft_message", object{"chatID": "!dm", "chatTitle": "Lucie", "text": "Encore"}); err == nil || !strings.Contains(err.Error(), "already holds a draft") {
		t.Fatalf("an existing draft must be kept: %v", err)
	}
}

func TestSavedPanelDraftReadsTheMessagesPanelState(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("XDG_STATE_HOME", dir)
	if savedPanelDraft("!dm") {
		t.Fatal("no state file means no draft")
	}
	if err := os.MkdirAll(filepath.Join(dir, "quickshell-beeper"), 0o700); err != nil {
		t.Fatal(err)
	}
	state := `{"version":1,"drafts":{"!text":{"text":"en cours"},"!file":{"text":"","attachments":[{"fileName":"a.png"}]},"!reply":{"text":"","replyToMessageID":"9"},"!empty":{"text":"","savedDrafts":[{"id":"1","text":"old"}]}}}`
	if err := os.WriteFile(filepath.Join(dir, "quickshell-beeper", "state.json"), []byte(state), 0o600); err != nil {
		t.Fatal(err)
	}
	for chatID, want := range map[string]bool{"!text": true, "!file": true, "!reply": true, "!empty": false, "!unknown": false} {
		if got := savedPanelDraft(chatID); got != want {
			t.Errorf("savedPanelDraft(%s) = %v, want %v", chatID, got, want)
		}
	}
}

func TestBeeperMCPReportsMissingTokenAndRefusedToken(t *testing.T) {
	s := testBeeperServer(t, func(w http.ResponseWriter, r *http.Request) {})
	s.readToken = func(context.Context) (string, error) {
		return "", errors.New("No Beeper token: connect the Messages panel")
	}
	if _, err := callBeeper(t, s, "search_chats", object{}); err == nil || !strings.Contains(err.Error(), "No Beeper token") {
		t.Fatalf("missing token: %v", err)
	}
	s.readToken = func(context.Context) (string, error) { return "old", nil }
	if _, err := callBeeper(t, s, "search_chats", object{}); err == nil || !strings.Contains(err.Error(), "reconnect the Messages panel") {
		t.Fatalf("refused token: %v", err)
	}
}

func TestBeeperBaseAcceptsOnlyLocalAddresses(t *testing.T) {
	for raw, want := range map[string]string{
		"":                       beeperAPIDefaultBase,
		"http://127.0.0.1:9999/": "http://127.0.0.1:9999/v1",
		"https://example.com/":   beeperAPIDefaultBase,
		"http://user@localhost/": beeperAPIDefaultBase,
	} {
		t.Setenv("BEEPER_API_URL", raw)
		if got := beeperBase(); got != want {
			t.Errorf("beeperBase(%q) = %q, want %q", raw, got, want)
		}
	}
}

// Antigravity drops a tool whose inputSchema is missing or not an object.
func TestEveryMCPToolHasAnObjectInputSchema(t *testing.T) {
	for name := range workspaceServices {
		s, err := newWorkspaceMCPServer(name)
		if err != nil {
			t.Fatal(err)
		}
		resp := s.handleMessage(context.Background(), []byte(`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`))
		raw, _ := json.Marshal(resp)
		var list struct {
			Result struct {
				Tools []struct {
					Name        string         `json:"name"`
					InputSchema map[string]any `json:"inputSchema"`
				} `json:"tools"`
			} `json:"result"`
		}
		if err := json.Unmarshal(raw, &list); err != nil || len(list.Result.Tools) == 0 {
			t.Fatalf("%s: no tools (%v)", name, err)
		}
		for _, tool := range list.Result.Tools {
			if tool.InputSchema["type"] != "object" {
				t.Errorf("%s/%s: inputSchema = %v", name, tool.Name, tool.InputSchema)
			}
		}
	}
}
