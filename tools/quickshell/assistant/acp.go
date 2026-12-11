package main

import (
	"bufio"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
)

// One long-lived ACP stdio server process per conversation, started on the
// first message and reused across turns until reset or shutdown.
type acpClient struct {
	cmd     *exec.Cmd
	stdin   io.WriteCloser
	writeMu sync.Mutex

	mu             sync.Mutex
	configMu       sync.Mutex
	nextID         int64
	pending        map[int64]chan rpcResult
	sessionID      string
	appliedModel   string
	appliedThought string
	canLoadSession bool
	loading        bool
	exited         chan struct{}
	exitErr        error

	onUpdate     func(client *acpClient, sessionID string, update json.RawMessage)
	onPermission func(client *acpClient, req acpPermissionRequest)
	onExit       func(client *acpClient, err error)
}

type rpcResult struct {
	Result json.RawMessage
	Err    *jsonRPCError
}

type jsonRPCError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func (e *jsonRPCError) Error() string {
	if e.Message != "" {
		return e.Message
	}
	return fmt.Sprintf("ACP error %d", e.Code)
}

type acpToolUpdate struct {
	SessionUpdate string         `json:"sessionUpdate"`
	ToolCallID    string         `json:"toolCallId"`
	Name          string         `json:"name"`
	Title         string         `json:"title"`
	Kind          string         `json:"kind"`
	Status        string         `json:"status"`
	RawInput      map[string]any `json:"rawInput"`
	Args          map[string]any `json:"args"`
	// The tool's result. Antigravity reports a command that exited with an
	// error as "completed", so its output decides whether the step failed.
	Content   json.RawMessage `json:"content"`
	RawOutput json.RawMessage `json:"rawOutput"`
}

// The fields a tool call accumulates over its updates; step is its index in
// agentRun.steps.
type acpToolCall struct {
	name, summary, title, detail string
	// The ACP kind, first title and latest arguments as sent: later
	// updates may omit them.
	kind, rawTitle string
	params         map[string]any
	step           int
	outputFailed   bool
}

// The reply shown for one prompt: the activity steps (tool calls and the
// comments written before them), the assistant text still streaming, model
// reasoning, plus any pending permission.
type agentRun struct {
	cancel            context.CancelFunc
	replyID           string
	started           time.Time
	steps             []chatStep
	thoughtMark       int // length of thought when the last tool started
	committed         []string
	current           string
	pendingText       string
	thought           string
	pendingThought    string
	thoughtNeedsBreak bool
	messageID         string
	tools             map[string]*acpToolCall
	permission        *pendingPermission
	errorMsg          string
	lastEmit          time.Time
	pacerWake         chan struct{}
	done              chan struct{}
}

type conversationRuntime struct {
	client        *acpClient
	run           *agentRun
	resetRevision uint64
}

func (run *agentRun) flushPending() {
	if run.pendingThought != "" {
		run.thought += run.pendingThought
		run.pendingThought = ""
	}
	if run.pendingText != "" {
		run.current += run.pendingText
		run.pendingText = ""
	}
}

func (run *agentRun) commitCurrent() {
	run.flushPending()
	if text := strings.TrimSpace(run.current); text != "" {
		run.committed = append(run.committed, text)
	}
	run.current = ""
}

func (run *agentRun) text() string {
	blocks := run.committed
	if text := strings.TrimSpace(run.current); text != "" {
		blocks = append(blocks, text)
	}
	return strings.Join(blocks, "\n\n")
}

// commentsToSteps turns the text written before a tool call ("Je regarde tes
// mails.") into note steps, so the reply body only holds the final answer.
func (run *agentRun) commentsToSteps() {
	run.commitCurrent()
	for _, text := range run.committed {
		summary := sanitizeInline(strings.ReplaceAll(text, "**", ""))
		step := chatStep{Kind: "note", Summary: summary, Status: "done"}
		if flat := strings.Join(strings.Fields(text), " "); flat != summary {
			step.Detail = text
		}
		run.steps = append(run.steps, step)
	}
	run.committed = nil
}

// reclaimTrailingNote makes a comment the answer again when the agent wrote
// nothing after its last tool call.
func (run *agentRun) reclaimTrailingNote() {
	n := len(run.steps)
	if strings.TrimSpace(run.text()) != "" || n == 0 || run.steps[n-1].Kind != "note" {
		return
	}
	note := run.steps[n-1]
	run.steps = run.steps[:n-1]
	if note.Detail != "" {
		run.committed = append(run.committed, note.Detail)
	} else {
		run.committed = append(run.committed, note.Summary)
	}
}

// settleSteps gives steps still running when the reply ends a final status.
func (run *agentRun) settleSteps(state string) {
	status := "done"
	if state != "complete" {
		status = "stopped"
	}
	for i := range run.steps {
		if run.steps[i].Status == "running" {
			run.steps[i].Status = status
		}
	}
}

