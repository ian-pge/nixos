package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	beeper "github.com/beeper/desktop-api-go/v6"
	"github.com/beeper/desktop-api-go/v6/option"
	"github.com/gorilla/websocket"
)

func testBackend(t *testing.T, handler http.HandlerFunc) (*backend, *httptest.Server) {
	t.Helper()
	t.Setenv("BEEPER_API_URL", "")
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	b, err := newBackend(ctx, io.Discard, t.TempDir(), false)
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	c := beeper.NewClient(option.WithBaseURL(server.URL+"/"), option.WithAccessToken("test-token"), option.WithMaxRetries(0))
	b.client = &c
	b.baseURL = server.URL + "/"
	return b, server
}
func jsonResponse(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(v)
}

func TestPrepareImageEditAllocatesDistinctPrivatePNGFiles(t *testing.T) {
	b, _ := testBackend(t, nil)
	first, err := b.handle(b.ctx, "prepareImageEdit", parameters{FileName: "../../holiday.jpg"})
	if err != nil {
		t.Fatal(err)
	}
	a := first.(*attachment)
	if a.Type != "image" || a.MimeType != "image/png" || a.FileName != "holiday-edited.png" || a.SrcURL != fileURL(a.Path) {
		t.Fatalf("wrong edited image metadata: %+v", a)
	}
	if filepath.Dir(a.Path) != filepath.Join(b.stateDir, "attachments") || filepath.Ext(a.Path) != ".png" {
		t.Fatal("edited image escaped the private attachment directory")
	}
	info, err := os.Stat(a.Path)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0600 {
		t.Fatalf("edited image must be a private regular file: %v", err)
	}
	second, err := b.prepareImageEdit("holiday.jpg")
	if err != nil || second.Path == a.Path {
		t.Fatal("editing must allocate a fresh file")
	}
	if err := b.discard(a.Path); err != nil {
		t.Fatal(err)
	}
}

func TestMultipleAttachmentsPersistAndProtectCurrentAndSavedDrafts(t *testing.T) {
	b, _ := testBackend(t, nil)
	dir := t.TempDir()
	paths := []string{filepath.Join(dir, "one.txt"), filepath.Join(dir, "two.txt")}
	for _, path := range paths {
		if err := os.WriteFile(path, []byte(path), 0600); err != nil {
			t.Fatal(err)
		}
	}
	result, err := b.handle(b.ctx, "stageAttachments", parameters{Paths: paths})
	if err != nil {
		t.Fatal(err)
	}
	files := result.([]*attachment)
	if len(files) != 2 || files[0].FileName != "one.txt" || files[1].FileName != "two.txt" {
		t.Fatalf("selection changed: %#v", files)
	}
	if _, err = b.handle(b.ctx, "saveDraft", parameters{ChatID: "chat", Text: "caption", Attachments: files}); err != nil {
		t.Fatal(err)
	}
	state, err := loadState(b.stateDir, false)
	if err != nil {
		t.Fatal(err)
	}
	if len(state.Drafts["chat"].Attachments) != 2 || state.Drafts["chat"].Text != "caption" {
		t.Fatalf("draft lost files: %#v", state.Drafts["chat"])
	}
	for _, file := range files {
		if b.discard(file.Path) == nil {
			t.Fatal("deleted a file referenced by a draft")
		}
	}
	backups := []savedDraft{{ID: "partial-send", Attachments: files[1:]}}
	if _, err = b.handle(b.ctx, "saveDraft", parameters{ChatID: "chat", SavedDrafts: &backups}); err != nil {
		t.Fatal(err)
	}
	if err = b.discard(files[0].Path); err != nil {
		t.Fatal(err)
	}
	if b.discard(files[1].Path) == nil {
		t.Fatal("deleted an unsent file in a backup")
	}
}

