package main

import (
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"
)

// Tool-call permissions: static allow/deny rules, the prompt shown in the
// notch, and the reply sent back to the ACP server.

type permissionOption struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Kind string `json:"kind"`
}

type pendingPermission struct {
	RequestID string             `json:"requestId"`
	ToolName  string             `json:"toolName"`
	Title     string             `json:"title"`
	Subtitle  string             `json:"subtitle,omitempty"`
	Detail    string             `json:"detail,omitempty"`
	Options   []permissionOption `json:"options"`
	rpcID     json.RawMessage
	resolve   chan string
	once      sync.Once
}

func (p *pendingPermission) display() object {
	if p == nil {
		return nil
	}
	opts := make([]object, 0, len(p.Options))
	for _, o := range p.Options {
		opts = append(opts, object{"id": o.ID, "name": o.Name, "kind": o.Kind})
	}
	out := object{
		"requestId": p.RequestID,
		"toolName":  p.ToolName,
		"title":     p.Title,
		"options":   opts,
	}
	if p.Subtitle != "" {
		out["subtitle"] = p.Subtitle
	}
	if p.Detail != "" {
		out["detail"] = p.Detail
	}
	return out
}

func (p *pendingPermission) decide(optionID string) {
	if p == nil {
		return
	}
	p.once.Do(func() {
		p.resolve <- optionID
		close(p.resolve)
	})
}

type acpPermissionRequest struct {
	RPCID     json.RawMessage
	SessionID string
	ToolCall  acpToolUpdate
	Options   []struct {
		OptionID string `json:"optionId"`
		Name     string `json:"name"`
		Kind     string `json:"kind"`
	}
}

type permissionRules struct {
	Allow []string `json:"allow"`
	Ask   []string `json:"ask"`
	Deny  []string `json:"deny"`
}

func loadPermissionRules(path string) permissionRules {
	if path == "" {
		return permissionRules{}
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return permissionRules{}
	}
	var doc struct {
		Permissions permissionRules `json:"permissions"`
	}
	if json.Unmarshal(data, &doc) != nil {
		return permissionRules{}
	}
	return doc.Permissions
}

func parsePermissionRule(raw string) (action, target string, ok bool) {
	s := strings.TrimSpace(raw)
	open := strings.IndexByte(s, '(')
	if open <= 0 || !strings.HasSuffix(s, ")") {
		return "", "", false
	}
	action = s[:open]
	target = strings.TrimSpace(s[open+1 : len(s)-1])
	return action, target, target != ""
}

func pathWithin(candidate, root string) bool {
	if !filepath.IsAbs(candidate) || !filepath.IsAbs(root) {
		return false
	}
	cleanCand := filepath.Clean(candidate)
	cleanRoot := filepath.Clean(root)
	if resolved, err := filepath.EvalSymlinks(cleanRoot); err == nil {
		cleanRoot = resolved
	}
	if resolved, err := filepath.EvalSymlinks(cleanCand); err == nil {
		cleanCand = resolved
	} else if parent, err := filepath.EvalSymlinks(filepath.Dir(cleanCand)); err == nil {
		cleanCand = filepath.Join(parent, filepath.Base(cleanCand))
	}
	rel, err := filepath.Rel(cleanRoot, cleanCand)
	if err != nil {
		return false
	}
	return rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)))
}