// activity is the one short line describing what the agent does right now:
// the running tool's summary, or else the start of its latest reasoning.
func (run *agentRun) activity() string {
	if n := len(run.steps); n > 0 && run.steps[n-1].Status == "running" {
		return run.steps[n-1].Summary
	}
	thought := run.thought
	if run.thoughtMark <= len(thought) {
		thought = thought[run.thoughtMark:]
	}
	paragraphs := strings.Split(strings.TrimSpace(thought), "\n\n")
	return thoughtHeadline(paragraphs[len(paragraphs)-1])
}

// thoughtHeadline keeps a reasoning paragraph's bold title, or else its first
// sentence, shortened to one line.
func thoughtHeadline(paragraph string) string {
	p := strings.TrimSpace(paragraph)
	if strings.HasPrefix(p, "**") {
		if end := strings.Index(p[2:], "**"); end > 0 {
			return sanitizeLine(p[2:2+end], 90)
		}
	}
	p = strings.ReplaceAll(p, "**", "")
	for i, r := range p {
		if r == '\n' || ((r == '.' || r == '!' || r == '?' || r == ':') && (i+1 == len(p) || p[i+1] == ' ' || p[i+1] == '\n')) {
			if r == '\n' || r == ':' {
				p = p[:i]
			} else {
				p = p[:i+1]
			}
			break
		}
	}
	return sanitizeLine(p, 90)
}

// takeRunes pops up to n UTF-8 runes from s, returning the taken prefix and rest.
func takeRunes(s string, n int) (string, string) {
	if n <= 0 || s == "" {
		return "", s
	}
	count := 0
	for i := range s {
		if count == n {
			return s[:i], s[i:]
		}
		count++
	}
	return s, ""
}

// drainStep reveals a smooth, adaptive slice of pending text/thought so bursty
// ACP chunks (e.g. 100-char packets every 300 ms) glide smoothly across frames.
func (run *agentRun) drainStep() bool {
	changed := false
	if run.pendingThought != "" {
		rem := len([]rune(run.pendingThought))
		step := max(4, (rem+9)/10)
		head, tail := takeRunes(run.pendingThought, step)
		run.thought += head
		run.pendingThought = tail
		changed = true
	}
	if run.pendingText != "" {
		rem := len([]rune(run.pendingText))
		step := max(2, (rem+11)/12)
		head, tail := takeRunes(run.pendingText, step)
		run.current += head
		run.pendingText = tail
		changed = true
	}
	return changed
}

func (run *agentRun) wakePacer() {
	if run.pacerWake == nil {
		return
	}
	select {
	case run.pacerWake <- struct{}{}:
	default:
	}
}

func (b *backend) runPacer(ctx context.Context, key string, run *agentRun) {
	interval := b.streamInterval
	if interval <= 0 {
		return
	}
	for {
		select {
		case <-run.done:
			return
		case <-ctx.Done():
			return
		case <-run.pacerWake:
		}
		ticker := time.NewTicker(interval)
		for {
			b.mu.Lock()
			if b.runtime(key).run != run {
				b.mu.Unlock()
				ticker.Stop()
				return
			}
			if run.pendingText == "" && run.pendingThought == "" {
				b.mu.Unlock()
				break
			}
			run.drainStep()
			stillMore := run.pendingText != "" || run.pendingThought != ""
			run.lastEmit = time.Now()
			b.updateReplyLocked(key, run, "generating") // releases b.mu
			if !stillMore {
				break
			}
			select {
			case <-run.done:
				ticker.Stop()
				return
			case <-ctx.Done():
				ticker.Stop()
				return
			case <-ticker.C:
			}
		}
		ticker.Stop()
	}
}

// toolArgument returns the first non-empty field, flattened to one short line.
func toolArgument(args map[string]any, fields ...string) string {
	return sanitizeInline(rawStringArg(args, fields...))
}

func sanitizeInline(value string) string { return sanitizeLine(value, 160) }

// sanitizeLine flattens value to one line of at most limit runes.
func sanitizeLine(value string, limit int) string {
	detail := strings.Join(strings.Fields(strings.ReplaceAll(value, "`", "'")), " ")
	if runes := []rune(detail); len(runes) > limit {
		return string(runes[:limit-1]) + "…"
	}
	return detail
}

func (u acpToolUpdate) params() map[string]any {
	if len(u.RawInput) > 0 {
		return u.RawInput
	}
	return u.Args
}

func (u acpToolUpdate) resolvedName() string {
	if u.Name != "" {
		return u.Name
	}
	if u.Kind != "" {
		return u.Kind
	}
	return "tool"
}

func mcpTarget(args map[string]any) (string, map[string]any) {
	server := toolArgument(args, "ServerName", "serverName", "server_name")
	tool := toolArgument(args, "ToolName", "toolName", "tool_name")
	target := ""
	switch {
	case server != "" && tool != "":
		target = server + " / " + tool
	case tool != "":
		target = tool
	case server != "":
		target = server
	}
	for _, key := range []string{"Arguments", "arguments"} {
		if nested, ok := args[key].(map[string]any); ok && len(nested) > 0 {
			return target, nested
		}
	}
	return target, nil
}