func TestMultipleAttachmentStagingRollsBackOnFailure(t *testing.T) {
	b, _ := testBackend(t, nil)
	dir := t.TempDir()
	path := filepath.Join(dir, "keep.txt")
	if err := os.WriteFile(path, []byte("original"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := b.stageMany([]string{path, filepath.Join(dir, "missing.txt")}); err == nil {
		t.Fatal("missing file accepted")
	}
	files, err := os.ReadDir(filepath.Join(b.stateDir, "attachments"))
	if err != nil || len(files) != 0 {
		t.Fatalf("partial copies leaked: %v %v", files, err)
	}
	if data, err := os.ReadFile(path); err != nil || string(data) != "original" {
		t.Fatal("source changed")
	}
}

func TestJSONLFramingAndDemoIsolation(t *testing.T) {
	t.Setenv("BEEPER_API_URL", "")
	dir := filepath.Join(t.TempDir(), "must-not-exist")
	var out bytes.Buffer
	b, err := newBackend(context.Background(), &out, dir, true)
	if err != nil {
		t.Fatal(err)
	}
	input := `not-json
{"id":1,"method":"saveDraft","params":{"chatID":"demo-camille","text":"émoji 💙\nsecond line"}}
{"id":2,"method":"getDraft","params":{"chatID":"demo-camille"}}
{"id":3,"method":"status"}
`
	if err = b.serve(strings.NewReader(input)); err != nil {
		t.Fatal(err)
	}
	s := bufio.NewScanner(&out)
	responses := []object{}
	for s.Scan() {
		var m object
		if json.Unmarshal(s.Bytes(), &m) != nil {
			t.Fatal("invalid frame")
		}
		responses = append(responses, m)
	}
	if len(responses) != 4 {
		t.Fatalf("got %d responses", len(responses))
	}
	if textField(mapField(responses[2], "result"), "text") != "émoji 💙\nsecond line" {
		t.Fatalf("draft did not roundtrip: %v", responses[2])
	}
	if textField(mapField(responses[3], "result"), "state") != "demo" {
		t.Fatal("demo not labelled")
	}
	if _, err = os.Stat(dir); !os.IsNotExist(err) {
		t.Fatal("demo wrote local state")
	}
}
func TestPublicRoutesPreservePaginationAndEscapedIDs(t *testing.T) {
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer test-token" {
			t.Error("missing token")
		}
		if r.URL.EscapedPath() != "/v1/chats/chat%2F%23/messages" {
			t.Errorf("unexpected escaped path %s", r.URL.EscapedPath())
		}
		if r.URL.Query().Get("cursor") != "opaque +/&=" || r.URL.Query().Get("direction") != "before" {
			t.Error("cursor changed")
		}
		jsonResponse(w, object{"items": []object{{"id": "m1", "seen": true}}, "hasMore": true, "oldestCursor": "next", "newestCursor": "first"})
	})
	r, err := b.handle(b.ctx, "messages", parameters{ChatID: "chat/#", Cursor: "opaque +/&=", Direction: "before"})
	if err != nil {
		t.Fatal(err)
	}
	page := r.(object)
	if !boolField(page, "hasMore") || textField(page, "oldestCursor") != "next" {
		t.Fatal("lost pagination")
	}
}
func TestConversationSearchPreservesQueryScopeAndOpaquePagination(t *testing.T) {
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/v1/messages/search" {
			t.Errorf("unexpected search route: %s %s", r.Method, r.URL.Path)
		}
		q := r.URL.Query()
		if q.Get("query") != "été café + / &" || q.Get("chatIDs") != "chat/#" {
			t.Errorf("query or conversation changed: %#v", q)
		}
		if q.Get("cursor") != "opaque +/&=" || q.Get("direction") != "before" {
			t.Errorf("pagination changed: %#v", q)
		}
		if q.Get("excludeLowPriority") != "false" || q.Get("includeMuted") != "true" {
			t.Errorf("explicit chat search must include muted and low-priority conversations: %#v", q)
		}
		jsonResponse(w, object{"items": []object{{"id": "match", "chatID": "chat/#", "text": "été café"}}, "hasMore": true, "oldestCursor": "next opaque"})
	})
	result, err := b.handle(b.ctx, "search", parameters{ChatID: "chat/#", Query: "été café + / &", Cursor: "opaque +/&=", Direction: "before"})
	if err != nil {
		t.Fatal(err)
	}
	page := result.(object)
	if !boolField(page, "hasMore") || textField(page, "oldestCursor") != "next opaque" {
		t.Fatal("search pagination was lost")
	}
}
func TestUnreadUsesPublicRouteAndPreservesManualFlag(t *testing.T) {
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.EscapedPath() != "/v1/chats/chat%2F%23/unread" {
			t.Errorf("unexpected unread route: %s %s", r.Method, r.URL.EscapedPath())
		}
		var body object
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil || len(body) != 0 {
			t.Errorf("marking a conversation unread needs an empty body: %#v, %v", body, err)
		}
		jsonResponse(w, object{"id": "chat/#", "unreadCount": 0, "isMarkedUnread": true})
	})
	r, err := b.handle(b.ctx, "unread", parameters{ChatID: "chat/#"})
	if err != nil {
		t.Fatal(err)
	}
	var chat object
	if err := json.Unmarshal(r.(json.RawMessage), &chat); err != nil {
		t.Fatal(err)
	}
	if !boolField(chat, "isMarkedUnread") || chat["unreadCount"] != float64(0) {
		t.Fatal("the manual unread flag must survive without manufacturing unread messages")
	}
}

