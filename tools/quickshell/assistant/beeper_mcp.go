package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
)

// Beeper tools for the chat: find chats, read and search messages, write a
// draft in the Messages panel, send a text. They use Beeper Desktop's local API with the token the Messages
// panel keeps in the keyring, so the agent never sees it. Reading never
// marks a chat as read.

const beeperAPIDefaultBase = "http://localhost:23373/v1"

// The Messages panel's own limit for a staged attachment.
const beeperAttachmentMaxBytes = 500 * 1024 * 1024

func beeperToolDefinitions() []object {
	str := func(desc string) object { return object{"type": "string", "description": desc} }
	integer := func(desc string) object { return object{"type": "integer", "description": desc} }
	read := object{"readOnlyHint": true, "destructiveHint": false, "openWorldHint": false}
	send := object{"readOnlyHint": false, "destructiveHint": false, "openWorldHint": true}
	draft := object{"readOnlyHint": false, "destructiveHint": false, "openWorldHint": false}
	return []object{
		{
			"name":        "search_chats",
			"annotations": read,
			"description": "Find Beeper chats (WhatsApp, Messenger, Instagram, Telegram, SMS…) by title or participant name. Without a query, lists the most recent chats. Returns chatID, title and network.",
			"inputSchema": object{"type": "object", "properties": object{
				"query":      str("Words from the chat title or a participant's name, e.g. 'Maman'. Optional."),
				"unreadOnly": object{"type": "boolean", "description": "Only chats with unread messages."},
				"limit":      integer("Max chats to return (1-50, default 10)."),
			}},
		},
		{
			"name":        "list_messages",
			"annotations": read,
			"description": "Read the latest messages of a Beeper chat, oldest first. Pass olderCursor from a previous result to read further back. Does not mark the chat as read.",
			"inputSchema": object{"type": "object", "properties": object{
				"chatID":      str("Chat ID from search_chats."),
				"olderCursor": str("Cursor from a previous list_messages result, to read older messages."),
			}, "required": []string{"chatID"}},
		},
		{
			"name":        "search_messages",
			"annotations": read,
			"description": "Search words in all Beeper messages, or in one chat. Returns the matching messages with their chat.",
			"inputSchema": object{"type": "object", "properties": object{
				"query":      str("Words the messages contain."),
				"chatID":     str("Only search this chat. Optional."),
				"sender":     str("'me', 'others', or a sender ID. Optional."),
				"dateAfter":  str("Only messages after this ISO 8601 date. Optional."),
				"dateBefore": str("Only messages before this ISO 8601 date. Optional."),
				"limit":      integer("Max messages to return (1-50, default 20)."),
			}, "required": []string{"query"}},
		},
		{
			"name":        "draft_message",
			"annotations": draft,
			"description": "Write a message as a draft in a Beeper chat, with optional files, and open that chat, so the user reviews and sends it themselves. The default way to write a message or share a file for the user. Refused when the chat already holds a draft. chatTitle must be the exact title returned by search_chats.",
			"inputSchema": object{"type": "object", "properties": object{
				"chatID":           str("Chat ID from search_chats."),
				"chatTitle":        str("Exact title of that chat, as returned by search_chats."),
				"text":             str("Message text (plain text or Markdown). Optional when files are attached."),
				"attachments":      object{"type": "array", "items": object{"type": "string"}, "description": "Absolute paths of local files to attach (images, videos, audio, documents). Optional."},
				"replyToMessageID": str("Message ID to reply to. Optional."),
			}, "required": []string{"chatID", "chatTitle"}},
		},
		{
			"name":        "send_message",
			"annotations": send,
			"description": "Send a text message in a Beeper chat right away, only when the user explicitly asked to send it; otherwise use draft_message. The user confirms it first. chatTitle must be the exact title returned by search_chats.",
			"inputSchema": object{"type": "object", "properties": object{
				"chatID":           str("Chat ID from search_chats."),
				"chatTitle":        str("Exact title of that chat, as returned by search_chats; shown to the user."),
				"text":             str("Message text (plain text or Markdown)."),
				"replyToMessageID": str("Message ID to reply to. Optional."),
			}, "required": []string{"chatID", "chatTitle", "text"}},
		},
	}
}