func formatMCPArgs(args map[string]any) string {
	if len(args) == 0 {
		return ""
	}
	filtered := make(map[string]any, len(args))
	for k, v := range args {
		if k == "toolSummary" {
			continue
		}
		filtered[k] = v
	}
	if len(filtered) == 0 {
		return ""
	}
	if len(filtered) == 1 {
		if single := sanitizeLine(rawStringArg(filtered, "Query", "query", "q", "subject", "summary", "title", "url", "path", "threadId", "messageId", "eventId", "calendarId", "taskId", "taskListId"), toolDetailLimit); single != "" {
			return single
		}
	}
	if raw, err := json.Marshal(filtered); err == nil && len(raw) > 2 {
		return sanitizeLine(string(raw), toolDetailLimit)
	}
	return ""
}

func toolDetail(toolName string, params map[string]any) string {
	if detail := sanitizeLine(rawStringArg(params, "CommandLine", "command", "Path", "AbsolutePath", "file_path", "path", "pattern", "Query", "query", "url"), toolDetailLimit); detail != "" {
		return detail
	}
	if _, nested := mcpTarget(params); len(nested) > 0 {
		return formatMCPArgs(nested)
	}
	if strings.HasPrefix(toolName, "mcp_") && len(params) > 0 {
		return formatMCPArgs(params)
	}
	return ""
}

// The exact command or arguments of a tool call, shown when its step is opened.
const toolDetailLimit = 400

func updateACPTool(run *agentRun, u acpToolUpdate) bool {
	if u.ToolCallID == "" {
		return false
	}
	if run.tools == nil {
		run.tools = make(map[string]*acpToolCall)
	}
	call := run.tools[u.ToolCallID]
	if call == nil {
		run.commentsToSteps()
		run.thoughtMark = len(run.thought) + len(run.pendingThought)
		call = &acpToolCall{name: u.resolvedName(), step: len(run.steps)}
		run.tools[u.ToolCallID] = call
		run.steps = append(run.steps, chatStep{Status: "running"})
	} else if u.Name != "" {
		if call.name == "tool" || call.name == u.Kind {
			call.name = u.resolvedName()
		}
	}
	params := u.params()
	if summary := toolArgument(params, "toolSummary", "description"); summary != "" {
		call.summary = summary
	}
	if detail := toolDetail(call.name, params); detail != "" {
		call.detail = detail
	}
	if call.title == "" && u.Title != "" && u.Title != call.name && u.Title != "Terminal" {
		call.title = sanitizeInline(u.Title)
	}
	if call.rawTitle == "" {
		call.rawTitle = u.Title
	}
	if u.Kind != "" {
		call.kind = u.Kind
	}
	if len(params) > 0 {
		call.params = params
	}
	server, action, _ := splitMCPToolName(call.name, params)
	step := run.steps[call.step]
	step.Kind = toolKind(call.name, server, call.kind)
	step.Action = ""
	if step.Kind == "browser" {
		step.Action = browserAction(cmp.Or(action, call.name))
	}
	step.Summary = call.summary
	if step.Summary == "" {
		step.Summary = piToolSummary(call.rawTitle, call.params)
	}
	if step.Summary == "" {
		step.Summary = call.title
	}
	if step.Summary == "" {
		step.Summary = humanToolName(call.name, server, action)
	}
	step.Detail = call.detail
	if toolOutputFailed(u.Content, u.RawOutput) {
		call.outputFailed = true
	}
	switch u.Status {
	case "failed", "error":
		step.Status = "failed"
	case "completed":
		step.Status = "done"
	}
	if call.outputFailed && step.Status == "done" {
		step.Status = "failed"
	}
	if run.steps[call.step] == step {
		return false
	}
	run.steps[call.step] = step
	return true
}

// Antigravity's command results start with one of these lines.
var commandExitPattern = regexp.MustCompile(`Command exited with code (-?\d+)`)

// toolOutputFailed reports a command result that ended in an error: a non-zero
// exit code, or a command that could not start at all.
func toolOutputFailed(raws ...json.RawMessage) bool {
	var failed func(v any) bool
	failed = func(v any) bool {
		switch x := v.(type) {
		case string:
			if strings.Contains(x, "Command failed to run") {
				return true
			}
			m := commandExitPattern.FindStringSubmatch(x)
			return m != nil && m[1] != "0"
		case map[string]any:
			for k, val := range x {
				if n, ok := val.(float64); ok && n != 0 && (strings.EqualFold(k, "exitCode") || strings.EqualFold(k, "exit_code")) {
					return true
				}
				if failed(val) {
					return true
				}
			}
		case []any:
			for _, val := range x {
				if failed(val) {
					return true
				}
			}
		}
		return false
	}
	for _, raw := range raws {
		var v any
		if len(raw) > 0 && json.Unmarshal(raw, &v) == nil && failed(v) {
			return true
		}
	}
	return false
}