func matchPermissionRule(rule string, u acpToolUpdate) bool {
	action, target, ok := parsePermissionRule(rule)
	if !ok {
		return false
	}
	toolName := u.resolvedName()
	params := u.params()
	switch action {
	case "mcp":
		server := rawStringArg(params, "ServerName", "serverName", "server_name")
		tool := rawStringArg(params, "ToolName", "toolName", "tool_name")
		if server != "" || tool != "" {
			if target == "*" {
				return true
			}
			if prefix, wildcard := strings.CutSuffix(target, "/*"); wildcard {
				return server != "" && server == prefix
			}
			s, t, hasSlash := strings.Cut(target, "/")
			return hasSlash && server == s && tool == t
		}
		if strings.HasPrefix(toolName, "mcp_") {
			if target == "*" {
				return true
			}
			if prefix, wildcard := strings.CutSuffix(target, "/*"); wildcard {
				return strings.HasPrefix(toolName, "mcp_"+prefix+"_")
			}
			s, t, hasSlash := strings.Cut(target, "/")
			return hasSlash && toolName == "mcp_"+s+"_"+t
		}
		return false
	case "command":
		// command(*) allows every terminal command; command(git) allows the
		// command lines starting with that program, as Antigravity does.
		command := strings.TrimSpace(rawStringArg(params, "CommandLine", "command"))
		if command == "" && toolName != "run_command" && u.Kind != "execute" {
			return false
		}
		if target == "*" {
			return true
		}
		return command == target || strings.HasPrefix(command, target+" ")
	case "read_url", "download_url", "execute_url":
		// read_url(*) or read_url(example.com), which also covers its subdomains.
		switch action {
		case "read_url":
			if toolName != "read_url_content" && toolName != "view_content_chunk" {
				return false
			}
		case "download_url":
			if !strings.Contains(toolName, "download") {
				return false
			}
		case "execute_url":
			if toolName != "webview_browser" && !strings.HasPrefix(toolName, "browser_") {
				return false
			}
		}
		if target == "*" {
			return true
		}
		parsed, err := url.Parse(rawStringArg(params, "Url", "URL", "url", "Origin", "origin"))
		if err != nil || parsed.Hostname() == "" {
			return false
		}
		host := strings.ToLower(parsed.Hostname())
		domain := strings.ToLower(target)
		return host == domain || strings.HasSuffix(host, "."+domain)
	case "read_file", "write_file":
		tools := map[string][]string{
			"read_file":  {"read_file", "view_file", "list_dir", "find_by_name", "grep_search"},
			"write_file": {"write_file", "write_to_file", "replace_file_content", "multi_replace_file_content", "edit_file", "create_file", "delete_file"},
		}
		if !slices.Contains(tools[action], toolName) {
			return false
		}
		if target == "*" {
			return true
		}
		path := rawStringArg(params, "TargetFile", "Path", "AbsolutePath", "DirectoryPath", "SearchPath", "file_path", "path")
		return path != "" && pathWithin(path, target)
	default:
		return false
	}
}

func (r permissionRules) decide(u acpToolUpdate) string {
	for _, rule := range r.Deny {
		if matchPermissionRule(rule, u) {
			return "deny"
		}
	}
	for _, rule := range r.Ask {
		if matchPermissionRule(rule, u) {
			return "ask"
		}
	}
	for _, rule := range r.Allow {
		if matchPermissionRule(rule, u) {
			return "allow"
		}
	}
	return "ask"
}

// evaluatePermission answers a tool call from the conversation's rules:
// Antigravity's settings.json for Gemini, its own file for Qwen. A command line is as risky as
// its riskiest command: "git status && rm -rf ~" is no git command, so every
// command must be allowed, and any one may ask or deny.
func (b *backend) evaluatePermission(key string, u acpToolUpdate) string {
	rules := loadPermissionRules(b.permissionPaths[key])
	parts := commandParts(commandLine(u))
	if len(parts) == 0 {
		return rules.decide(u)
	}
	decision := "allow"
	for _, part := range parts {
		switch rules.decide(acpToolUpdate{Name: "run_command", Kind: "execute", RawInput: map[string]any{"CommandLine": part}}) {
		case "deny":
			return "deny"
		case "ask":
			decision = "ask"
		}
	}
	return decision
}

// commandLine is the shell line a terminal tool call runs, or "".
func commandLine(u acpToolUpdate) string {
	if u.resolvedName() != "run_command" && u.Kind != "execute" {
		return ""
	}
	return strings.TrimSpace(rawStringArg(u.params(), "CommandLine", "command"))
}

// Words that start a shell line without being its command.
var shellPrefixes = []string{"!", "{", "do", "then", "else", "elif", "if", "while", "until", "time", "exec", "command", "nohup", "env"}