func TestReadActionsRemainAvailableWhileBackgroundSlotsAreFull(t *testing.T) {
	release := make(chan struct{})
	started := make(chan struct{}, 8)
	actions := make(chan string, 2)
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/accounts" {
			started <- struct{}{}
			<-release
			jsonResponse(w, []object{})
			return
		}
		actions <- r.URL.Path
		jsonResponse(w, object{"id": "target"})
	})
	reader, writer := io.Pipe()
	done := make(chan error, 1)
	go func() { done <- b.serve(reader) }()
	defer func() {
		writer.Close()
		close(release)
		select {
		case err := <-done:
			if err != nil {
				t.Error(err)
			}
		case <-time.After(2 * time.Second):
			t.Error("request workers did not finish")
		}
		reader.Close()
	}()
	encoder := json.NewEncoder(writer)
	for id := 0; id < 8; id++ {
		if err := encoder.Encode(object{"id": id, "method": "accounts"}); err != nil {
			t.Fatal(err)
		}
	}
	for range 8 {
		select {
		case <-started:
		case <-time.After(2 * time.Second):
			t.Fatal("background requests did not fill the pool")
		}
	}
	for _, method := range []string{"read", "unread"} {
		if err := encoder.Encode(object{"id": method, "method": method, "params": object{"chatID": "target"}}); err != nil {
			t.Fatal(err)
		}
		select {
		case route := <-actions:
			if route != "/v1/chats/target/"+method {
				t.Errorf("unexpected route: %s", route)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("read-state action was blocked by background work")
		}
	}
}

func TestDemoUnreadPreservesMessageReceiptsAndCount(t *testing.T) {
	b, err := newBackend(context.Background(), io.Discard, t.TempDir(), true)
	if err != nil {
		t.Fatal(err)
	}
	chat := b.demoChats[0]
	chatID := textField(chat, "id")
	chat["unreadCount"] = 0
	b.demoMessages[chatID] = []object{{"id": "already-read", "isUnread": false, "seen": true}}
	if _, err := b.handle(b.ctx, "unread", parameters{ChatID: chatID}); err != nil {
		t.Fatal(err)
	}
	if !boolField(chat, "isMarkedUnread") || chat["unreadCount"] != 0 {
		t.Fatal("manual unread must not change the count")
	}
	message := b.demoMessages[chatID][0]
	if boolField(message, "isUnread") || !boolField(message, "seen") {
		t.Fatal("manual unread must not rewrite message receipts")
	}
	if _, err := b.handle(b.ctx, "read", parameters{ChatID: chatID}); err != nil {
		t.Fatal(err)
	}
	if boolField(chat, "isMarkedUnread") {
		t.Fatal("marking read must clear the manual unread flag")
	}
}

func TestReadUsesExplicitBoundaryAndSetViewDoesNotRead(t *testing.T) {
	for _, messageID := range []string{"", "message/#"} {
		t.Run("through="+messageID, func(t *testing.T) {
			var calls atomic.Int32
			b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				if r.Method != http.MethodPost || r.URL.EscapedPath() != "/v1/chats/chat%2F%23/read" {
					t.Errorf("unexpected read route: %s %s", r.Method, r.URL.EscapedPath())
				}
				var body object
				if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
					t.Error(err)
				}
				if textField(body, "messageID") != messageID {
					t.Errorf("read boundary changed: %#v", body)
				}
				if messageID == "" && len(body) != 0 {
					t.Errorf("manual read should cover the whole chat: %#v", body)
				}
				jsonResponse(w, object{"id": "chat/#", "unreadCount": 0})
			})
			if _, err := b.handle(b.ctx, "setView", parameters{ChatID: "chat/#", Focused: true, AtLatest: true}); err != nil {
				t.Fatal(err)
			}
			if calls.Load() != 0 {
				t.Fatal("viewing a chat must not send a read receipt")
			}
			if _, err := b.handle(b.ctx, "read", parameters{ChatID: "chat/#", MessageID: messageID}); err != nil {
				t.Fatal(err)
			}
			if calls.Load() != 1 {
				t.Fatalf("expected one explicit read request, got %d", calls.Load())
			}
		})
	}
}

func TestDemoReadBoundaryKeepsLaterIncomingMessagesUnread(t *testing.T) {
	b, err := newBackend(context.Background(), io.Discard, t.TempDir(), true)
	if err != nil {
		t.Fatal(err)
	}
	chatID := textField(b.demoChats[0], "id")
	b.demoChats[0]["isMarkedUnread"] = true
	b.demoMessages[chatID] = []object{
		{"id": "answered", "isUnread": true},
		{"id": "reply", "isSender": true},
		{"id": "new-arrival", "isUnread": true},
	}
	if _, err := b.handle(b.ctx, "read", parameters{ChatID: chatID, MessageID: "answered"}); err != nil {
		t.Fatal(err)
	}
	if b.demoChats[0]["unreadCount"] != 1 || boolField(b.demoChats[0], "isMarkedUnread") {
		t.Fatal("a reply must keep the later arrival unread and clear the manual unread flag")
	}
	if _, err := b.handle(b.ctx, "read", parameters{ChatID: chatID}); err != nil {
		t.Fatal(err)
	}
	if b.demoChats[0]["unreadCount"] != 0 {
		t.Fatal("manual read must clear all unread messages")
	}
}