// Antigravity's built-in tools, grouped by what they touch; the kind picks
// the step's icon and color.
var toolKinds = map[string]string{
	"run_command": "terminal", "command_status": "terminal", "send_command_input": "terminal", "read_terminal": "terminal",
	"read_file": "read", "view_file": "read", "list_dir": "read", "find_by_name": "read", "grep_search": "read",
	"view_code_item": "read", "codebase_search": "read", "trajectory_search": "read",
	"list_resources": "read", "read_resource": "read",
	"edit_file": "edit", "write_file": "edit", "write_to_file": "edit", "replace_file_content": "edit",
	"multi_replace_file_content": "edit", "create_file": "edit", "delete_file": "edit",
	"search_web":       "search",
	"read_url_content": "web", "view_content_chunk": "web",
	"webview_browser": "browser", "browser_subagent": "browser",
	"generate_image": "image",
	"update_steps":   "plan", "manage_task": "plan", "task_boundary": "plan",
	"invoke_subagent": "agent", "send_message": "agent",
	"ask_question": "question", "notify_user": "question",
	"wait_5_seconds": "wait",
}

// toolKind returns the kind of a tool: Google Workspace and Beeper MCP
// servers by service, built-in tools from the table, others from their name.
func toolKind(name, server, acpKind string) string {
	s := strings.ToLower(name + " " + server)
	has := func(words ...string) bool {
		for _, w := range words {
			if strings.Contains(s, w) {
				return true
			}
		}
		return false
	}
	switch {
	case has("gmail"):
		return "mail"
	case has("google-calendar"):
		return "calendar"
	case has("google-tasks"):
		return "tasks"
	case has("beeper"):
		return "messages"
	case server == "chrome":
		return "browser"
	}
	if kind, ok := toolKinds[name]; ok {
		return kind
	}
	switch {
	case strings.HasPrefix(name, "browser_"):
		return "browser"
	case acpKind == "execute" || has("command", "terminal", "shell"):
		return "terminal"
	case acpKind == "fetch" || has("url", "download"):
		return "web"
	case acpKind == "edit" || acpKind == "delete" || acpKind == "move" || has("write", "edit", "replace"):
		return "edit"
	case acpKind == "read" || acpKind == "search" || has("file", "dir", "grep", "find", "view", "read"):
		return "read"
	case has("image"):
		return "image"
	}
	return "tool"
}

// browserAction groups Chrome DevTools MCP tools by what they do to the page,
// for the line shown while Gemini drives Chrome: click, hover, navigate, type,
// read, look, wait or script. Other tools (DevTools, extensions) have none.
func browserAction(name string) string {
	switch name {
	case "click", "click_at", "drag", "handle_dialog":
		return "click"
	case "hover":
		return "hover"
	case "navigate", "navigate_page", "new_page", "select_page", "close_page":
		return "navigate"
	case "fill", "fill_form", "type_text", "press_key", "upload_file":
		return "type"
	case "take_snapshot", "list_pages", "get_tab_id":
		return "read"
	case "screenshot", "take_screenshot":
		return "look"
	case "wait_for":
		return "wait"
	case "evaluate", "evaluate_script":
		return "script"
	}
	return ""
}

// piToolSummary describes pi's file tools, which pi-acp titles with their bare
// name ("read", "write"…) and no toolSummary: "Lit config.json". Its bash
// calls already carry the command as their title.
func piToolSummary(title string, params map[string]any) string {
	name := func() string {
		if path := rawStringArg(params, "path"); path != "" {
			return filepath.Base(path)
		}
		return ""
	}
	switch title {
	case "read":
		return strings.TrimSpace("Lit " + name())
	case "write":
		return strings.TrimSpace("Écrit " + name())
	case "edit":
		return strings.TrimSpace("Modifie " + name())
	case "ls":
		return strings.TrimSpace("Liste " + name())
	case "grep":
		if pattern := rawStringArg(params, "pattern"); pattern != "" {
			return "Cherche « " + sanitizeInline(pattern) + " »"
		}
		return "Cherche dans les fichiers"
	case "find":
		return "Cherche des fichiers"
	}
	return ""
}

// humanToolName is the fallback summary when the agent gave none:
// "mcp_google-gmail_search_threads" becomes "Gmail · search threads".
func humanToolName(name, server, action string) string {
	words := func(s string) string {
		return strings.Join(strings.Fields(strings.NewReplacer("_", " ", "-", " ").Replace(s)), " ")
	}
	if server != "" {
		service := strings.TrimPrefix(server, "google-")
		if service != "" {
			service = strings.ToUpper(service[:1]) + service[1:]
		}
		if action != "" {
			return service + " · " + words(action)
		}
		return service
	}
	label := words(name)
	if label == "" {
		return "Tool"
	}
	return strings.ToUpper(label[:1]) + label[1:]
}