// commandParts splits a shell line into its commands, at ; & | newlines,
// parentheses and backquotes, each without its leading keywords and
// VAR=value assignments: "for f in *; do FOO=1 rm $f; done" holds "rm $f".
func commandParts(line string) []string {
	var parts []string
	for _, field := range strings.FieldsFunc(line, func(r rune) bool { return strings.ContainsRune(";&|\n()`", r) }) {
		words := strings.Fields(field)
		for len(words) > 0 && (slices.Contains(shellPrefixes, words[0]) || isShellAssignment(words[0])) {
			words = words[1:]
		}
		if len(words) > 0 {
			parts = append(parts, strings.Join(words, " "))
		}
	}
	return parts
}

func isShellAssignment(word string) bool {
	name, _, found := strings.Cut(word, "=")
	if !found || name == "" {
		return false
	}
	for i, r := range name {
		if r != '_' && !(r >= 'a' && r <= 'z') && !(r >= 'A' && r <= 'Z') && (i == 0 || !(r >= '0' && r <= '9')) {
			return false
		}
	}
	return true
}

func clipMultiline(s string, maxRunes int) string {
	s = strings.TrimSpace(s)
	if maxRunes > 0 {
		if r := []rune(s); len(r) > maxRunes {
			return strings.TrimSpace(string(r[:maxRunes])) + "…"
		}
	}
	return s
}

func splitMCPToolName(toolName string, params map[string]any) (server, action string, actionArgs map[string]any) {
	server = rawStringArg(params, "ServerName", "serverName", "server_name")
	action = rawStringArg(params, "ToolName", "toolName", "tool_name")
	if server != "" || action != "" {
		_, nested := mcpTarget(params)
		if nested == nil {
			nested = map[string]any{}
		}
		return server, action, nested
	}
	if rest, ok := strings.CutPrefix(toolName, "mcp_"); ok {
		if s, a, found := strings.Cut(rest, "_"); found {
			return s, a, params
		}
	}
	return "", "", params
}

func formatStructuredParams(args map[string]any) string {
	if len(args) == 0 {
		return ""
	}
	keys := make([]string, 0, len(args))
	for k := range args {
		if k == "toolSummary" || k == "description" {
			continue
		}
		keys = append(keys, k)
	}
	if len(keys) == 0 {
		return ""
	}
	sort.Strings(keys)
	lines := make([]string, 0, len(keys))
	for _, k := range keys {
		switch v := args[k].(type) {
		case string:
			if strings.TrimSpace(v) != "" {
				lines = append(lines, k+": "+clipMultiline(v, 300))
			}
		case []any, []string:
			if list := argStringSlice(args, k); len(list) > 0 {
				lines = append(lines, k+": "+strings.Join(list, ", "))
			}
		case bool:
			lines = append(lines, fmt.Sprintf("%s: %t", k, v))
		case float64:
			lines = append(lines, fmt.Sprintf("%s: %g", k, v))
		default:
			if raw, err := json.Marshal(v); err == nil && len(raw) > 0 {
				lines = append(lines, k+": "+clipMultiline(string(raw), 240))
			}
		}
	}
	return clipMultiline(strings.Join(lines, "\n"), 1200)
}

// isPiConfirmation: pi-acp turns a pi extension's ctx.ui.confirm(title,
// message) into a permission request for a "pi-ui-<id>" tool call.
func isPiConfirmation(u acpToolUpdate) bool {
	return strings.HasPrefix(u.ToolCallID, "pi-ui-")
}

// The confirm-actions pi extension asks about one tool call per confirmation:
// its title is the pi tool, its message the command or the file's absolute
// path. The card's question for each tool:
var piQuestions = map[string]string{
	"bash":  "Lancer cette commande ?",
	"write": "Écrire ce fichier ?",
	"edit":  "Modifier ce fichier ?",
}

// piRuleTarget is the tool call that the permission rules judge a pi
// confirmation as. Any other question matches no rule, so its card shows.
func piRuleTarget(u acpToolUpdate) acpToolUpdate {
	params := u.params()
	subject := rawStringArg(params, "message")
	switch rawStringArg(params, "title") {
	case "bash":
		return acpToolUpdate{Name: "run_command", Kind: "execute", RawInput: map[string]any{"CommandLine": subject}}
	case "write", "edit":
		return acpToolUpdate{Name: "write_file", RawInput: map[string]any{"path": subject}}
	}
	return u
}

