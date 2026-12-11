package main

import (
	"context"
	"fmt"
	"html"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"
)

const pageSize = 50

type conversationSpec struct {
	Key, Title, Model, Mode, ThinkingConfigID string
	ThinkingLevels                            []string
	ThinkingModels                            map[string]string
	DefaultThinking                           string
}

func (s conversationSpec) modelForThinking(level string) string {
	if m := s.ThinkingModels[level]; m != "" {
		return m
	}
	return s.Model
}

// Ctrl+Tab steps through the conversations in this order.
var conversationKeys = []string{"gemini", "qwen"}
var specs = map[string]conversationSpec{
	// pi through pi-acp, on Qwen 4 served by the local llama-server. Its
	// model comes from its own agent directory (packages/quickshell/pi-agent).
	// Qwen's chat template only turns reasoning on or off, so pi's "off" and
	// "high" are its only two distinct modes.
	"qwen": {
		Key:              "qwen",
		Title:            "Qwen 4",
		ThinkingConfigID: "thought_level",
		ThinkingLevels:   []string{"off", "high"},
		DefaultThinking:  "off",
	},
	"gemini": {
		Key:   "gemini",
		Title: "Gemini",
		Model: "gemini-4-hydrogen",
		// Not "auto": that mode runs commands in Antigravity's bwrap sandbox, which
		// often fails right after the server starts. Here commands run directly;
		// the permission rules (command(*), mcp(…)) answer the requests.
		Mode:             "accept-edits",
		ThinkingConfigID: "thought_level",
		ThinkingLevels:   []string{"low", "xhigh"},
		ThinkingModels: map[string]string{
			"low":   "gemini-4-hydrogen",
			"xhigh": "gemini-4-neon",
		},
		DefaultThinking: "low",
	},
}

type chatMessage struct {
	ID         string     `json:"id"`
	Role       string     `json:"role"`
	Content    string     `json:"content"`
	Thought    string     `json:"thought,omitempty"`
	Images     []string   `json:"images,omitempty"` // the user's pasted images
	Steps      []chatStep `json:"steps,omitempty"`
	DurationMs int64      `json:"durationMs,omitempty"`
	Timestamp  string     `json:"timestamp"`
	State      string     `json:"state,omitempty"`
}

// One line of the activity list above a reply: a tool call, or a comment the
// agent wrote before calling a tool. Kind picks the icon and color (terminal,
// read, edit, search, web, browser, image, plan, agent, question, mail,
// calendar, tasks, tool, note); Detail is the exact command
// or arguments, shown on demand. Status is running, done, failed or stopped.
// Action, for browser steps only, is what the tool does to the page (see
// browserAction).
type chatStep struct {
	Kind    string `json:"kind"`
	Action  string `json:"action,omitempty"`
	Summary string `json:"summary"`
	Detail  string `json:"detail,omitempty"`
	Status  string `json:"status"`
}

func (m chatMessage) displayText() string {
	text := m.Content
	if m.Role == "assistant" {
		if text == "" && m.State == "generating" {
			text = "…"
		}
		if m.State == "failed" {
			text += "\n\nCould not finish the reply."
		}
		if m.State == "interrupted" {
			text += "\n\nReply interrupted."
		}
		if m.State == "stopped" && text == "" {
			text = "Reply stopped."
		}
	}
	return strings.TrimLeft(text, "\n")
}

func (m chatMessage) display() object {
	return m.displayForRun(nil)
}

func (m chatMessage) displayForRun(run *agentRun) object {
	text := m.displayText()
	// The QML view renders one HTML format: Goldmark output for replies and
	// escaped literal text for the user's own messages.
	rendered := renderMarkdown(text)
	if m.Role != "assistant" {
		rendered = `<p style="white-space:pre-wrap">` + strings.ReplaceAll(html.EscapeString(text), "\n", "<br/>") + `</p>`
	}
	// Committed tool calls and earlier comments can fill the bubble while
	// the agent is waiting. Use the same live state when reopening the panel.
	current := m.Content
	var perm object
	activity := ""
	if run != nil && m.ID == run.replyID {
		current = run.current
		perm = run.permission.display()
		activity = run.activity()
	}
	item := object{
		"id":        m.ID,
		"role":      m.Role,
		"isSender":  m.Role == "user",
		"timestamp": m.Timestamp,
		"text":      text,
		"html":      rendered,
		"state":     m.State,
		"thinking":  m.Role == "assistant" && m.State == "generating" && strings.TrimSpace(current) == "" && perm == nil,
	}
	if perm != nil {
		item["permission"] = perm
	}
	if m.Role == "user" && len(m.Images) > 0 {
		urls := make([]string, len(m.Images))
		for i, path := range m.Images {
			urls[i] = fileURL(path)
		}
		item["images"] = urls
	}
	if m.Role == "assistant" {
		if images := markdownImages(m.Content); len(images) > 0 {
			item["images"] = images
		}
		if len(m.Steps) > 0 {
			item["steps"] = m.Steps
		}
		if m.DurationMs > 0 {
			item["durationMs"] = m.DurationMs
		}
		if activity != "" && m.State == "generating" {
			item["activity"] = activity
		}
	}
	if thought := strings.TrimSpace(m.Thought); thought != "" && m.Role == "assistant" {
		item["thought"] = thought
		item["thoughtHtml"] = renderMarkdown(thought)
	}
	return item
}