func startACPProcess(command []string, dir string, onUpdate func(*acpClient, string, json.RawMessage), onPermission func(*acpClient, acpPermissionRequest), onExit func(*acpClient, error)) (*acpClient, error) {
	if len(command) == 0 || command[0] == "" {
		return nil, errors.New("missing ACP server command")
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	cmd := exec.Command(command[0], command[1:]...)
	cmd.Dir = dir
	cmd.Stderr = io.Discard
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	c := &acpClient{
		cmd:          cmd,
		stdin:        stdin,
		pending:      map[int64]chan rpcResult{},
		exited:       make(chan struct{}),
		onUpdate:     onUpdate,
		onPermission: onPermission,
		onExit:       onExit,
	}
	go c.readLoop(stdout)
	return c, nil
}

func (c *acpClient) writeJSON(v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	_, err = c.stdin.Write(append(data, '\n'))
	return err
}

func (c *acpClient) notify(method string, params any) error {
	return c.writeJSON(object{"jsonrpc": "2.0", "method": method, "params": params})
}

func (c *acpClient) respond(id json.RawMessage, result any) error {
	return c.writeJSON(object{"jsonrpc": "2.0", "id": id, "result": result})
}

func (c *acpClient) respondError(id json.RawMessage, code int, message string) error {
	return c.writeJSON(object{"jsonrpc": "2.0", "id": id, "error": object{"code": code, "message": message}})
}

func (c *acpClient) call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	c.mu.Lock()
	select {
	case <-c.exited:
		err := c.exitErr
		c.mu.Unlock()
		if err == nil {
			err = io.EOF
		}
		return nil, err
	default:
	}
	c.nextID++
	id := c.nextID
	ch := make(chan rpcResult, 1)
	c.pending[id] = ch
	c.mu.Unlock()

	if err := c.writeJSON(object{"jsonrpc": "2.0", "id": id, "method": method, "params": params}); err != nil {
		c.mu.Lock()
		delete(c.pending, id)
		c.mu.Unlock()
		return nil, err
	}

	select {
	case res := <-ch:
		if res.Err != nil {
			return nil, res.Err
		}
		return res.Result, nil
	case <-ctx.Done():
		c.mu.Lock()
		delete(c.pending, id)
		c.mu.Unlock()
		return nil, ctx.Err()
	}
}

func (c *acpClient) readLoop(stdout io.Reader) {
	// Split strictly on LF: JSON strings may contain U+2028/U+2029, and ACP
	// messages (command lists, tool outputs) can exceed bufio.Scanner limits.
	reader := bufio.NewReaderSize(stdout, 64*1024)
	for {
		line, err := reader.ReadBytes('\n')
		if len(line) > 0 {
			c.dispatchLine(line)
		}
		if err != nil {
			break
		}
	}
	waitErr := c.cmd.Wait()
	c.mu.Lock()
	c.exitErr = waitErr
	if c.exitErr == nil {
		c.exitErr = io.EOF
	}
	pending := c.pending
	c.pending = map[int64]chan rpcResult{}
	close(c.exited)
	c.mu.Unlock()

	for _, ch := range pending {
		ch <- rpcResult{Err: &jsonRPCError{Code: -32000, Message: "ACP server exited unexpectedly."}}
	}
	if c.onExit != nil {
		c.onExit(c, waitErr)
	}
}

func (c *acpClient) dispatchLine(line []byte) {
	var msg struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
		Params json.RawMessage `json:"params"`
		Result json.RawMessage `json:"result"`
		Error  *jsonRPCError   `json:"error"`
	}
	if json.Unmarshal(line, &msg) != nil {
		return
	}
	// Server-to-client request (has both method and id).
	if msg.Method != "" && len(msg.ID) > 0 && string(msg.ID) != "null" {
		if msg.Method == "session/request_permission" {
			var req acpPermissionRequest
			if json.Unmarshal(msg.Params, &req) == nil {
				req.RPCID = append(json.RawMessage(nil), msg.ID...)
				if c.onPermission != nil {
					go c.onPermission(c, req)
					return
				}
			}
			_ = c.respond(msg.ID, object{"outcome": object{"outcome": "cancelled"}})
			return
		}
		_ = c.respondError(msg.ID, -32601, "Method not supported by client.")
		return
	}
	// Notification from server.
	if msg.Method != "" {
		if msg.Method == "session/update" {
			c.mu.Lock()
			loading := c.loading
			c.mu.Unlock()
			if loading || c.onUpdate == nil {
				return
			}
			var notif struct {
				SessionID string          `json:"sessionId"`
				Update    json.RawMessage `json:"update"`
			}
			if json.Unmarshal(msg.Params, &notif) == nil && len(notif.Update) > 0 {
				c.onUpdate(c, notif.SessionID, notif.Update)
			}
		}
		return
	}
	// Response to one of our outgoing requests.
	if len(msg.ID) > 0 {
		var id int64
		if json.Unmarshal(msg.ID, &id) != nil {
			return
		}
		c.mu.Lock()
		ch := c.pending[id]
		delete(c.pending, id)
		c.mu.Unlock()
		if ch != nil {
			ch <- rpcResult{Result: msg.Result, Err: msg.Error}
		}
	}
}

func (c *acpClient) stop() {
	if c == nil {
		return
	}
	_ = c.stdin.Close()
	select {
	case <-c.exited:
	case <-time.After(3 * time.Second):
		c.kill()
	}
}