func TestSendNeverRetriesAnUncertainResult(t *testing.T) {
	var calls atomic.Int32
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.WriteHeader(500)
		jsonResponse(w, object{"error": "upstream failed"})
	})
	_, err := b.handle(b.ctx, "send", parameters{ChatID: "chat", Text: "bonjour"})
	if safeError(err).Code != "send_uncertain" {
		t.Fatalf("got %v", err)
	}
	if calls.Load() != 1 {
		t.Fatalf("a mutation was repeated %d times", calls.Load())
	}
}

func TestRetrieveQuotedMessageUsesPublicRouteAndPlainText(t *testing.T) {
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.EscapedPath() != "/v1/chats/chat%2F%23/messages/$original%2F%23" {
			t.Errorf("unexpected message route %s %s", r.Method, r.URL.EscapedPath())
		}
		jsonResponse(w, object{"id": "$original/#", "chatID": "chat/#", "senderName": "Camille", "text": "<b>Quoted text</b> 🌿"})
	})
	r, err := b.handle(b.ctx, "message", parameters{ChatID: "chat/#", MessageID: "$original/#"})
	if err != nil {
		t.Fatal(err)
	}
	message := r.(object)
	if textField(message, "plainText") != "Quoted text 🌿" || textField(message, "senderName") != "Camille" {
		t.Fatalf("quote lost original content or sender: %v", message)
	}
}

func TestCredentialsAreNeverReturnedInErrorsOrFollowRedirects(t *testing.T) {
	b, server := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(503)
		jsonResponse(w, object{"error": "private body test-token"})
	})
	var out bytes.Buffer
	b.out = &out
	if err := b.serve(strings.NewReader("{\"id\":1,\"method\":\"accounts\"}\n")); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(out.String(), "test-token") || strings.Contains(out.String(), "private body") {
		t.Fatal("backend leaked API response diagnostics")
	}
	var followed atomic.Bool
	destination := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { followed.Store(true); jsonResponse(w, []object{}) }))
	defer destination.Close()
	redirect := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { http.Redirect(w, r, destination.URL, http.StatusFound) }))
	defer redirect.Close()
	c := apiClient(redirect.URL+"/", "test-token")
	var result json.RawMessage
	if err := c.Get(b.ctx, "v1/accounts", nil, &result); err == nil {
		t.Fatal("redirect unexpectedly accepted")
	}
	if followed.Load() {
		t.Fatal("authenticated client followed redirect")
	}
	_ = server
}
func TestControlRequestsDoNotWaitForNetwork(t *testing.T) {
	release := make(chan struct{})
	started := make(chan struct{})
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) { close(started); <-release; jsonResponse(w, []object{}) })
	reader, writer := io.Pipe()
	b.out = writer
	defer reader.Close()
	defer writer.Close()
	done := make(chan error, 1)
	go func() {
		done <- b.serve(strings.NewReader("{\"id\":1,\"method\":\"accounts\"}\n{\"id\":2,\"method\":\"setView\",\"params\":{\"chatID\":\"visible\",\"focused\":true,\"atLatest\":true}}\n"))
	}()
	line := make(chan string, 1)
	go func() {
		s := bufio.NewScanner(reader)
		for s.Scan() {
			line <- s.Text()
		}
	}()
	select {
	case result := <-line:
		var m object
		_ = json.Unmarshal([]byte(result), &m)
		if m["id"] != float64(2) {
			t.Error("control did not complete first")
		}
	case <-time.After(2 * time.Second):
		t.Error("control blocked behind HTTP")
	}
	b.mu.Lock()
	view := b.view
	b.mu.Unlock()
	if view.ChatID != "visible" || !view.Focused {
		t.Error("focus update missing")
	}
	close(release)
	<-started
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("request did not complete")
	}
}
func TestDraftsStagingAndDeletionBoundaries(t *testing.T) {
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) { t.Error("unexpected network") })
	original := filepath.Join(t.TempDir(), "photo.png")
	content := []byte("image content")
	if err := os.WriteFile(original, content, 0600); err != nil {
		t.Fatal(err)
	}
	a, err := b.stage(original, "")
	if err != nil {
		t.Fatal(err)
	}
	if a.Path == original || a.Type != "image" {
		t.Fatal("attachment not staged")
	}
	_, err = b.handle(b.ctx, "saveDraft", parameters{ChatID: "chat", Text: "brouillon", Attachment: a})
	if err != nil {
		t.Fatal(err)
	}
	s, err := loadState(b.stateDir, false)
	if err != nil {
		t.Fatal(err)
	}
	if s.Drafts["chat"].Attachment.Path != a.Path || s.Drafts["chat"].Text != "brouillon" {
		t.Fatal("draft not durable")
	}
	info, err := os.Stat(filepath.Join(b.stateDir, "state.json"))
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatal("private state permissions missing")
	}
	if b.discard(original) == nil {
		t.Fatal("would delete user file")
	}
	if b.discard(a.Path) == nil {
		t.Fatal("would delete in-use attachment")
	}
	_, _ = b.handle(b.ctx, "saveDraft", parameters{ChatID: "chat"})
	if err = b.discard(a.Path); err != nil {
		t.Fatal(err)
	}
	if _, err = os.Stat(original); err != nil {
		t.Fatal("original modified")
	}
}
func TestSavedSendDraftsSurviveRestartAndAreNotOverwrittenByLegacyDraftUpdates(t *testing.T) {
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) { t.Error("drafts must stay local") })
	saved := []savedDraft{{ID: "in-flight", Text: "Original é🙂", ReplyToMessageID: "original-message"}}
	if _, err := b.handle(b.ctx, "saveDraft", parameters{ChatID: "chat", Text: "Next draft", SavedDrafts: &saved}); err != nil {
		t.Fatal(err)
	}
	// Recording and older callers may update the live draft without supplying backups.
	if _, err := b.handle(b.ctx, "saveDraft", parameters{ChatID: "chat", Text: "Newer next draft"}); err != nil {
		t.Fatal(err)
	}
	state, err := loadState(b.stateDir, false)
	if err != nil {
		t.Fatal(err)
	}
	d := state.Drafts["chat"]
	if d.Text != "Newer next draft" || len(d.SavedDrafts) != 1 || d.SavedDrafts[0].Text != "Original é🙂" || d.SavedDrafts[0].ReplyToMessageID != "original-message" {
		t.Fatalf("draft and submitted payload were not kept separate: %#v", d)
	}
	b.state = state
	result, err := b.handle(b.ctx, "getDraft", parameters{ChatID: "chat"})
	if err != nil || len(result.(draft).SavedDrafts) != 1 {
		t.Fatal("backup unavailable after restart", err)
	}
	empty := []savedDraft{}
	if _, err := b.handle(b.ctx, "saveDraft", parameters{ChatID: "chat", Text: d.Text, SavedDrafts: &empty}); err != nil {
		t.Fatal(err)
	}
	state, err = loadState(b.stateDir, false)
	if err != nil || len(state.Drafts["chat"].SavedDrafts) != 0 || state.Drafts["chat"].Text != d.Text {
		t.Fatal("confirmation must remove only its backup", err)
	}
}