// An empty key is the selected conversation, the one the panel shows.
func (b *backend) conversationKey(key string) (string, error) {
	if key == "" {
		b.mu.Lock()
		defer b.mu.Unlock()
		return b.state.Selected, nil
	}
	if _, ok := specs[key]; !ok {
		return "", fail("invalid_params", "Unknown conversation.")
	}
	return key, nil
}

// selectConversation remembers the conversation the panel shows (Ctrl+Tab)
// and returns its snapshot. Other conversations keep running in the background.
func (b *backend) selectConversation(key string) (any, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.state.Selected != key {
		before := b.state.Selected
		b.state.Selected = key
		if err := b.persistLocked(); err != nil {
			b.state.Selected = before
			return nil, fail("storage", "Could not save the selected model.")
		}
	}
	return b.snapshotLocked(key), nil
}

func (b *backend) runtime(key string) *conversationRuntime {
	r := b.runtimes[key]
	if r == nil {
		r = &conversationRuntime{}
		b.runtimes[key] = r
	}
	return r
}

func (b *backend) metadataLocked(key string) object {
	r := b.runtime(key)
	return object{
		"conversation":   key,
		"revision":       b.revision,
		"resetRevision":  r.resetRevision,
		"generating":     r.run != nil,
		"thinkingLevel":  b.thinkingLevelLocked(key),
		"thinkingLevels": specs[key].ThinkingLevels,
	}
}

func (b *backend) snapshotLocked(key string) object {
	snapshot := b.metadataLocked(key)
	page, _ := b.pageLocked(key, "")
	for k, value := range page.(object) {
		snapshot[k] = value
	}
	snapshot["draft"] = b.state.Conversations[key].Draft
	return snapshot
}

// Opaque decimal cursors index the persisted history; they are never shown.
func (b *backend) pageLocked(key, cursor string) (any, error) {
	rows := b.state.Conversations[key].Messages
	end := len(rows)
	if cursor != "" {
		n, err := strconv.Atoi(cursor)
		if err != nil || n < 0 || n > end {
			return nil, fail("invalid_params", "Invalid history cursor.")
		}
		end = n
	}
	start := max(0, end-pageSize)
	items := make([]object, 0, end-start)
	runtime := b.runtime(key)
	for _, m := range rows[start:end] {
		items = append(items, m.displayForRun(runtime.run))
	}
	return object{
		"conversation":  key,
		"items":         items,
		"hasMore":       start > 0,
		"oldestCursor":  strconv.Itoa(start),
		"revision":      b.revision,
		"resetRevision": runtime.resetRevision,
	}, nil
}

// Case- and accent-insensitive: every word of the query must appear.
func searchFold(value string) string {
	var out strings.Builder
	for _, r := range strings.ToLower(value) {
		if folded, ok := accentFold[r]; ok {
			out.WriteString(folded)
		} else if !unicode.Is(unicode.Mn, r) {
			out.WriteRune(r)
		}
	}
	return out.String()
}

var accentFold = func() map[rune]string {
	table := map[rune]string{'æ': "ae", 'œ': "oe", 'ß': "ss"}
	for base, letters := range map[string]string{"a": "àáâãäåā", "c": "çćč", "e": "èéêëēė", "i": "ìíîïī", "n": "ñń", "o": "òóôõöøō", "u": "ùúûüū", "y": "ýÿ"} {
		for _, r := range letters {
			table[r] = base
		}
	}
	return table
}()

func (b *backend) searchLocked(key, query string) object {
	words := strings.Fields(searchFold(query))
	ids := []string{}
	if len(words) == 0 {
		return object{"ids": ids}
	}
	for _, m := range b.state.Conversations[key].Messages {
		text := searchFold(m.displayText())
		found := true
		for _, word := range words {
			if !strings.Contains(text, word) {
				found = false
				break
			}
		}
		if found {
			ids = append(ids, m.ID)
		}
	}
	return object{"ids": ids}
}

// Reset clears the displayed history and starts a fresh ACP session, so the
// model context is empty too. The unsent draft is kept.
func (b *backend) reset(key string) (any, error) {
	b.mu.Lock()
	c := b.state.Conversations[key]
	before, session := c.Messages, c.SessionID
	c.Messages, c.SessionID = []chatMessage{}, ""
	if err := b.persistLocked(); err != nil {
		c.Messages, c.SessionID = before, session
		b.mu.Unlock()
		return nil, fail("storage", "Could not reset the conversation.")
	}
	r := b.runtime(key)
	client := r.client
	if r.run != nil {
		if r.run.permission != nil {
			r.run.permission.decide("")
			r.run.permission = nil
		}
		if r.run.cancel != nil {
			r.run.cancel()
		}
	}
	r.client, r.run = nil, nil
	b.revision++
	r.resetRevision = b.revision
	snapshot := b.snapshotLocked(key)
	b.mu.Unlock()
	// Never hold the ordered control loop while the ACP process shuts down.
	if client != nil {
		go client.stop()
	}
	b.emit("changed", snapshot)
	b.removeAttachments(before)
	return snapshot, nil
}