func (c *acpClient) kill() {
	if c == nil {
		return
	}
	_ = c.stdin.Close()
	if c.cmd.Process != nil {
		_ = syscall.Kill(-c.cmd.Process.Pid, syscall.SIGKILL)
	}
	select {
	case <-c.exited:
	case <-time.After(time.Second):
	}
}

func (c *acpClient) setLoading(loading bool) {
	c.mu.Lock()
	c.loading = loading
	c.mu.Unlock()
}

// syncConfig serializes live model and thought_level updates on an active ACP
// session so rapid toggles always settle on the latest user selection.
func (c *acpClient) syncConfig(ctx context.Context, model, thinkingConfigID, thinking string) {
	if c == nil || c.sessionID == "" {
		return
	}
	c.configMu.Lock()
	defer c.configMu.Unlock()
	if model != "" && c.appliedModel != model {
		if _, err := c.call(ctx, "session/set_config_option", object{
			"sessionId": c.sessionID, "configId": "model", "value": model,
		}); err == nil {
			c.appliedModel = model
		}
	}
	if thinkingConfigID != "" && thinking != "" && c.appliedThought != thinking {
		if _, err := c.call(ctx, "session/set_config_option", object{
			"sessionId": c.sessionID, "configId": thinkingConfigID, "value": thinking,
		}); err == nil {
			c.appliedThought = thinking
		}
	}
}

type acpConfigOption struct {
	ID           string `json:"id"`
	CurrentValue string `json:"currentValue"`
	Options      []struct {
		Value string `json:"value"`
	} `json:"options"`
}

type acpSessionMeta struct {
	SessionID     string            `json:"sessionId"`
	ConfigOptions []acpConfigOption `json:"configOptions"`
	Modes         *struct {
		CurrentModeID  string `json:"currentModeId"`
		AvailableModes []struct {
			ID string `json:"id"`
		} `json:"availableModes"`
	} `json:"modes"`
}

func hasConfigOption(options []acpConfigOption, id, value string) (present bool, alreadySet bool) {
	for _, opt := range options {
		if opt.ID != id {
			continue
		}
		if len(opt.Options) == 0 {
			return true, opt.CurrentValue == value
		}
		for _, choice := range opt.Options {
			if choice.Value == value {
				return true, opt.CurrentValue == value
			}
		}
		return false, false
	}
	return false, false
}

// The ACP server of each conversation: Antigravity, shared by the chat and
// Alt+Tab correction, or pi-acp for Qwen 4 (its wrapper sets pi's agent
// directory).
func (b *backend) acpCommand(key string) []string {
	if override, ok := b.acpCommands[key]; ok && len(override) > 0 {
		return append([]string{}, override...)
	}
	switch key {
	case "gemini":
		return []string{cmp.Or(os.Getenv("QUICKSHELL_ASSISTANT_AGY"), "agy"), "acp", "--include-default-customizations=false"}
	case "qwen":
		return []string{cmp.Or(os.Getenv("QUICKSHELL_ASSISTANT_PI_ACP"), "pi-acp")}
	}
	return nil
}

func (b *backend) sessionDir(key string) string {
	return filepath.Join(b.stateDir, "sessions", key)
}