func TestSubmittedDraftAttachmentRemainsProtectedUntilItsBackupIsRetired(t *testing.T) {
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) { t.Error("unexpected network") })
	original := filepath.Join(t.TempDir(), "saved.png")
	if err := os.WriteFile(original, []byte("fixture image"), 0600); err != nil {
		t.Fatal(err)
	}
	a, err := b.stage(original, "")
	if err != nil {
		t.Fatal(err)
	}
	saved := []savedDraft{{ID: "pending", Attachment: a}}
	if _, err := b.handle(b.ctx, "saveDraft", parameters{ChatID: "chat", SavedDrafts: &saved}); err != nil {
		t.Fatal(err)
	}
	if b.discard(a.Path) == nil {
		t.Fatal("must not delete an attachment used by an in-flight or recoverable send")
	}
	empty := []savedDraft{}
	if _, err := b.handle(b.ctx, "saveDraft", parameters{ChatID: "chat", SavedDrafts: &empty}); err != nil {
		t.Fatal(err)
	}
	if err := b.discard(a.Path); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(original); err != nil {
		t.Fatal("original user file was touched", err)
	}
}

func TestSendPreservesOriginalAttachmentName(t *testing.T) {
	var received object
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/assets/upload":
			jsonResponse(w, object{"uploadID": "uploaded-file"})
		case "/v1/chats/chat/messages":
			if err := json.NewDecoder(r.Body).Decode(&received); err != nil {
				t.Error(err)
			}
			jsonResponse(w, object{"chatID": "chat"})
		default:
			t.Errorf("unexpected request: %s", r.URL.Path)
		}
	})
	path := filepath.Join(t.TempDir(), "résumé.txt")
	if err := os.WriteFile(path, []byte("bonjour"), 0600); err != nil {
		t.Fatal(err)
	}
	a, err := b.stage(path, "")
	if err != nil {
		t.Fatal(err)
	}
	// Omitting a type must let Beeper detect it, not send an invalid empty enum.
	a.Type = ""
	if _, err = b.send(b.ctx, parameters{ChatID: "chat", Attachment: a}); err != nil {
		t.Fatal(err)
	}
	file := mapField(received, "attachment")
	if textField(file, "fileName") != "résumé.txt" || textField(file, "uploadID") != "uploaded-file" {
		t.Fatalf("attachment metadata lost: %#v", file)
	}
	if _, exists := file["type"]; exists {
		t.Fatal("empty type must be omitted")
	}
}