func permissionPresentation(u acpToolUpdate) (title, subtitle, detail string) {
	if isPiConfirmation(u) {
		params := u.params()
		tool := rawStringArg(params, "title")
		title = piQuestions[tool]
		if title == "" {
			title = sanitizeInline(tool)
		}
		return title, "pi", clipMultiline(rawStringArg(params, "message"), 1000)
	}
	toolName := u.resolvedName()
	params := u.params()
	server, mcpAction, mcpArgs := splitMCPToolName(toolName, params)

	if server != "" && mcpAction != "" {
		subtitle = server + " · " + mcpAction
	} else {
		subtitle = toolName
	}

	title = toolArgument(params, "toolSummary", "description")
	if title == "" && u.Title != "" && u.Title != "Terminal" && u.Title != toolName {
		title = sanitizeInline(u.Title)
	}
	if title == "" {
		if server != "" && mcpAction != "" {
			title = mcpAction
		} else {
			title = toolName
		}
	}

	if cmd := rawStringArg(params, "CommandLine", "command"); cmd != "" {
		detail = clipMultiline(cmd, 1000)
	} else if server == "google-gmail" && (mcpAction == "send_message" || mcpAction == "reply" || mcpAction == "forward") {
		var hdrs []string
		if to := argStringSlice(mcpArgs, "to"); len(to) > 0 {
			hdrs = append(hdrs, "To: "+strings.Join(to, ", "))
		}
		if cc := argStringSlice(mcpArgs, "cc"); len(cc) > 0 {
			hdrs = append(hdrs, "Cc: "+strings.Join(cc, ", "))
		}
		if bcc := argStringSlice(mcpArgs, "bcc"); len(bcc) > 0 {
			hdrs = append(hdrs, "Bcc: "+strings.Join(bcc, ", "))
		}
		if subj := rawStringArg(mcpArgs, "subject"); subj != "" {
			hdrs = append(hdrs, "Subject: "+subj)
		}
		if draftID := rawStringArg(mcpArgs, "draftId"); draftID != "" {
			hdrs = append(hdrs, "Draft: "+draftID)
		}
		if msgID := rawStringArg(mcpArgs, "messageId", "replyToMessageId"); msgID != "" {
			hdrs = append(hdrs, "Message: "+msgID)
		}
		if atts := argStringSlice(mcpArgs, "attachments"); len(atts) > 0 {
			names := make([]string, 0, len(atts))
			for _, p := range atts {
				names = append(names, filepath.Base(p))
			}
			hdrs = append(hdrs, "Attachments: "+strings.Join(names, ", "))
		}
		bodyText, _ := mcpArgs["body"].(string)
		if strings.TrimSpace(bodyText) == "" {
			if htmlBody, _ := mcpArgs["htmlBody"].(string); htmlBody != "" {
				bodyText = stripHTMLToText(htmlBody)
			}
		}
		parts := []string{}
		if len(hdrs) > 0 {
			parts = append(parts, strings.Join(hdrs, "\n"))
		}
		if strings.TrimSpace(bodyText) != "" {
			parts = append(parts, clipMultiline(bodyText, 800))
		}
		detail = strings.Join(parts, "\n\n")
	} else if server == "beeper" && mcpAction == "send_message" {
		detail = "To: " + rawStringArg(mcpArgs, "chatTitle")
		if reply := rawStringArg(mcpArgs, "replyToMessageID"); reply != "" {
			detail += "\nReply to message " + reply
		}
		detail += "\n\n" + clipMultiline(rawStringArg(mcpArgs, "text"), 800)
	} else if server != "" && mcpAction != "" {
		detail = formatStructuredParams(mcpArgs)
	} else if path := rawStringArg(params, "Path", "AbsolutePath", "file_path", "path"); path != "" {
		detail = clipMultiline(path, 600)
	} else {
		detail = toolDetail(toolName, params)
	}

	if detail == title {
		detail = ""
	}
	if subtitle == title {
		subtitle = ""
	}
	return title, subtitle, detail
}