func (s *workspaceMCPServer) callBeeperTool(ctx context.Context, name string, args map[string]any) (any, error) {
	switch name {
	case "search_chats":
		return s.beeperSearchChats(ctx, args)
	case "list_messages":
		return s.beeperListMessages(ctx, args)
	case "search_messages":
		return s.beeperSearchMessages(ctx, args)
	case "draft_message":
		return s.beeperDraftMessage(ctx, args)
	case "send_message":
		return s.beeperSendMessage(ctx, args)
	}
	return nil, fmt.Errorf("unknown Beeper tool: %s", name)
}

// beeperToken reads the Messages panel's token, or BEEPER_ACCESS_TOKEN.
func (s *workspaceMCPServer) beeperToken(ctx context.Context) (string, error) {
	if s.readToken != nil {
		return s.readToken(ctx)
	}
	if token := strings.TrimSpace(os.Getenv("BEEPER_ACCESS_TOKEN")); token != "" {
		return token, nil
	}
	raw, err := exec.CommandContext(ctx, "secret-tool", "lookup", "application", "quickshell-beeper", "service", "beeper-api").Output()
	if token := strings.TrimSpace(string(raw)); err == nil && token != "" {
		return token, nil
	}
	return "", errors.New("No Beeper token: connect the Messages panel to Beeper first (or unlock the keyring).")
}

// beeperBase accepts only a local Beeper API address.
func beeperBase() string {
	raw := strings.TrimSpace(os.Getenv("BEEPER_API_URL"))
	if raw == "" {
		return beeperAPIDefaultBase
	}
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.User != nil ||
		(u.Hostname() != "localhost" && u.Hostname() != "127.0.0.1" && u.Hostname() != "::1") {
		return beeperAPIDefaultBase
	}
	return strings.TrimRight(u.String(), "/") + "/v1"
}

type beeperStatusError struct {
	status  int
	message string
}

func (e beeperStatusError) Error() string {
	if e.message != "" && e.status != http.StatusUnauthorized {
		return "Beeper: " + e.message
	}
	switch e.status {
	case http.StatusUnauthorized, http.StatusForbidden:
		return "Beeper refused the token: reconnect the Messages panel to Beeper."
	case http.StatusNotFound:
		return "Beeper did not find this chat or message."
	}
	return fmt.Sprintf("Beeper API HTTP %d", e.status)
}

func (s *workspaceMCPServer) beeperDo(ctx context.Context, method, path string, query url.Values, payload, out any) error {
	token, err := s.beeperToken(ctx)
	if err != nil {
		return err
	}
	var body io.Reader
	if payload != nil {
		data, err := json.Marshal(payload)
		if err != nil {
			return err
		}
		body = bytes.NewReader(data)
	}
	full := strings.TrimRight(s.apiBase, "/") + path
	if len(query) > 0 {
		full += "?" + query.Encode()
	}
	req, err := http.NewRequestWithContext(ctx, method, full, body)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Accept", "application/json")
	if payload != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := s.httpClient.Do(req)
	if err != nil {
		return errors.New("Beeper Desktop is not reachable: is it running with its local API enabled?")
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, workspaceMaxResponse))
	if err != nil {
		return err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		var apiErr struct {
			Message string `json:"message"`
		}
		_ = json.Unmarshal(data, &apiErr)
		return beeperStatusError{resp.StatusCode, clipMultiline(apiErr.Message, 300)}
	}
	if out != nil && len(data) > 0 {
		return json.Unmarshal(data, out)
	}
	return nil
}