func (b *backend) send(key, text string, images []string) (any, error) {
	if (strings.TrimSpace(text) == "" && len(images) == 0) || len(text) > 16000 {
		return nil, fail("invalid_params", "Enter a message shorter than 16 KB.")
	}
	prompt, err := b.promptImages(images)
	if err != nil {
		return nil, err
	}
	if strings.TrimSpace(text) != "" {
		prompt = append(prompt, object{"type": "text", "text": text})
	}
	b.mu.Lock()
	r := b.runtime(key)
	if r.run != nil {
		b.mu.Unlock()
		return nil, fail("busy", "Wait for the current reply to finish.")
	}
	c := b.state.Conversations[key]
	now := time.Now()
	user := chatMessage{ID: fmt.Sprintf("%s-%d-user", key, now.UnixNano()), Role: "user", Content: text, Images: images, Timestamp: now.Format(time.RFC3339Nano)}
	assistant := chatMessage{ID: fmt.Sprintf("%s-%d-assistant", key, now.UnixNano()), Role: "assistant", Timestamp: now.Add(time.Millisecond).Format(time.RFC3339Nano), State: "generating"}
	before := c.Messages
	c.Messages = append(append([]chatMessage{}, before...), user, assistant)
	if err := b.persistLocked(); err != nil {
		c.Messages = before
		b.mu.Unlock()
		return nil, fail("storage", "Could not save the conversation.")
	}
	ctx, cancel := context.WithCancel(b.ctx)
	run := &agentRun{
		cancel:    cancel,
		replyID:   assistant.ID,
		started:   now,
		pacerWake: make(chan struct{}, 1),
		done:      make(chan struct{}),
	}
	r.run = run
	b.revision++
	snapshot := b.snapshotLocked(key)
	b.acpJobs.Add(1)
	b.mu.Unlock()
	b.emit("changed", snapshot)
	if b.streamInterval > 0 {
		b.acpJobs.Add(1)
		go func() {
			defer b.acpJobs.Done()
			b.runPacer(ctx, key, run)
		}()
	}
	go func() {
		defer b.acpJobs.Done()
		defer cancel()
		b.acpTurn(ctx, key, run, prompt)
	}()
	return object{"messageID": user.ID}, nil
}

func (b *backend) cancel(key string) {
	b.mu.Lock()
	r := b.runtime(key)
	run := r.run
	client := r.client
	if run == nil {
		b.mu.Unlock()
		return
	}
	if run.permission != nil {
		run.permission.decide("")
	}
	b.mu.Unlock()

	if client == nil || client.sessionID == "" {
		if run.cancel != nil {
			run.cancel()
		}
		return
	}
	_ = client.notify("session/cancel", object{"sessionId": client.sessionID})
	// If the server does not settle promptly after session/cancel, stop waiting
	// and tear down the stuck process so the chat stays responsive.
	go func() {
		select {
		case <-run.done:
		case <-time.After(3 * time.Second):
			if run.cancel != nil {
				run.cancel()
			}
			b.mu.Lock()
			if b.runtime(key).client == client {
				b.runtime(key).client = nil
			}
			b.mu.Unlock()
			client.stop()
		}
	}()
}

func (b *backend) thinkingLevelLocked(key string) string {
	level := b.state.Conversations[key].Thinking
	if !slices.Contains(specs[key].ThinkingLevels, level) {
		return specs[key].DefaultThinking
	}
	return level
}

// The level is saved with the conversation and applied immediately to a running
// ACP session via session/set_config_option.
func (b *backend) setThinking(key, level string) (any, error) {
	if !slices.Contains(specs[key].ThinkingLevels, level) {
		return nil, fail("invalid_params", "Unknown thinking level for this model.")
	}
	b.mu.Lock()
	c := b.state.Conversations[key]
	before := c.Thinking
	c.Thinking = level
	if err := b.persistLocked(); err != nil {
		c.Thinking = before
		b.mu.Unlock()
		return nil, fail("storage", "Could not save the thinking level.")
	}
	client := b.runtime(key).client
	b.revision++
	snapshot := b.metadataLocked(key)
	b.mu.Unlock()
	if client != nil && client.sessionID != "" {
		spec := specs[key]
		go func() {
			ctx, cancel := context.WithTimeout(b.ctx, 10*time.Second)
			defer cancel()
			b.mu.Lock()
			latest := b.thinkingLevelLocked(key)
			b.mu.Unlock()
			client.syncConfig(ctx, spec.modelForThinking(latest), spec.ThinkingConfigID, latest)
		}()
	}
	b.emit("changed", snapshot)
	return snapshot, nil
}