func TestUploadUsesOfficialMultipartEndpoint(t *testing.T) {
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "POST" || r.URL.Path != "/v1/assets/upload" {
			t.Error("wrong endpoint")
		}
		f, header, err := r.FormFile("file")
		if err != nil {
			t.Error(err)
			return
		}
		defer f.Close()
		if r.ContentLength <= header.Size || header.Filename != "vocal.ogg" {
			t.Errorf("missing upload length or file name: %d, %q", r.ContentLength, header.Filename)
		}
		data, _ := io.ReadAll(f)
		if string(data) != "voice bytes" {
			t.Error("corrupted upload")
		}
		jsonResponse(w, object{"uploadID": "upload-1", "mimeType": "audio/ogg"})
	})
	file := filepath.Join(t.TempDir(), "vocal.ogg")
	_ = os.WriteFile(file, []byte("voice bytes"), 0600)
	r, err := b.upload(b.ctx, file)
	if err != nil || r.UploadID != "upload-1" {
		t.Fatalf("upload failed: %v", err)
	}
}

type capturedNotification struct {
	title, body, image, network string
	target                      object
	silent                      bool
}
type fakeNotifications struct {
	mu       sync.Mutex
	items    []capturedNotification
	received chan struct{}
}

func (n *fakeNotifications) send(title, body, image, network string, target object, silent bool) {
	n.mu.Lock()
	n.items = append(n.items, capturedNotification{title, body, image, network, target, silent})
	n.mu.Unlock()
	if n.received != nil {
		select {
		case n.received <- struct{}{}:
		default:
		}
	}
}
func (n *fakeNotifications) close()     {}
func (n *fakeNotifications) count() int { n.mu.Lock(); defer n.mu.Unlock(); return len(n.items) }

func TestNotificationBatchUsesOneChatLookupAndPersistsEveryID(t *testing.T) {
	var calls atomic.Int32
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		jsonResponse(w, object{"id": "chat", "title": "Camille"})
	})
	n := &fakeNotifications{}
	b.notifications = n
	since := time.Now().Add(-time.Minute)
	now := time.Now().Format(time.RFC3339Nano)
	first := object{"id": "one", "timestamp": now, "text": "Bonjour"}
	second := object{"id": "two", "timestamp": now, "text": "Ça va ?"}
	outgoing := object{"id": "three", "timestamp": now, "isSender": true}
	b.considerMessages(b.ctx, "chat", since, first, first, outgoing, second)
	state, err := loadState(b.stateDir, false)
	if err != nil {
		t.Fatal(err)
	}
	if len(state.Seen) != 3 {
		t.Fatalf("expected all three messages on disk, got %v", state.Seen)
	}
	b.state = state
	b.considerMessages(b.ctx, "chat", since, first, second)
	if calls.Load() != 1 || n.count() != 2 || n.items[0].body != "Bonjour" || n.items[1].body != "Ça va ?" {
		t.Fatalf("got %d chat lookups and notifications %+v", calls.Load(), n.items)
	}
}