type beeperChat struct {
	ID           string `json:"id"`
	Title        string `json:"title"`
	Network      string `json:"network"`
	Type         string `json:"type"`
	UnreadCount  int    `json:"unreadCount"`
	LastActivity string `json:"lastActivity"`
	IsMuted      bool   `json:"isMuted"`
	Participants struct {
		Total int `json:"total"`
	} `json:"participants"`
}

type beeperMessage struct {
	ID          string `json:"id"`
	ChatID      string `json:"chatID"`
	SenderName  string `json:"senderName"`
	IsSender    bool   `json:"isSender"`
	Timestamp   string `json:"timestamp"`
	Type        string `json:"type"`
	Text        string `json:"text"`
	IsDeleted   bool   `json:"isDeleted"`
	SortKey     string `json:"sortKey"`
	Attachments []struct {
		Type     string `json:"type"`
		FileName string `json:"fileName"`
	} `json:"attachments"`
}

func formatBeeperChat(c beeperChat) object {
	out := object{"chatID": c.ID, "title": c.Title, "network": c.Network, "type": c.Type, "lastActivity": c.LastActivity}
	if c.UnreadCount > 0 {
		out["unreadCount"] = c.UnreadCount
	}
	if c.IsMuted {
		out["muted"] = true
	}
	if c.Type == "group" {
		out["participantCount"] = c.Participants.Total
	}
	return out
}

func formatBeeperMessage(m beeperMessage) object {
	sender := m.SenderName
	if m.IsSender {
		sender = "me"
	}
	out := object{"messageID": m.ID, "sender": sender, "time": m.Timestamp}
	if m.IsDeleted {
		out["deleted"] = true
		return out
	}
	if text := strings.TrimSpace(m.Text); text != "" {
		out["text"] = clipMultiline(text, 4000)
	}
	if m.Type != "" && m.Type != "TEXT" {
		out["type"] = strings.ToLower(m.Type)
	}
	if len(m.Attachments) > 0 {
		names := make([]string, 0, len(m.Attachments))
		for _, a := range m.Attachments {
			name := a.FileName
			if name == "" {
				name = a.Type
			}
			names = append(names, name)
		}
		out["attachments"] = names
	}
	return out
}

func boundedLimit(args map[string]any, fallback, max int) int {
	n := argInt(args, fallback, "limit")
	if n < 1 {
		return fallback
	}
	return min(n, max)
}

func (s *workspaceMCPServer) beeperSearchChats(ctx context.Context, args map[string]any) (any, error) {
	limit := boundedLimit(args, 10, 50)
	q := url.Values{"limit": {fmt.Sprint(limit)}}
	if argBool(args, "unreadOnly") {
		q.Set("unreadOnly", "true")
	}
	query := argString(args, "query")
	// Titles first (named groups, contact names), then participant names.
	scopes := []string{""}
	if query != "" {
		q.Set("query", query)
		scopes = []string{"titles", "participants"}
	}
	chats := []object{}
	seen := map[string]bool{}
	for i, scope := range scopes {
		if scope != "" {
			q.Set("scope", scope)
		}
		var page struct {
			Items []beeperChat `json:"items"`
		}
		if err := s.beeperDo(ctx, http.MethodGet, "/chats/search", q, nil, &page); err != nil {
			if i == 0 {
				return nil, err
			}
			break
		}
		for _, c := range page.Items {
			if !seen[c.ID] && len(chats) < limit {
				seen[c.ID] = true
				chats = append(chats, formatBeeperChat(c))
			}
		}
	}
	return object{"chats": chats}, nil
}

func (s *workspaceMCPServer) beeperChat(ctx context.Context, chatID string) (beeperChat, error) {
	var chat beeperChat
	err := s.beeperDo(ctx, http.MethodGet, "/chats/"+url.PathEscape(chatID), nil, nil, &chat)
	return chat, err
}