func (b *backend) ensureACPClient(ctx context.Context, key string) (*acpClient, error) {
	b.mu.Lock()
	r := b.runtime(key)
	if r.client != nil {
		c := r.client
		b.mu.Unlock()
		return c, nil
	}
	savedSession := b.state.Conversations[key].SessionID
	thinking := b.thinkingLevelLocked(key)
	b.mu.Unlock()

	spec := specs[key]
	dir := b.sessionDir(key)

	client, err := startACPProcess(
		b.acpCommand(key),
		dir,
		func(c *acpClient, sessionID string, update json.RawMessage) {
			b.handleACPUpdate(key, c, update)
		},
		func(c *acpClient, req acpPermissionRequest) {
			b.handleACPPermission(key, c, req)
		},
		func(c *acpClient, _ error) {
			b.acpClientExited(key, c)
		},
	)
	if err != nil {
		return nil, err
	}

	initCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	initRaw, err := client.call(initCtx, "initialize", object{
		"protocolVersion":    1,
		"clientCapabilities": object{},
		"clientInfo":         object{"name": "quickshell-assistant", "version": "0.2.0"},
	})
	if err != nil {
		client.stop()
		return nil, err
	}
	var initResp struct {
		AgentCapabilities struct {
			LoadSession bool `json:"loadSession"`
		} `json:"agentCapabilities"`
	}
	_ = json.Unmarshal(initRaw, &initResp)
	client.canLoadSession = initResp.AgentCapabilities.LoadSession

	var meta acpSessionMeta
	loaded := false
	if savedSession != "" && client.canLoadSession {
		client.setLoading(true)
		loadRaw, loadErr := client.call(initCtx, "session/load", object{
			"sessionId":  savedSession,
			"cwd":        dir,
			"mcpServers": []any{},
		})
		client.setLoading(false)
		if loadErr == nil {
			_ = json.Unmarshal(loadRaw, &meta)
			if meta.SessionID == "" {
				meta.SessionID = savedSession
			}
			loaded = true
		}
	}
	if !loaded {
		newRaw, newErr := client.call(initCtx, "session/new", object{
			"cwd":        dir,
			"mcpServers": []any{},
		})
		if newErr != nil {
			client.stop()
			return nil, newErr
		}
		if err := json.Unmarshal(newRaw, &meta); err != nil || meta.SessionID == "" {
			client.stop()
			return nil, errors.New("ACP server did not return a session ID.")
		}
	}
	client.sessionID = meta.SessionID

	// Apply the model first: its thought levels depend on it.
	configOpts := meta.ConfigOptions
	targetModel := spec.modelForThinking(thinking)
	if targetModel != "" {
		if ok, same := hasConfigOption(configOpts, "model", targetModel); ok {
			if same {
				client.appliedModel = targetModel
			} else if raw, err := client.call(initCtx, "session/set_config_option", object{
				"sessionId": client.sessionID, "configId": "model", "value": targetModel,
			}); err == nil {
				client.appliedModel = targetModel
				var updated struct {
					ConfigOptions []acpConfigOption `json:"configOptions"`
				}
				if json.Unmarshal(raw, &updated) == nil && len(updated.ConfigOptions) > 0 {
					configOpts = updated.ConfigOptions
				}
			}
		}
	}
	if spec.ThinkingConfigID != "" && thinking != "" {
		if ok, same := hasConfigOption(configOpts, spec.ThinkingConfigID, thinking); ok {
			if same {
				client.appliedThought = thinking
			} else if _, err := client.call(initCtx, "session/set_config_option", object{
				"sessionId": client.sessionID, "configId": spec.ThinkingConfigID, "value": thinking,
			}); err == nil {
				client.appliedThought = thinking
			}
		}
	}
	if spec.Mode != "" {
		if ok, same := hasConfigOption(configOpts, "mode", spec.Mode); ok {
			if !same {
				_, _ = client.call(initCtx, "session/set_config_option", object{
					"sessionId": client.sessionID, "configId": "mode", "value": spec.Mode,
				})
			}
		} else if meta.Modes != nil && meta.Modes.CurrentModeID != spec.Mode {
			_, _ = client.call(initCtx, "session/set_mode", object{
				"sessionId": client.sessionID, "modeId": spec.Mode,
			})
		}
	}

	b.mu.Lock()
	r = b.runtime(key)
	// If reset or another goroutine won the race, discard this client cleanly.
	if r.client != nil || r.run == nil {
		existing := r.client
		b.mu.Unlock()
		client.stop()
		if existing != nil {
			return existing, nil
		}
		return nil, context.Canceled
	}
	r.client = client
	if b.state.Conversations[key].SessionID != client.sessionID {
		b.state.Conversations[key].SessionID = client.sessionID
		_ = b.persistLocked()
	}
	b.mu.Unlock()
	return client, nil
}

func (b *backend) acpTurn(ctx context.Context, key string, run *agentRun, prompt []object) {
	client, err := b.ensureACPClient(ctx, key)
	if err != nil {
		state := "failed"
		detail := fmt.Sprintf("Could not start %s: %s", specs[key].Title, err.Error())
		if ctx.Err() != nil {
			state, detail = "stopped", ""
		}
		b.finishRun(key, run, state, detail)
		return
	}

	b.mu.Lock()
	thinking := b.thinkingLevelLocked(key)
	b.mu.Unlock()
	spec := specs[key]
	client.syncConfig(ctx, spec.modelForThinking(thinking), spec.ThinkingConfigID, thinking)

	raw, err := client.call(ctx, "session/prompt", object{
		"sessionId": client.sessionID,
		"prompt":    prompt,
	})
	if err != nil {
		state := "failed"
		detail := err.Error()
		if ctx.Err() != nil {
			state, detail = "stopped", ""
		}
		b.finishRun(key, run, state, detail)
		return
	}
	var resp struct {
		StopReason string `json:"stopReason"`
	}
	_ = json.Unmarshal(raw, &resp)
	// Let the final burst glide out smoothly instead of snapping in all at once.
	if b.streamInterval > 0 && resp.StopReason != "cancelled" && ctx.Err() == nil {
		deadline := time.Now().Add(350 * time.Millisecond)
		for time.Now().Before(deadline) {
			b.mu.Lock()
			pending := run.pendingText != "" || run.pendingThought != ""
			b.mu.Unlock()
			if !pending || ctx.Err() != nil {
				break
			}
			time.Sleep(b.streamInterval)
		}
	}
	b.mu.Lock()
	run.flushPending()
	run.reclaimTrailingNote()
	errMsg := run.errorMsg
	empty := strings.TrimSpace(run.text()) == ""
	b.mu.Unlock()
	state, detail := "complete", ""
	switch {
	case resp.StopReason == "cancelled" || ctx.Err() != nil:
		state = "stopped"
	case errMsg != "":
		state, detail = "failed", errMsg
	case empty:
		state, detail = "failed", specs[key].Title+" ended without a reply."
	}
	b.finishRun(key, run, state, detail)
}