func TestNotificationsAreDurableAndKeepSoundForVisibleChats(t *testing.T) {
	var isMuted atomic.Bool
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		jsonResponse(w, object{"id": "chat", "title": "Camille", "isMuted": isMuted.Load()})
	})
	n := &fakeNotifications{}
	b.notifications = n
	since := time.Now().Add(-time.Minute)
	m := func(id string) object {
		return object{"id": id, "text": "bonjour", "senderName": "Camille", "type": "TEXT", "timestamp": time.Now().Format(time.RFC3339Nano)}
	}
	b.considerMessages(b.ctx, "chat", since, m("one"))
	b.considerMessages(b.ctx, "chat", since, m("one"))
	if n.count() != 1 {
		t.Fatal("duplicate notification")
	}
	s, err := loadState(b.stateDir, false)
	if err != nil {
		t.Fatal(err)
	}
	b.state = s
	b.considerMessages(b.ctx, "chat", since, m("one"))
	if n.count() != 1 {
		t.Fatal("duplicate after restart")
	}
	b.view = parameters{ChatID: "chat", Focused: true, AtLatest: true}
	b.considerMessages(b.ctx, "chat", since, m("two"))
	if n.count() != 2 || n.items[1].silent {
		t.Fatal("the visible chat must still produce an audible arrival for the shell")
	}
	b.view.Focused = false
	b.considerMessages(b.ctx, "chat", since, m("three"))
	if n.count() != 3 || n.items[2].silent {
		t.Fatal("background view suppressed notification")
	}
	isMuted.Store(true)
	b.considerMessages(b.ctx, "chat", since, m("four"))
	if n.count() != 3 {
		t.Fatal("muted chat notified")
	}
}
func TestNotificationAvatarFollowsTheSender(t *testing.T) {
	people := func(items ...object) object {
		list := make([]any, len(items))
		for i, item := range items {
			list[i] = map[string]any(item)
		}
		return object{"items": list}
	}
	camille := object{"id": "camille", "imgURL": "/avatars/camille.jpg"}
	self := object{"id": "me", "isSelf": true, "imgURL": "/avatars/me.jpg"}
	for _, tc := range []struct {
		name          string
		chat, message object
		want          string
	}{
		{"direct chat without a photo of its own", object{"type": "single", "participants": people(self, camille)},
			object{"senderID": "camille"}, "/avatars/camille.jpg"},
		{"unknown sender in a direct chat", object{"type": "single", "participants": people(self, camille)},
			object{}, "/avatars/camille.jpg"},
		{"direct chat photo", object{"type": "single", "imgURL": "/avatars/chat.jpg", "participants": people(self)},
			object{"senderID": "camille"}, "/avatars/chat.jpg"},
		{"group sender", object{"type": "group", "imgURL": "/avatars/group.jpg", "participants": people(self, camille)},
			object{"senderID": "camille"}, "/avatars/camille.jpg"},
		{"group sender without a photo", object{"type": "group", "imgURL": "/avatars/group.jpg", "participants": people(self, object{"id": "noe"})},
			object{"senderID": "noe"}, "/avatars/group.jpg"},
		{"group without any photo", object{"type": "group", "participants": people(self, camille)},
			object{"senderID": "noe"}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := notificationAvatar(tc.chat, tc.message); got != tc.want {
				t.Fatalf("got %q, want %q", got, tc.want)
			}
		})
	}
}
func TestNotificationImageIsALocalFileURI(t *testing.T) {
	dir := t.TempDir()
	avatar := filepath.Join(dir, "Camille Martin.jpg")
	if err := os.WriteFile(avatar, []byte("jpeg"), 0600); err != nil {
		t.Fatal(err)
	}
	var downloads atomic.Int32
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		var request object
		_ = json.NewDecoder(r.Body).Decode(&request)
		if r.Method != "POST" || r.URL.Path != "/v1/assets/download" {
			http.NotFound(w, r)
			return
		}
		downloads.Add(1)
		if request["url"] == "mxc://beeper.local/camille" {
			jsonResponse(w, object{"srcURL": fileURL(avatar)})
			return
		}
		jsonResponse(w, object{"error": "not found"})
	})
	want := "file://" + strings.ReplaceAll(avatar, " ", "%20")
	for source, expected := range map[string]string{
		avatar: want, fileURL(avatar): want, "mxc://beeper.local/camille": want,
		"mxc://beeper.local/missing": "", filepath.Join(dir, "missing.jpg"): "", dir: "", "": "",
	} {
		if got := b.notificationImage(b.ctx, source); got != expected {
			t.Errorf("%q: got %q, want %q", source, got, expected)
		}
	}
	if downloads.Load() != 2 {
		t.Fatalf("only media URLs use the assets endpoint, got %d downloads", downloads.Load())
	}
}
func TestDirectChatNotificationUsesTheParticipantPhoto(t *testing.T) {
	avatar := filepath.Join(t.TempDir(), "camille.jpg")
	if err := os.WriteFile(avatar, []byte("jpeg"), 0600); err != nil {
		t.Fatal(err)
	}
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		jsonResponse(w, object{"id": "chat", "title": "Camille", "type": "single", "imgURL": nil, "network": "Instagram",
			"participants": object{"items": []object{{"id": "me", "isSelf": true}, {"id": "camille", "imgURL": fileURL(avatar)}}}})
	})
	n := &fakeNotifications{}
	b.notifications = n
	b.considerMessages(b.ctx, "chat", time.Now().Add(-time.Minute), object{"id": "one", "text": "bonjour", "senderID": "camille", "senderName": "Camille",
		"type": "TEXT", "timestamp": time.Now().Format(time.RFC3339Nano)})
	if n.count() != 1 || n.items[0].image != fileURL(avatar) {
		t.Fatalf("direct chat notification must carry the contact's photo, got %+v", n.items)
	}
	if n.items[0].network != "Instagram" {
		t.Fatalf("the notification must name the conversation's network for its badge, got %q", n.items[0].network)
	}
}
func TestNotificationCandidatesExcludeHistoricalAndMutatedMessages(t *testing.T) {
	since := time.Now().Add(-time.Minute)
	for _, tc := range []struct {
		name   string
		change object
	}{{"own", object{"isSender": true}}, {"edit", object{"editedTimestamp": time.Now().Format(time.RFC3339Nano)}}, {"history", object{"timestamp": since.Add(-time.Hour).Format(time.RFC3339Nano)}}, {"reaction", object{"type": "REACTION"}}, {"deleted", object{"isDeleted": true}}, {"read", object{"isUnread": false}}, {"hidden", object{"isHidden": true}}} {
		t.Run(tc.name, func(t *testing.T) {
			m := object{"id": "message", "timestamp": time.Now().Format(time.RFC3339Nano), "type": "TEXT"}
			for k, v := range tc.change {
				m[k] = v
			}
			if notificationCandidate(m, since) {
				t.Fatal("should not notify")
			}
		})
	}
	if !muted(object{"snooze": object{"snoozeUntil": time.Now().Add(time.Hour).Format(time.RFC3339Nano)}}) {
		t.Fatal("snooze ignored")
	}
}
func TestResyncDoesNotLoseSummaryOnPartialFailure(t *testing.T) {
	var failed atomic.Bool
	now := time.Now().Format(time.RFC3339Nano)
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("cursor") != "" {
			if !failed.Swap(true) {
				w.WriteHeader(http.StatusServiceUnavailable)
				jsonResponse(w, object{"error": "temporarily unavailable"})
				return
			}
			jsonResponse(w, demoPage(nil))
			return
		}
		preview := object{"id": "m", "timestamp": now}
		jsonResponse(w, object{"items": []object{
			{"id": "one", "unreadCount": 2, "preview": preview},
			{"id": "two", "unreadCount": 3, "isLowPriority": true, "preview": preview},
			{"id": "three", "unreadCount": 4, "isMuted": true, "preview": preview},
		}, "hasMore": true, "oldestCursor": "next"})
	})
	n := &fakeNotifications{}
	b.notifications = n
	since := time.Now().Add(-time.Minute)
	if err := b.resync(b.ctx, b.client, true, since); err == nil || len(b.state.Seen) != 0 || n.count() != 0 {
		t.Fatal("incomplete sync committed unseen previews")
	}
	if err := b.resync(b.ctx, b.client, true, since); err != nil {
		t.Fatal(err)
	}
	if n.count() != 1 || !n.items[0].silent || n.items[0].body != "2 unread message(s) in 1 conversation(s)" {
		t.Fatalf("wrong summary after retry: %+v", n.items)
	}
}