func (s *workspaceMCPServer) beeperListMessages(ctx context.Context, args map[string]any) (any, error) {
	chatID := argString(args, "chatID")
	if chatID == "" {
		return nil, errors.New("chatID is required (use search_chats).")
	}
	chat, err := s.beeperChat(ctx, chatID)
	if err != nil {
		return nil, err
	}
	q := url.Values{}
	if cursor := argString(args, "olderCursor"); cursor != "" {
		q.Set("cursor", cursor)
		q.Set("direction", "before")
	}
	var page struct {
		Items        []beeperMessage `json:"items"`
		HasMore      bool            `json:"hasMore"`
		OldestCursor string          `json:"oldestCursor"`
	}
	if err := s.beeperDo(ctx, http.MethodGet, "/chats/"+url.PathEscape(chatID)+"/messages", q, nil, &page); err != nil {
		return nil, err
	}
	sortBeeperMessages(page.Items)
	messages := make([]object, 0, len(page.Items))
	for _, m := range page.Items {
		messages = append(messages, formatBeeperMessage(m))
	}
	out := object{"chat": formatBeeperChat(chat), "messages": messages}
	if page.HasMore && page.OldestCursor != "" {
		out["olderCursor"] = page.OldestCursor
	}
	return out, nil
}

// sortBeeperMessages puts messages oldest first.
func sortBeeperMessages(items []beeperMessage) {
	sort.SliceStable(items, func(i, j int) bool { return items[i].Timestamp < items[j].Timestamp })
}

func (s *workspaceMCPServer) beeperSearchMessages(ctx context.Context, args map[string]any) (any, error) {
	query := argString(args, "query")
	if query == "" {
		return nil, errors.New("query is required.")
	}
	q := url.Values{"query": {query}, "limit": {fmt.Sprint(boundedLimit(args, 20, 50))}}
	if chatID := argString(args, "chatID"); chatID != "" {
		q.Set("chatIDs", chatID)
	}
	for _, key := range []string{"sender", "dateAfter", "dateBefore"} {
		if v := argString(args, key); v != "" {
			q.Set(key, v)
		}
	}
	var page struct {
		Items []beeperMessage       `json:"items"`
		Chats map[string]beeperChat `json:"chats"`
	}
	if err := s.beeperDo(ctx, http.MethodGet, "/messages/search", q, nil, &page); err != nil {
		return nil, err
	}
	messages := make([]object, 0, len(page.Items))
	for _, m := range page.Items {
		out := formatBeeperMessage(m)
		out["chatID"] = m.ChatID
		if chat, ok := page.Chats[m.ChatID]; ok {
			out["chatTitle"] = chat.Title
			out["network"] = chat.Network
		}
		messages = append(messages, out)
	}
	return object{"messages": messages}, nil
}

// beeperDraftMessage leaves the text in the Messages panel's composer for
// that chat; the user sends it.
func (s *workspaceMCPServer) beeperDraftMessage(ctx context.Context, args map[string]any) (any, error) {
	chatID := argString(args, "chatID")
	title := strings.TrimSpace(argString(args, "chatTitle"))
	text := rawStringArg(args, "text")
	files := append([]string{}, argStringSlice(args, "attachments")...)
	if chatID == "" || (strings.TrimSpace(text) == "" && len(files) == 0) {
		return nil, errors.New("chatID and a text or attachments are required.")
	}
	// The panel copies the files later: report the ones it would refuse now.
	for _, path := range files {
		info, err := os.Stat(path)
		if !filepath.IsAbs(path) || err != nil || !info.Mode().IsRegular() || info.Size() > beeperAttachmentMaxBytes {
			return nil, fmt.Errorf("Not drafted: %q is not a readable local file under 500 MiB (absolute path required).", path)
		}
	}
	chat, err := s.beeperChat(ctx, chatID)
	if err != nil {
		return nil, err
	}
	if !strings.EqualFold(strings.TrimSpace(chat.Title), title) {
		return nil, fmt.Errorf("Not drafted: chat %s is titled %q, not %q. Check the recipient.", chatID, chat.Title, title)
	}
	request, _ := json.Marshal(object{"chatID": chatID, "text": text, "replyToMessageID": argString(args, "replyToMessageID"), "attachments": files})
	propose := s.panelDraft
	if propose == nil {
		propose = proposePanelDraft
	}
	result, err := propose(ctx, chatID, string(request))
	if err != nil {
		return nil, err
	}
	switch result {
	case "ok":
		return object{"drafted": true, "chatTitle": chat.Title, "network": chat.Network, "attachments": len(files),
			"note": "The chat is open with the draft; the user sends it."}, nil
	case "draft_exists":
		return nil, fmt.Errorf("Not drafted: %q already holds a draft the user is writing. Give the text in your reply instead.", chat.Title)
	}
	return nil, fmt.Errorf("The Messages panel refused the draft (%s).", result)
}