func (b *backend) acpClientExited(key string, client *acpClient) {
	b.mu.Lock()
	r := b.runtime(key)
	if r.client != client {
		b.mu.Unlock()
		return
	}
	r.client = nil
	run := r.run
	if run != nil && run.permission != nil {
		run.permission.decide("")
		run.permission = nil
	}
	b.mu.Unlock()
	if run != nil {
		b.finishRun(key, run, "failed", specs[key].Title+" stopped unexpectedly.")
	}
}

func extractChunkText(raw json.RawMessage) string {
	var single struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if json.Unmarshal(raw, &single) == nil && single.Type == "text" {
		return single.Text
	}
	var blocks []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if json.Unmarshal(raw, &blocks) == nil {
		var sb strings.Builder
		for _, block := range blocks {
			if block.Type == "text" {
				sb.WriteString(block.Text)
			}
		}
		return sb.String()
	}
	return ""
}

func (b *backend) handleACPUpdate(key string, client *acpClient, raw json.RawMessage) {
	var header struct {
		SessionUpdate string          `json:"sessionUpdate"`
		MessageID     string          `json:"messageId"`
		Content       json.RawMessage `json:"content"`
	}
	if json.Unmarshal(raw, &header) != nil {
		return
	}

	b.mu.Lock()
	r := b.runtime(key)
	run := r.run
	if r.client != client || run == nil {
		b.mu.Unlock()
		return
	}

	emit := false
	wake := false
	switch header.SessionUpdate {
	case "agent_thought_chunk":
		chunk := extractChunkText(header.Content)
		if chunk != "" {
			if run.thoughtNeedsBreak && strings.TrimSpace(run.thought+run.pendingThought) != "" {
				run.pendingThought += "\n\n"
			}
			run.thoughtNeedsBreak = false
			if b.streamInterval <= 0 {
				run.thought += chunk
				emit = true
			} else {
				run.pendingThought += chunk
				wake = true
			}
		}
	case "agent_message_chunk":
		chunk := extractChunkText(header.Content)
		if chunk != "" {
			if strings.TrimSpace(run.thought+run.pendingThought) != "" {
				run.thoughtNeedsBreak = true
			}
			if header.MessageID != "" && run.messageID != "" && header.MessageID != run.messageID {
				run.commitCurrent()
			}
			if header.MessageID != "" {
				run.messageID = header.MessageID
			}
			if b.streamInterval <= 0 {
				run.current += chunk
				emit = true
			} else {
				run.pendingText += chunk
				wake = true
			}
		}
	case "tool_call", "tool_call_update":
		var u acpToolUpdate
		if json.Unmarshal(raw, &u) == nil {
			if strings.TrimSpace(run.thought+run.pendingThought) != "" {
				run.thoughtNeedsBreak = true
			}
			emit = updateACPTool(run, u)
		}
	}

	if wake {
		run.wakePacer()
	}
	if !emit {
		b.mu.Unlock()
		return
	}
	run.lastEmit = time.Now()
	b.updateReplyLocked(key, run, "generating") // releases b.mu
}

// Called with b.mu held; releases it.
func (b *backend) updateReplyLocked(key string, run *agentRun, state string) {
	c := b.state.Conversations[key]
	var changed object
	for i := range c.Messages {
		if c.Messages[i].ID == run.replyID {
			c.Messages[i].Content = run.text()
			c.Messages[i].Thought = strings.TrimSpace(run.thought)
			c.Messages[i].Steps = slices.Clone(run.steps)
			if state != "generating" && !run.started.IsZero() {
				c.Messages[i].DurationMs = time.Since(run.started).Milliseconds()
			}
			c.Messages[i].State = state
			changed = c.Messages[i].displayForRun(run)
			break
		}
	}
	if changed == nil {
		b.mu.Unlock()
		return
	}
	b.revision++
	var persistErr error
	if state != "generating" {
		persistErr = b.persistLocked()
	}
	snapshot := b.metadataLocked(key)
	// Stream only the changing bubble; older delegates keep their snapshots.
	snapshot["items"] = []object{changed}
	b.mu.Unlock()
	b.emit("changed", snapshot)
	if persistErr != nil {
		b.emit("warning", object{"message": "Could not save the reply to disk."})
	}
}

// Ends a run once. A reset may already have replaced it: a late end must
// neither reappear nor clear the next reply.
func (b *backend) finishRun(key string, run *agentRun, state, detail string) {
	b.mu.Lock()
	r := b.runtime(key)
	if r.run != run {
		b.mu.Unlock()
		return
	}
	r.run = nil
	if run.permission != nil {
		run.permission.decide("")
		run.permission = nil
	}
	run.commitCurrent()
	run.settleSteps(state)
	if detail != "" && state == "failed" {
		run.committed = append(run.committed, "> "+strings.Join(strings.Fields(detail), " "))
	}
	b.updateReplyLocked(key, run, state)
	close(run.done)
}