func TestResyncPaginatesSilentlyAndOnlySummarizesOnce(t *testing.T) {
	var calls atomic.Int32
	now := time.Now().Format(time.RFC3339Nano)
	b, _ := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		id := "first"
		more := true
		cursor := "next"
		if r.URL.Query().Get("cursor") == "next" {
			id = "second"
			more = false
			cursor = ""
		}
		jsonResponse(w, object{"items": []object{{"id": id, "unreadCount": 2, "preview": object{"id": "m-" + id, "timestamp": now}}}, "hasMore": more, "oldestCursor": cursor})
	})
	n := &fakeNotifications{}
	b.notifications = n
	if err := b.resync(b.ctx, b.client, false, time.Now().Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	if calls.Load() != 2 || n.count() != 0 {
		t.Fatal("initial sync was not silent/paginated")
	}
	if err := b.resync(b.ctx, b.client, true, time.Now().Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	if n.count() != 0 {
		t.Fatal("already seen messages summarized again")
	}
	b.state.Seen = map[string]int64{}
	if err := b.resync(b.ctx, b.client, true, time.Now().Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	if n.count() != 1 || !n.items[0].silent {
		t.Fatal("missing silent catch-up summary")
	}
}
func TestWebSocketUsesDocumentedSubscriptionAndCancels(t *testing.T) {
	receivedSubscription := make(chan object, 1)
	upgrader := websocket.Upgrader{}
	b, server := testBackend(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/accounts":
			jsonResponse(w, []object{})
		case "/v1/chats":
			jsonResponse(w, demoPage([]object{}))
		case "/v1/chats/chat":
			jsonResponse(w, object{"id": "chat", "title": "Camille"})
		case "/v1/ws":
			if r.Header.Get("Authorization") != "Bearer test-token" {
				t.Error("websocket not authenticated")
			}
			c, err := upgrader.Upgrade(w, r, nil)
			if err != nil {
				t.Error(err)
				return
			}
			defer c.Close()
			var sub object
			if c.ReadJSON(&sub) != nil {
				return
			}
			receivedSubscription <- sub
			_ = c.WriteJSON(object{"type": "ready", "version": 1})
			_ = c.WriteJSON(object{"type": "message.upserted", "seq": 1, "chatID": "chat", "entries": []object{{"id": "live", "text": "bonjour", "type": "TEXT", "timestamp": time.Now().Add(time.Second).Format(time.RFC3339Nano)}}})
			for {
				if _, _, err = c.ReadMessage(); err != nil {
					return
				}
			}
		default:
			t.Errorf("unexpected route %s", r.URL.Path)
		}
	})
	b.baseURL = server.URL + "/"
	n := &fakeNotifications{received: make(chan struct{}, 1)}
	b.notifications = n
	ctx, cancel := context.WithCancel(b.ctx)
	done := make(chan struct{})
	go func() { b.runStream(ctx, b.client, "test-token"); close(done) }()
	defer cancel()
	select {
	case sub := <-receivedSubscription:
		if textField(sub, "type") != "subscriptions.set" {
			t.Fatal("wrong subscription")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("did not subscribe")
	}
	select {
	case <-n.received:
	case <-time.After(3 * time.Second):
		t.Fatal("live message not notified")
	}
	cancel()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("stream leaked after cancellation")
	}
}