// proposePanelDraft hands the draft to the running shell. The shell only
// knows the drafts of chats opened since it started, so the ones the panel
// saved earlier are checked here first.
func proposePanelDraft(ctx context.Context, chatID, request string) (string, error) {
	if savedPanelDraft(chatID) {
		return "draft_exists", nil
	}
	out, err := exec.CommandContext(ctx, "qs", "--config", "top-bar", "ipc", "call", "topbar", "draftBeeperMessage", request).Output()
	if err != nil {
		return "", errors.New("Could not reach the Messages panel to write the draft.")
	}
	return strings.TrimSpace(string(out)), nil
}

// savedPanelDraft reports a non-empty draft in the Messages panel's state
// (tools/quickshell/beeper, state.json).
func savedPanelDraft(chatID string) bool {
	dir := os.Getenv("XDG_STATE_HOME")
	if dir == "" {
		home, _ := os.UserHomeDir()
		dir = filepath.Join(home, ".local", "state")
	}
	raw, err := os.ReadFile(filepath.Join(dir, "quickshell-beeper", "state.json"))
	if err != nil {
		return false
	}
	var state struct {
		Drafts map[string]struct {
			Text             string            `json:"text"`
			Attachment       json.RawMessage   `json:"attachment"`
			Attachments      []json.RawMessage `json:"attachments"`
			ReplyToMessageID string            `json:"replyToMessageID"`
		} `json:"drafts"`
	}
	if json.Unmarshal(raw, &state) != nil {
		return false
	}
	d := state.Drafts[chatID]
	return d.Text != "" || d.ReplyToMessageID != "" || len(d.Attachments) > 0 ||
		(len(d.Attachment) > 0 && string(d.Attachment) != "null")
}

func (s *workspaceMCPServer) beeperSendMessage(ctx context.Context, args map[string]any) (any, error) {
	chatID := argString(args, "chatID")
	title := strings.TrimSpace(argString(args, "chatTitle"))
	text := rawStringArg(args, "text")
	if chatID == "" || strings.TrimSpace(text) == "" {
		return nil, errors.New("chatID and text are required.")
	}
	// The user confirmed a message for chatTitle: refuse to send it to
	// another chat.
	chat, err := s.beeperChat(ctx, chatID)
	if err != nil {
		return nil, err
	}
	if !strings.EqualFold(strings.TrimSpace(chat.Title), title) {
		return nil, fmt.Errorf("Not sent: chat %s is titled %q, not %q. Check the recipient.", chatID, chat.Title, title)
	}
	body := object{"text": text}
	if reply := argString(args, "replyToMessageID"); reply != "" {
		body["replyToMessageID"] = reply
	}
	var sent struct {
		PendingMessageID string `json:"pendingMessageID"`
	}
	if err := s.beeperDo(ctx, http.MethodPost, "/chats/"+url.PathEscape(chatID)+"/messages", nil, body, &sent); err != nil {
		var status beeperStatusError
		if !errors.As(err, &status) || status.status >= 500 {
			// Never retried: the message may have left anyway.
			return nil, errors.New("Sending was not confirmed: the message may have been sent. Do not retry; tell the user to check the chat.")
		}
		return nil, err
	}
	return object{"sent": true, "chatTitle": chat.Title, "network": chat.Network}, nil
}