func selectPermissionOption(opts []permissionOption, wantAllow bool) string {
	wantPrefix, fallbackID := "reject", "deny"
	if wantAllow {
		wantPrefix, fallbackID = "allow", "allow"
	}
	for _, o := range opts {
		if strings.HasPrefix(o.Kind, wantPrefix) {
			return o.ID
		}
	}
	for _, o := range opts {
		if o.ID == fallbackID {
			return o.ID
		}
	}
	return ""
}

func (b *backend) handleACPPermission(key string, client *acpClient, req acpPermissionRequest) {
	b.mu.Lock()
	r := b.runtime(key)
	run := r.run
	if r.client != client || run == nil {
		b.mu.Unlock()
		_ = client.respond(req.RPCID, object{"outcome": object{"outcome": "cancelled"}})
		return
	}

	// Ensure the associated tool call appears in the bubble above the prompt.
	// A pi extension's confirmation is not a tool call: the tool it guards
	// already has its step.
	piConfirm := isPiConfirmation(req.ToolCall)
	if !piConfirm {
		updateACPTool(run, req.ToolCall)
	}

	b.permSeq++
	opts := make([]permissionOption, 0, len(req.Options))
	for _, o := range req.Options {
		if o.OptionID == "" {
			continue
		}
		name := o.Name
		if name == "" {
			name = o.OptionID
		}
		opts = append(opts, permissionOption{ID: o.OptionID, Name: name, Kind: o.Kind})
	}
	if len(opts) == 0 {
		b.mu.Unlock()
		_ = client.respond(req.RPCID, object{"outcome": object{"outcome": "cancelled"}})
		return
	}

	ruleTarget := req.ToolCall
	if piConfirm {
		ruleTarget = piRuleTarget(req.ToolCall)
	}
	if decision := b.evaluatePermission(key, ruleTarget); decision == "allow" || decision == "deny" {
		if optionID := selectPermissionOption(opts, decision == "allow"); optionID != "" {
			run.lastEmit = time.Now()
			b.updateReplyLocked(key, run, "generating") // releases b.mu
			_ = client.respond(req.RPCID, object{"outcome": object{"outcome": "selected", "optionId": optionID}})
			return
		}
	}

	toolName := req.ToolCall.resolvedName()
	title, subtitle, detail := permissionPresentation(req.ToolCall)

	perm := &pendingPermission{
		RequestID: fmt.Sprintf("perm-%d", b.permSeq),
		ToolName:  toolName,
		Title:     title,
		Subtitle:  subtitle,
		Detail:    detail,
		Options:   opts,
		rpcID:     req.RPCID,
		resolve:   make(chan string, 1),
	}
	// Cancel any superseded permission so no goroutine ever leaks.
	if run.permission != nil {
		run.permission.decide("")
	}
	run.permission = perm
	run.lastEmit = time.Now()
	b.updateReplyLocked(key, run, "generating") // releases b.mu

	var chosen string
	select {
	case chosen = <-perm.resolve:
	case <-run.done:
	case <-client.exited:
	case <-b.ctx.Done():
	}

	b.mu.Lock()
	if r.run == run && run.permission == perm {
		run.permission = nil
		run.lastEmit = time.Now()
		b.updateReplyLocked(key, run, "generating") // releases b.mu
	} else {
		b.mu.Unlock()
	}

	if chosen != "" {
		_ = client.respond(req.RPCID, object{"outcome": object{"outcome": "selected", "optionId": chosen}})
	} else {
		_ = client.respond(req.RPCID, object{"outcome": object{"outcome": "cancelled"}})
	}
}

func (b *backend) respondPermission(key, requestID, optionID string) (any, error) {
	if requestID == "" || optionID == "" {
		return nil, fail("invalid_params", "Missing permission requestId or optionId.")
	}
	b.mu.Lock()
	r := b.runtime(key)
	run := r.run
	if run == nil || run.permission == nil || run.permission.RequestID != requestID {
		b.mu.Unlock()
		return nil, fail("not_found", "No matching permission request is pending.")
	}
	valid := false
	for _, opt := range run.permission.Options {
		if opt.ID == optionID {
			valid = true
			break
		}
	}
	if !valid {
		b.mu.Unlock()
		return nil, fail("invalid_params", "Unknown permission option.")
	}
	perm := run.permission
	b.mu.Unlock()
	perm.decide(optionID)
	return object{"ok": true}, nil
}
