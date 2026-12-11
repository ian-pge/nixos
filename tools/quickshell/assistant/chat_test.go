package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// The test binary doubles as a scripted ACP stdio server when FAKE_ACP_LOG is
// set. It records all RPC requests and never contacts a real model.
func TestMain(m *testing.M) {
	if os.Getenv("FAKE_ACP_LOG") != "" && len(os.Args) > 1 && os.Args[1] == "--fake-acp" {
		fakeACP(os.Args[2])
		os.Exit(0)
	}
	os.Exit(m.Run())
}

func fakeACP(agent string) {
	logPath := os.Getenv("FAKE_ACP_LOG")
	logMu := sync.Mutex{}
	logEntry := func(kind string, payload any) {
		logMu.Lock()
		defer logMu.Unlock()
		f, err := os.OpenFile(logPath, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0600)
		if err != nil {
			return
		}
		defer f.Close()
		data, _ := json.Marshal(payload)
		fmt.Fprintf(f, "%s %s %s\n", agent, kind, data)
	}
	cwd, _ := os.Getwd()
	logEntry("start", object{"args": os.Args[1:], "cwd": cwd})

	var writeMu sync.Mutex
	out := json.NewEncoder(os.Stdout)
	emit := func(v any) {
		writeMu.Lock()
		defer writeMu.Unlock()
		_ = out.Encode(v)
	}

	var sessionID string
	var cancelMu sync.Mutex
	var cancelCh chan struct{}
	permResponses := map[string]chan object{}
	var permMu sync.Mutex

	configOptionsFor := func() []object {
		return []object{
			{"id": "model", "currentValue": "gemini-4-neon", "options": []object{{"value": "gemini-4-neon"}, {"value": "gemini-4-hydrogen"}}},
			{"id": "thought_level", "currentValue": "high", "options": []object{{"value": "low"}, {"value": "medium"}, {"value": "high"}, {"value": "xhigh"}}},
			{"id": "mode", "currentValue": "default", "options": []object{{"value": "default"}, {"value": "accept-edits"}, {"value": "auto"}}},
		}
	}

	sendUpdate := func(u object) {
		emit(object{
			"jsonrpc": "2.0",
			"method":  "session/update",
			"params":  object{"sessionId": sessionID, "update": u},
		})
	}
	sendText := func(id, text string) {
		u := object{"sessionUpdate": "agent_message_chunk", "content": object{"type": "text", "text": text}}
		if id != "" {
			u["messageId"] = id
		}
		sendUpdate(u)
	}

	reader := bufio.NewReaderSize(os.Stdin, 64*1024)
	for {
		line, err := reader.ReadBytes('\n')
		if len(line) > 0 {
			var msg struct {
				ID     json.RawMessage `json:"id"`
				Method string          `json:"method"`
				Params json.RawMessage `json:"params"`
				Result json.RawMessage `json:"result"`
			}
			if json.Unmarshal(line, &msg) == nil {
				if msg.Method == "" && len(msg.ID) > 0 {
					key := strings.Trim(string(msg.ID), `"`)
					var res object
					_ = json.Unmarshal(msg.Result, &res)
					permMu.Lock()
					ch := permResponses[key]
					delete(permResponses, key)
					permMu.Unlock()
					if ch != nil {
						ch <- res
					}
					continue
				}
				var params object
				_ = json.Unmarshal(msg.Params, &params)
				logEntry("rpc", object{"method": msg.Method, "params": params})

				switch msg.Method {
				case "initialize":
					emit(object{"jsonrpc": "2.0", "id": msg.ID, "result": object{
						"protocolVersion":   1,
						"agentCapabilities": object{"loadSession": true},
					}})
				case "session/new":
					sessionID = fmt.Sprintf("%s-sess-%d", agent, time.Now().UnixNano())
					emit(object{"jsonrpc": "2.0", "id": msg.ID, "result": object{
						"sessionId":     sessionID,
						"configOptions": configOptionsFor(),
					}})
				case "session/load":
					sid, _ := params["sessionId"].(string)
					if sid == "stale-session" {
						emit(object{"jsonrpc": "2.0", "id": msg.ID, "error": object{"code": -32000, "message": "Session not found"}})
						continue
					}
					sessionID = sid
					// Replay old messages while loading; client must ignore them.
					sendText("old", "REPLAYED_MUST_BE_IGNORED")
					emit(object{"jsonrpc": "2.0", "id": msg.ID, "result": object{
						"sessionId":     sessionID,
						"configOptions": configOptionsFor(),
					}})
				case "session/set_config_option", "session/set_mode", "session/close":
					emit(object{"jsonrpc": "2.0", "id": msg.ID, "result": object{
						"configOptions": configOptionsFor(),
					}})
				case "session/cancel":
					cancelMu.Lock()
					if cancelCh != nil {
						close(cancelCh)
						cancelCh = nil
					}
					cancelMu.Unlock()
				case "session/prompt":
					idCopy := append(json.RawMessage(nil), msg.ID...)
					var promptText string
					if blocks, ok := params["prompt"].([]any); ok && len(blocks) > 0 {
						if first, ok := blocks[0].(map[string]any); ok {
							promptText, _ = first["text"].(string)
						}
					}
					cancelMu.Lock()
					ch := make(chan struct{})
					cancelCh = ch
					cancelMu.Unlock()

					go func(reqID json.RawMessage, text string, cancelled <-chan struct{}) {
						defer func() {
							cancelMu.Lock()
							if cancelCh == ch {
								cancelCh = nil
							}
							cancelMu.Unlock()
						}()
						// A correction: the rules, then the text between <texte> tags.
						if start := strings.Index(text, "<texte>\n"); start >= 0 && strings.HasSuffix(text, "\n</texte>") {
							source := strings.TrimSuffix(text[start+len("<texte>\n"):], "\n</texte>")
							// It must refuse every tool request.
							respCh := make(chan object, 1)
							permMu.Lock()
							permResponses["perm-correction"] = respCh
							permMu.Unlock()
							emit(object{"jsonrpc": "2.0", "id": "perm-correction", "method": "session/request_permission", "params": object{
								"sessionId": sessionID,
								"toolCall":  object{"toolCallId": "call-correction", "name": "read_file", "kind": "read", "title": "Read file"},
								"options":   []object{{"optionId": "allow", "name": "Allow", "kind": "allow_once"}},
							}})
							select {
							case permResp := <-respCh:
								logEntry("permission", permResp)
							case <-cancelled:
								emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "cancelled"}})
								return
							}
							if gate := os.Getenv("FAKE_ACP_CORRECTION_GATE"); gate != "" {
								fixed := strings.ReplaceAll(source, "fille", "filles")
								encoded, _ := json.Marshal(fixed)
								prefix := `{"text":` + string(encoded) + `,"explanations":[`
								sendText("c1", prefix)
								for {
									select {
									case <-cancelled:
										emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "cancelled"}})
										return
									default:
									}
									if _, err := os.Stat(gate); err == nil {
										break
									}
									time.Sleep(10 * time.Millisecond)
								}
								if os.Getenv("FAKE_ACP_CORRECTION_FAIL") == "1" {
									os.Exit(1)
								}
								explanation := `{"from":"fille","to":"filles","reason":"Après « les », le nom prend le pluriel."}`
								sendText("c1", explanation)
								for {
									select {
									case <-cancelled:
										emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "cancelled"}})
										return
									default:
									}
									if _, err := os.Stat(gate + ".finish"); err == nil {
										break
									}
									time.Sleep(10 * time.Millisecond)
								}
								sendText("c1", `]}`)
								emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "end_turn"}})
								return
							}
							sendText("c1", `{"text":"Les filles","explanations":[{"from":"fille","to":"filles","reason":"Après « les », le nom prend le pluriel."}]}`)
							emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "end_turn"}})
							return
						}

						switch {
						case strings.Contains(text, "pi confirm"):
							// As pi-acp: the bash call titled with its command ("pi confirm
							// <command>"), then the confirm-actions extension's question as a
							// "pi-ui-" request.
							command := strings.TrimSpace(text[strings.Index(text, "pi confirm")+len("pi confirm"):])
							sendUpdate(object{"sessionUpdate": "tool_call", "toolCallId": "pi-bash-1", "title": command, "kind": "execute", "status": "pending"})
							sendUpdate(object{"sessionUpdate": "tool_call_update", "toolCallId": "pi-bash-1", "status": "in_progress"})
							respCh := make(chan object, 1)
							permMu.Lock()
							permResponses["0"] = respCh
							permMu.Unlock()
							emit(object{"jsonrpc": "2.0", "id": 0, "method": "session/request_permission", "params": object{
								"sessionId": sessionID,
								"toolCall": object{"toolCallId": "pi-ui-1", "title": "bash", "kind": "other", "status": "pending",
									"rawInput": object{"method": "confirm", "title": "bash", "message": command}},
								"options": []object{{"optionId": "yes", "name": "Yes", "kind": "allow_once"}, {"optionId": "no", "name": "No", "kind": "reject_once"}},
							}})
							permResp := <-respCh
							outcome, _ := permResp["outcome"].(map[string]any)
							if outcome["optionId"] == "yes" {
								sendUpdate(object{"sessionUpdate": "tool_call_update", "toolCallId": "pi-bash-1", "status": "completed"})
								sendText("p1", "Fait.")
							} else {
								sendUpdate(object{"sessionUpdate": "tool_call_update", "toolCallId": "pi-bash-1", "status": "failed"})
								sendText("p1", "Refusé.")
							}
							emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "end_turn"}})
						case strings.Contains(text, "mcp_allow"):
							sendUpdate(object{
								"sessionUpdate": "tool_call",
								"toolCallId":    "call-mcp-1",
								"name":          "call_mcp_tool",
								"kind":          "execute",
								"status":        "pending",
								"title":         "MCP Tool search_threads",
								"rawInput":      object{"ServerName": "google-gmail", "ToolName": "search_threads", "Arguments": object{"query": "in:inbox"}},
							})
							respCh := make(chan object, 1)
							permMu.Lock()
							permResponses["perm-mcp-1"] = respCh
							permMu.Unlock()
							emit(object{
								"jsonrpc": "2.0",
								"id":      "perm-mcp-1",
								"method":  "session/request_permission",
								"params": object{
									"sessionId": sessionID,
									"toolCall": object{
										"toolCallId": "call-mcp-1",
										"name":       "call_mcp_tool",
										"kind":       "execute",
										"title":      "MCP Tool search_threads",
										"rawInput":   object{"ServerName": "google-gmail", "ToolName": "search_threads", "Arguments": object{"query": "in:inbox"}},
									},
									"options": []object{
										{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
										{"optionId": "deny", "name": "Deny", "kind": "reject_once"},
									},
								},
							})
							var permResp object
							select {
							case permResp = <-respCh:
							case <-cancelled:
								emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "cancelled"}})
								return
							}
							outcome, _ := permResp["outcome"].(map[string]any)
							if outcome["outcome"] == "selected" && outcome["optionId"] == "allow" {
								sendUpdate(object{"sessionUpdate": "tool_call_update", "toolCallId": "call-mcp-1", "status": "completed"})
								sendText("m2", "Boîte de réception consultée.")
							} else {
								sendUpdate(object{"sessionUpdate": "tool_call_update", "toolCallId": "call-mcp-1", "status": "failed"})
								sendText("m2", "Accès refusé.")
							}
							emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "end_turn"}})
						case strings.Contains(text, "permission"):
							sendText("m1", "Je vais vérifier.")
							sendUpdate(object{
								"sessionUpdate": "tool_call",
								"toolCallId":    "call-perm-1",
								"name":          "run_command",
								"kind":          "execute",
								"status":        "pending",
								"title":         "echo hi",
								"rawInput":      object{"CommandLine": "echo hi", "toolSummary": "Echo greeting"},
							})
							respCh := make(chan object, 1)
							permMu.Lock()
							permResponses["perm-rpc-1"] = respCh
							permMu.Unlock()
							// Deliberately use a string RPC ID like agy acp does.
							emit(object{
								"jsonrpc": "2.0",
								"id":      "perm-rpc-1",
								"method":  "session/request_permission",
								"params": object{
									"sessionId": sessionID,
									"toolCall": object{
										"toolCallId": "call-perm-1",
										"name":       "run_command",
										"kind":       "execute",
										"title":      "echo hi",
										"rawInput":   object{"CommandLine": "echo hi", "toolSummary": "Echo greeting"},
									},
									"options": []object{
										{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
										{"optionId": "deny", "name": "Deny", "kind": "reject_once"},
									},
								},
							})
							var permResp object
							select {
							case permResp = <-respCh:
							case <-cancelled:
								emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "cancelled"}})
								return
							}
							logEntry("perm_resp", permResp)
							outcome, _ := permResp["outcome"].(map[string]any)
							if outcome["outcome"] == "selected" && outcome["optionId"] == "allow" {
								sendUpdate(object{"sessionUpdate": "tool_call_update", "toolCallId": "call-perm-1", "status": "completed"})
								sendText("m2", "Autorisé et exécuté.")
								emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "end_turn"}})
							} else if outcome["outcome"] == "cancelled" {
								emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "cancelled"}})
							} else {
								sendUpdate(object{"sessionUpdate": "tool_call_update", "toolCallId": "call-perm-1", "status": "failed"})
								sendText("m2", "Commande refusée.")
								emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "end_turn"}})
							}
						case strings.Contains(text, "hang"):
							sendText("m1", "Partial")
							<-cancelled
							emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "cancelled"}})
						case strings.Contains(text, "tool"):
							sendText("m1", "Je regarde.")
							sendUpdate(object{"sessionUpdate": "tool_call", "toolCallId": "t1", "name": "run_command", "kind": "execute", "status": "pending", "title": "Terminal", "rawInput": object{}})
							sendUpdate(object{"sessionUpdate": "tool_call_update", "toolCallId": "t1", "rawInput": object{"CommandLine": "ls `-la`\n /tmp"}, "title": "ls -la /tmp"})
							sendUpdate(object{"sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "failed"})
							sendText("m2", "C'est fait.")
							emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "end_turn"}})
						case strings.Contains(text, "error"):
							emit(object{"jsonrpc": "2.0", "id": reqID, "error": object{"code": -32000, "message": "Usage limit reached"}})
						case strings.Contains(text, "burst"):
							sendUpdate(object{"sessionUpdate": "agent_thought_chunk", "content": object{"type": "text", "text": "**Reasoning** about the answer."}})
							sendText("m1", "Voici une réponse assez longue envoyée en un seul gros paquet pour vérifier que le lisseur la découpe de façon fluide à l'écran.")
							emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "end_turn"}})
						case strings.Contains(text, "crash"):
							sendText("m1", "Avant")
							time.Sleep(15 * time.Millisecond)
							os.Exit(3)
						default:
							sendText("m1", "Bonjour ")
							sendText("m1", "Ian")
							emit(object{"jsonrpc": "2.0", "id": reqID, "result": object{"stopReason": "end_turn"}})
						}
					}(idCopy, promptText, ch)
				}
			}
		}
		if err != nil {
			break
		}
	}
}

func testBackend(t *testing.T) (*backend, string) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	b, err := newBackend(ctx, io.Discard, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { b.shutdown(); cancel() })
	logFile := filepath.Join(t.TempDir(), "acp.log")
	t.Setenv("FAKE_ACP_LOG", logFile)
	exe, _ := os.Executable()
	b.acpCommands = map[string][]string{
		"gemini": {exe, "--fake-acp", "gemini"},
		"qwen":   {exe, "--fake-acp", "qwen"},
	}
	dir := t.TempDir()
	b.permissionPaths = map[string]string{"gemini": filepath.Join(dir, "settings.json"), "qwen": filepath.Join(dir, "qwen-permissions.json")}
	b.streamInterval = 0
	b.chatURL = "http://127.0.0.1:1"
	return b, logFile
}

type acpLogRecord struct {
	Agent   string
	Kind    string
	Payload object
}

func readACPLog(t *testing.T, path string) []acpLogRecord {
	t.Helper()
	data, _ := os.ReadFile(path)
	var records []acpLogRecord
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		if line == "" {
			continue
		}
		parts := strings.SplitN(line, " ", 3)
		if len(parts) != 3 {
			continue
		}
		var payload object
		_ = json.Unmarshal([]byte(parts[2]), &payload)
		records = append(records, acpLogRecord{Agent: parts[0], Kind: parts[1], Payload: payload})
	}
	return records
}

// chatCompletion is llama-server's complete OpenAI-style reply.
func chatCompletion(content string) object {
	return object{"choices": []object{{"message": object{"role": "assistant", "content": content}, "finish_reason": "stop"}}}
}

func jsonResponse(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(v)
}

func waitChat(t *testing.T, b *backend, key string, check func([]chatMessage, bool) bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		b.mu.Lock()
		ok := check(b.state.Conversations[key].Messages, b.runtime(key).run != nil)
		b.mu.Unlock()
		if ok {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	t.Fatalf("conversation %s did not reach the expected state: %+v", key, b.state.Conversations[key].Messages)
}

func TestGeminiInitializesAppliesConfigAndPersistsSession(t *testing.T) {
	b, logFile := testBackend(t)
	if _, err := b.handle(b.ctx, "send", parameters{Conversation: "gemini", Text: "Salut"}); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool {
		return !running && len(rows) == 2 && rows[1].State == "complete" && rows[1].Content == "Bonjour Ian"
	})
	sawModel, sawThoughtLevel, sawMode := "", "", ""
	for _, rec := range readACPLog(t, logFile) {
		if rec.Agent == "gemini" && rec.Kind == "rpc" && rec.Payload["method"] == "session/set_config_option" {
			params, _ := rec.Payload["params"].(map[string]any)
			if params["configId"] == "model" {
				sawModel, _ = params["value"].(string)
			}
			if params["configId"] == "thought_level" {
				sawThoughtLevel, _ = params["value"].(string)
			}
			if params["configId"] == "mode" {
				sawMode, _ = params["value"].(string)
			}
		}
	}
	if sawModel != "gemini-4-hydrogen" || sawThoughtLevel != "low" || sawMode != "accept-edits" || b.state.Conversations["gemini"].SessionID == "" {
		t.Fatalf("bad gemini init: model=%q thought_level=%q mode=%q session=%q", sawModel, sawThoughtLevel, sawMode, b.state.Conversations["gemini"].SessionID)
	}
}

func TestQwenFollowsItsOwnPermissionRules(t *testing.T) {
	b, logFile := testBackend(t)
	raw, _ := json.Marshal(object{"permissions": object{"allow": []string{"command(*)"}, "ask": []string{"command(rm)"}}})
	_ = os.WriteFile(b.permissionPaths["qwen"], raw, 0600)
	// Gemini's rules never apply to Qwen.
	raw, _ = json.Marshal(object{"permissions": object{"allow": []string{"command(rm)"}}})
	_ = os.WriteFile(b.permissionPaths["gemini"], raw, 0600)

	// An allowed command runs without a card.
	if _, err := b.send("qwen", "pi confirm ls -a", nil); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "qwen", func(rows []chatMessage, running bool) bool {
		return !running && len(rows) == 2 && rows[1].State == "complete"
	})
	reply := b.state.Conversations["qwen"].Messages[1]
	// One step for the command, kept a terminal after updates without a kind.
	if want := []chatStep{{Kind: "terminal", Summary: "ls -a", Status: "done"}}; reply.Content != "Fait." || !slices.Equal(reply.Steps, want) {
		t.Fatalf("unexpected pi reply: %q %+v", reply.Content, reply.Steps)
	}

	// A risky one, even chained after an allowed one, shows its card.
	if _, err := b.send("qwen", "pi confirm cd /tmp && rm -rf x", nil); err != nil {
		t.Fatal(err)
	}
	var perm object
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline) && perm == nil; time.Sleep(10 * time.Millisecond) {
		res, err := b.handle(b.ctx, "status", parameters{Conversation: "qwen"})
		if err != nil {
			t.Fatal(err)
		}
		items := res.(object)["items"].([]object)
		perm, _ = items[len(items)-1]["permission"].(object)
	}
	if perm == nil || perm["title"] != "Lancer cette commande ?" || perm["detail"] != "cd /tmp && rm -rf x" || perm["subtitle"] != "pi" {
		t.Fatalf("a risky command must show its card: %+v", perm)
	}
	if _, err := b.handle(b.ctx, "respondPermission", parameters{Conversation: "qwen", RequestID: perm["requestId"].(string), OptionID: "no"}); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "qwen", func(rows []chatMessage, running bool) bool {
		return !running && len(rows) == 4 && rows[3].State == "complete"
	})
	if got := b.state.Conversations["qwen"].Messages[3].Content; got != "Refusé." {
		t.Fatalf("a refused command must be blocked, got %q", got)
	}
	for _, rec := range readACPLog(t, logFile) {
		if rec.Kind == "start" && rec.Agent == "gemini" {
			t.Fatal("a Qwen message must not start Antigravity")
		}
	}
}

func TestPiConfirmationsFollowTheRules(t *testing.T) {
	b, _ := testBackend(t)
	raw, _ := json.Marshal(object{"permissions": object{"allow": []string{"command(*)", "write_file(/home/ian/notes)"}, "deny": []string{"command(dd)"}}})
	_ = os.WriteFile(b.permissionPaths["qwen"], raw, 0600)
	confirm := func(tool, message string) acpToolUpdate {
		return acpToolUpdate{ToolCallID: "pi-ui-1", Kind: "other", RawInput: object{"method": "confirm", "title": tool, "message": message}}
	}
	for _, tc := range []struct {
		u    acpToolUpdate
		want string
	}{
		{confirm("bash", "ls -a"), "allow"},
		{confirm("bash", "dd if=/dev/zero of=/dev/sda"), "deny"},
		{confirm("write", "/home/ian/notes/a.md"), "allow"},
		{confirm("edit", "/home/ian/.bashrc"), "ask"},
		{confirm("Autre chose ?", "ls"), "ask"},
	} {
		if got := b.evaluatePermission("qwen", piRuleTarget(tc.u)); got != tc.want {
			t.Errorf("%v = %s, want %s", tc.u.RawInput, got, tc.want)
		}
	}
	if title, _, _ := permissionPresentation(confirm("edit", "/home/ian/.bashrc")); title != "Modifier ce fichier ?" {
		t.Fatalf("edit question = %q", title)
	}
}

func TestSelectedConversationPersists(t *testing.T) {
	b, _ := testBackend(t)
	res, err := b.handle(b.ctx, "status", parameters{})
	if err != nil || res.(object)["conversation"] != "gemini" {
		t.Fatalf("Gemini is selected by default: %+v %v", res, err)
	}
	if res, err = b.handle(b.ctx, "select", parameters{Conversation: "qwen"}); err != nil || res.(object)["conversation"] != "qwen" {
		t.Fatalf("select must return the conversation's snapshot: %+v %v", res, err)
	}
	reloaded, err := loadState(b.stateDir)
	if err != nil || reloaded.Selected != "qwen" {
		t.Fatalf("the selection must survive a restart: %+v %v", reloaded, err)
	}
	if _, err := b.handle(b.ctx, "select", parameters{Conversation: "claude"}); err == nil {
		t.Fatal("an unknown conversation cannot be selected")
	}
}

func TestPiToolSummaries(t *testing.T) {
	cases := map[string]string{"read": "Lit hostname", "write": "Écrit hostname", "edit": "Modifie hostname", "ls": "Liste hostname", "bash": ""}
	for title, want := range cases {
		if got := piToolSummary(title, object{"path": "/etc/hostname"}); got != want {
			t.Errorf("piToolSummary(%q) = %q, want %q", title, got, want)
		}
	}
	if got := piToolSummary("grep", object{"pattern": "TODO"}); got != "Cherche « TODO »" {
		t.Errorf("grep summary = %q", got)
	}
	// pi-acp sends the path once; the completion update carries none.
	run := &agentRun{}
	updateACPTool(run, acpToolUpdate{ToolCallID: "r", Title: "read", Kind: "read", Status: "pending", RawInput: object{"path": "/etc/hostname"}})
	updateACPTool(run, acpToolUpdate{ToolCallID: "r", Status: "completed"})
	if want := (chatStep{Kind: "read", Summary: "Lit hostname", Detail: "/etc/hostname", Status: "done"}); run.steps[0] != want {
		t.Errorf("the read step lost its file: %+v", run.steps[0])
	}
}

func TestInteractivePermissionResumesSameTurnAndSupportsCancel(t *testing.T) {
	b, _ := testBackend(t)
	if _, err := b.send("gemini", "run with permission", nil); err != nil {
		t.Fatal(err)
	}
	var requestID string
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		res, err := b.handle(b.ctx, "status", parameters{Conversation: "gemini"})
		if err != nil {
			t.Fatal(err)
		}
		items := res.(object)["items"].([]object)
		last := items[len(items)-1]
		if perm, ok := last["permission"].(object); ok && perm != nil {
			if last["thinking"] != false {
				t.Fatal("bubble should stop pulsing thinking while waiting for permission")
			}
			requestID = perm["requestId"].(string)
			if perm["title"] != "Echo greeting" || perm["detail"] != "echo hi" {
				t.Fatalf("unexpected permission payload: %+v", perm)
			}
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if requestID == "" {
		t.Fatal("permission prompt never arrived")
	}
	if _, err := b.handle(b.ctx, "respondPermission", parameters{Conversation: "gemini", RequestID: requestID, OptionID: "allow"}); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool {
		return !running && len(rows) == 2 && rows[1].State == "complete"
	})
	allowed := b.state.Conversations["gemini"].Messages[1]
	if allowed.Content != "Autorisé et exécuté." {
		t.Fatalf("unexpected reply after allow: %q", allowed.Content)
	}
	wantSteps := []chatStep{
		{Kind: "note", Summary: "Je vais vérifier.", Status: "done"},
		{Kind: "terminal", Summary: "Echo greeting", Detail: "echo hi", Status: "done"},
	}
	if !slices.Equal(allowed.Steps, wantSteps) {
		t.Fatalf("unexpected steps after allow:\ngot:  %+v\nwant: %+v", allowed.Steps, wantSteps)
	}

	if _, err := b.send("gemini", "second permission", nil); err != nil {
		t.Fatal(err)
	}
	deadline = time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		b.mu.Lock()
		hasPerm := b.runtime("gemini").run != nil && b.runtime("gemini").run.permission != nil
		b.mu.Unlock()
		if hasPerm {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	b.cancel("gemini")
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool {
		return !running && len(rows) == 4 && rows[3].State == "stopped"
	})
}

func TestChatStreamsPersistsAndResumesSessionViaLoad(t *testing.T) {
	b, logFile := testBackend(t)
	b.state.Conversations["gemini"].Draft = "unsent draft"
	if _, err := b.handle(b.ctx, "send", parameters{Conversation: "gemini", Text: "Salut"}); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool {
		return !running && rows[1].Content == "Bonjour Ian" && rows[1].State == "complete"
	})
	session := b.state.Conversations["gemini"].SessionID
	b.shutdown()

	restored, err := newBackend(b.ctx, io.Discard, b.stateDir)
	if err != nil {
		t.Fatal(err)
	}
	restored.acpCommands = b.acpCommands
	restored.streamInterval = 0
	t.Cleanup(restored.shutdown)
	c := restored.state.Conversations["gemini"]
	if len(c.Messages) < 2 || c.Draft != "unsent draft" || c.SessionID != session {
		t.Fatal("state was not preserved")
	}
	if _, err := restored.send("gemini", "Encore", nil); err != nil {
		t.Fatal(err)
	}
	waitChat(t, restored, "gemini", func(rows []chatMessage, running bool) bool {
		return !running && len(rows) == 4 && rows[3].State == "complete"
	})
	if got := restored.state.Conversations["gemini"].Messages[3].Content; got != "Bonjour Ian" {
		t.Fatalf("replayed load content leaked into reply: %q", got)
	}
	loaded := false
	for _, rec := range readACPLog(t, logFile) {
		if rec.Agent == "gemini" && rec.Kind == "rpc" && rec.Payload["method"] == "session/load" {
			params, _ := rec.Payload["params"].(map[string]any)
			if params["sessionId"] == session {
				loaded = true
			}
		}
	}
	if !loaded {
		t.Fatal("session/load was not called with saved session ID")
	}
	info, _ := os.Stat(filepath.Join(b.stateDir, "state.json"))
	if info.Mode().Perm() != 0600 {
		t.Fatal("history is not private")
	}
}

func TestStaleSessionFallsBackToNewSession(t *testing.T) {
	b, _ := testBackend(t)
	b.state.Conversations["gemini"].SessionID = "stale-session"
	if _, err := b.send("gemini", "Salut", nil); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool {
		return !running && len(rows) == 2 && rows[1].State == "complete"
	})
	if b.state.Conversations["gemini"].SessionID == "stale-session" || b.state.Conversations["gemini"].SessionID == "" {
		t.Fatalf("stale session was not replaced: %q", b.state.Conversations["gemini"].SessionID)
	}
}

func TestChatShowsToolCallsAndProviderErrors(t *testing.T) {
	b, _ := testBackend(t)
	if _, err := b.send("gemini", "tool please", nil); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool { return !running && len(rows) == 2 })
	toolReply := b.state.Conversations["gemini"].Messages[1]
	wantSteps := []chatStep{
		{Kind: "note", Summary: "Je regarde.", Status: "done"},
		{Kind: "terminal", Summary: "ls -la /tmp", Detail: "ls '-la' /tmp", Status: "failed"},
	}
	if toolReply.Content != "C'est fait." || !slices.Equal(toolReply.Steps, wantSteps) || toolReply.DurationMs <= 0 {
		t.Fatalf("tool call not summarized: %q %+v (%d ms)", toolReply.Content, toolReply.Steps, toolReply.DurationMs)
	}
	if _, err := b.send("gemini", "error please", nil); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool { return !running && len(rows) == 4 })
	reply := b.state.Conversations["gemini"].Messages[3]
	if reply.State != "failed" || !strings.Contains(reply.display()["text"].(string), "Usage limit reached") {
		t.Fatalf("provider error hidden: %+v", reply)
	}
}

func TestChatCancellationKeepsPartialReplyAndCrashFails(t *testing.T) {
	b, logFile := testBackend(t)
	if _, err := b.send("gemini", "hang please", nil); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool { return running && rows[1].Content == "Partial" })
	_, _ = b.handle(b.ctx, "cancel", parameters{Conversation: "gemini"})
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool {
		return !running && rows[1].State == "stopped" && rows[1].Content == "Partial"
	})
	sawCancel := false
	for _, rec := range readACPLog(t, logFile) {
		if rec.Agent == "gemini" && rec.Kind == "rpc" && rec.Payload["method"] == "session/cancel" {
			sawCancel = true
		}
	}
	if !sawCancel {
		t.Fatal("stop did not send session/cancel")
	}
	if _, err := b.send("gemini", "crash please", nil); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool {
		return !running && len(rows) == 4 && rows[3].State == "failed"
	})
	if _, err := b.send("gemini", "Hello", nil); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool {
		return !running && len(rows) == 6 && rows[5].State == "complete"
	})
}

func TestChatResetStartsANewSessionAndKeepsDraft(t *testing.T) {
	b, _ := testBackend(t)
	b.state.Conversations["gemini"].Draft = "Unsent draft"
	if _, err := b.send("gemini", "hang please", nil); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool { return running && rows[1].Content == "Partial" })
	old := b.state.Conversations["gemini"].SessionID
	result, err := b.handle(b.ctx, "reset", parameters{Conversation: "gemini"})
	if err != nil {
		t.Fatal(err)
	}
	snapshot := result.(object)
	if len(snapshot["items"].([]object)) != 0 || snapshot["generating"] != false || snapshot["resetRevision"] != snapshot["revision"] || snapshot["draft"] != "Unsent draft" {
		t.Fatalf("bad reset snapshot: %v", snapshot)
	}
	if _, err := b.send("gemini", "Fresh question", nil); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool {
		return !running && len(rows) == 2 && rows[1].State == "complete"
	})
	if b.state.Conversations["gemini"].SessionID == old || b.state.Conversations["gemini"].SessionID == "" {
		t.Fatal("reset kept the previous model context")
	}
	restored, err := newBackend(b.ctx, io.Discard, b.stateDir)
	if err != nil {
		t.Fatal(err)
	}
	if len(restored.state.Conversations["gemini"].Messages) != 2 || restored.state.Conversations["gemini"].Draft != "Unsent draft" {
		t.Fatal("reset was not persisted or changed the draft")
	}
}

func TestChatResetFailurePreservesHistory(t *testing.T) {
	b, _ := testBackend(t)
	b.state.Conversations["gemini"].Messages = []chatMessage{{ID: "keep", Role: "user", Content: "Keep"}}
	blocked := filepath.Join(b.stateDir, "blocked")
	if err := os.WriteFile(blocked, nil, 0600); err != nil {
		t.Fatal(err)
	}
	b.stateDir = blocked
	if _, err := b.handle(b.ctx, "reset", parameters{Conversation: "gemini"}); err == nil {
		t.Fatal("reset reported success despite a storage failure")
	}
	if len(b.state.Conversations["gemini"].Messages) != 1 || b.runtime("gemini").resetRevision != 0 {
		t.Fatal("failed reset discarded history")
	}
}

func TestStatePrunesUnknownConversationsAndSelectsGemini(t *testing.T) {
	dir := t.TempDir()
	_ = os.WriteFile(filepath.Join(dir, "state.json"), []byte(`{"version":2,"selected":"openai","conversations":{"openai":{"messages":[{"id":"a","role":"user","content":"old"}]},"claude":{"messages":[]},"gemini":{"messages":[{"id":"g1","role":"assistant","content":"x","state":"generating"}],"draft":"gem"}}}`), 0600)
	b, err := newBackend(context.Background(), io.Discard, dir)
	if err != nil {
		t.Fatal(err)
	}
	if b.state.Selected != "gemini" {
		t.Fatalf("selection did not fall back to gemini: %q", b.state.Selected)
	}
	if len(b.state.Conversations) != 2 || b.state.Conversations["gemini"] == nil || b.state.Conversations["qwen"] == nil {
		t.Fatalf("unknown conversations were not pruned: %+v", b.state.Conversations)
	}
	if b.state.Conversations["gemini"].Messages[0].State != "interrupted" {
		t.Fatalf("unexpected loaded state: %+v", b.state.Conversations["gemini"])
	}
}

func TestPaginationSearchAndEscaping(t *testing.T) {
	b, _ := testBackend(t)
	rows := []chatMessage{}
	for i := 0; i < 60; i++ {
		rows = append(rows, chatMessage{ID: fmt.Sprint(i), Role: "user", Content: "hi"})
	}
	rows[0] = chatMessage{ID: "0", Role: "user", Content: "<b>Été</b>\n  # pas un titre"}
	rows[1] = chatMessage{ID: "1", Role: "assistant", Content: "Un **résumé** rapide", State: "complete"}
	b.state.Conversations["gemini"].Messages = rows
	page, err := b.handle(b.ctx, "messages", parameters{Conversation: "gemini"})
	if err != nil || len(page.(object)["items"].([]object)) != 50 || page.(object)["oldestCursor"] != "10" {
		t.Fatalf("bad page: %v %v", page, err)
	}
	page, _ = b.handle(b.ctx, "messages", parameters{Conversation: "gemini", Cursor: "10"})
	if len(page.(object)["items"].([]object)) != 10 || page.(object)["hasMore"] != false {
		t.Fatal("bad older page")
	}
	if _, err := b.handle(b.ctx, "messages", parameters{Conversation: "gemini", Cursor: "61"}); err == nil {
		t.Fatal("accepted an invalid cursor")
	}
	if _, err := b.handle(b.ctx, "messages", parameters{Conversation: "openai"}); err == nil {
		t.Fatal("accepted an unknown conversation")
	}
	user := rows[0].display()
	if html := user["html"].(string); !strings.Contains(html, "&lt;b&gt;") || strings.Contains(html, "<b>") || strings.Contains(html, "<h1>") {
		t.Fatalf("user text not literal: %v", html)
	}
	result, _ := b.handle(b.ctx, "search", parameters{Conversation: "gemini", Query: "ETE titre"})
	if ids := result.(object)["ids"].([]string); len(ids) != 1 || ids[0] != "0" {
		t.Fatalf("wrong matches: %v", ids)
	}
	result, _ = b.handle(b.ctx, "search", parameters{Conversation: "gemini", Query: "resume"})
	if ids := result.(object)["ids"].([]string); len(ids) != 1 || ids[0] != "1" {
		t.Fatalf("accent-insensitive search failed: %v", ids)
	}
}

func TestProtocolKeepsDraftsAndRejectsUnknownConversations(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var output bytes.Buffer
	b, err := newBackend(ctx, &output, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	input := strings.Join([]string{
		`{"id":1,"method":"saveDraft","params":{"conversation":"gemini","text":"Brouillon Gemini"}}`,
		`{"id":2,"method":"getDraft","params":{"conversation":"gemini"}}`,
		`{"id":3,"method":"status","params":{"conversation":"claude"}}`,
		`not json`,
		`{"id":4,"method":"unknown"}`,
		`{"id":5,"method":"send","params":{"conversation":"gemini","text":"   "}}`,
	}, "\n") + "\n"
	if err := b.serve(strings.NewReader(input)); err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(output.String()), "\n")
	if len(lines) != 6 || !strings.Contains(lines[1], `"text":"Brouillon Gemini"`) || !strings.Contains(lines[2], "invalid_params") ||
		!strings.Contains(lines[3], "invalid_request") || !strings.Contains(lines[4], "unknown_method") || !strings.Contains(lines[5], "invalid_params") {
		t.Fatalf("unexpected protocol output:\n%s", output.String())
	}
	restored, _ := newBackend(ctx, io.Discard, b.stateDir)
	status, _ := restored.handle(ctx, "status", parameters{Conversation: "gemini"})
	if restored.state.Conversations["gemini"].Draft != "Brouillon Gemini" || status.(object)["draft"] != "Brouillon Gemini" {
		t.Fatal("draft was not persisted")
	}
}

func TestThinkingFlagCoversWaitsAndToolCalls(t *testing.T) {
	waiting := chatMessage{Role: "assistant", State: "generating"}.display()
	if waiting["thinking"] != true || waiting["text"] != "…" {
		t.Fatalf("an empty reply is not thinking: %v", waiting)
	}
	if done := (chatMessage{Role: "assistant", Content: "Fini", State: "complete"}).display(); done["thinking"] != false {
		t.Fatal("a finished reply still thinks")
	}
	b, _ := testBackend(t)
	events := &lockedBuffer{}
	b.mu.Lock()
	b.out = events
	b.mu.Unlock()
	if _, err := b.send("gemini", "tool please", nil); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool { return !running && len(rows) == 2 })
	sawToolThinking, sawText := false, false
	for _, line := range strings.Split(strings.TrimSpace(events.String()), "\n") {
		var record struct {
			Data struct {
				Items []object `json:"items"`
			} `json:"data"`
		}
		_ = json.Unmarshal([]byte(line), &record)
		for _, item := range record.Data.Items {
			text, _ := item["text"].(string)
			if item["thinking"] == true && item["activity"] == "ls -la /tmp" && !strings.Contains(text, "Je regarde") {
				sawToolThinking = true
			}
			if item["thinking"] == false && strings.HasSuffix(text, "C'est fait.") {
				sawText = true
			}
		}
	}
	if !sawToolThinking || !sawText {
		t.Fatalf("thinking did not follow the tool call and the text:\n%s", events.String())
	}
}

// The backend writes events from several goroutines.
type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buf.Write(p)
}
func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buf.String()
}

func TestThinkingLevelsApplyLiveAndPersist(t *testing.T) {
	b, logFile := testBackend(t)
	result, err := b.handle(b.ctx, "status", parameters{Conversation: "gemini"})
	if err != nil {
		t.Fatal(err)
	}
	if level := result.(object)["thinkingLevel"]; level != "low" {
		t.Fatalf("Gemini should start at low (Hydrogen fast), got %v", level)
	}
	if _, err := b.handle(b.ctx, "setThinking", parameters{Conversation: "gemini", Level: "medium"}); err == nil {
		t.Fatal("Gemini only accepts low and xhigh")
	}
	if _, err := b.handle(b.ctx, "setThinking", parameters{Conversation: "gemini", Level: "max"}); err == nil {
		t.Fatal("Gemini stops at xhigh")
	}
	if _, err := b.handle(b.ctx, "send", parameters{Conversation: "gemini", Text: "Salut"}); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool { return !running && len(rows) == 2 })
	if _, err := b.handle(b.ctx, "setThinking", parameters{Conversation: "gemini", Level: "xhigh"}); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		sawNeon, sawXHigh := false, false
		for _, rec := range readACPLog(t, logFile) {
			if rec.Agent == "gemini" && rec.Kind == "rpc" && rec.Payload["method"] == "session/set_config_option" {
				params, _ := rec.Payload["params"].(map[string]any)
				if params["configId"] == "model" && params["value"] == "gemini-4-neon" {
					sawNeon = true
				}
				if params["configId"] == "thought_level" && params["value"] == "xhigh" {
					sawXHigh = true
				}
			}
		}
		if sawNeon && sawXHigh {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("the running ACP server did not receive both model=gemini-4-neon (%v) and thought_level=xhigh (%v)", sawNeon, sawXHigh)
		}
		time.Sleep(20 * time.Millisecond)
	}
	restarted, err := newBackend(b.ctx, io.Discard, b.stateDir)
	if err != nil {
		t.Fatal(err)
	}
	if level := restarted.thinkingLevelLocked("gemini"); level != "xhigh" {
		t.Fatalf("the level was not saved, got %q", level)
	}
	// Legacy medium/high values fall back cleanly to the default fast mode.
	restarted.state.Conversations["gemini"].Thinking = "medium"
	if level := restarted.thinkingLevelLocked("gemini"); level != "low" {
		t.Fatalf("legacy level did not fall back to low, got %q", level)
	}
}

func TestThoughtChunksPersistAndPacerSmoothsBursts(t *testing.T) {
	b, _ := testBackend(t)
	b.streamInterval = 8 * time.Millisecond
	events := &lockedBuffer{}
	b.mu.Lock()
	b.out = events
	b.mu.Unlock()
	if _, err := b.send("gemini", "burst please", nil); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool {
		return !running && len(rows) == 2 && rows[1].State == "complete"
	})
	reply := b.state.Conversations["gemini"].Messages[1]
	if reply.Thought != "**Reasoning** about the answer." {
		t.Fatalf("thought not saved: %q", reply.Thought)
	}
	if !strings.Contains(reply.Content, "de façon fluide") {
		t.Fatalf("burst reply truncated: %q", reply.Content)
	}
	displayed := reply.display()
	if html, _ := displayed["thoughtHtml"].(string); !strings.Contains(html, "<strong>Reasoning</strong>") {
		t.Fatalf("thought markdown not rendered: %v", displayed)
	}
	partialSnapshots := 0
	for _, line := range strings.Split(strings.TrimSpace(events.String()), "\n") {
		var rec struct {
			Data struct {
				Items []object `json:"items"`
			} `json:"data"`
		}
		if json.Unmarshal([]byte(line), &rec) != nil {
			continue
		}
		for _, item := range rec.Data.Items {
			text, _ := item["text"].(string)
			if item["state"] == "generating" && len(text) > 2 && len(text) < len(reply.Content) {
				partialSnapshots++
			}
		}
	}
	if partialSnapshots < 3 {
		t.Fatalf("expected smooth paced updates, got only %d intermediate snapshots", partialSnapshots)
	}
}

func TestMCPToolFormattingCoversLazyAndEagerCalls(t *testing.T) {
	run := &agentRun{}
	if !updateACPTool(run, acpToolUpdate{
		ToolCallID: "m1",
		Name:       "call_mcp_tool",
		RawInput: object{
			"ServerName": "google-gmail",
			"ToolName":   "search_threads",
			"Arguments":  object{"query": "from:alice"},
		},
	}) {
		t.Fatal("expected lazy MCP tool update to emit")
	}
	if !updateACPTool(run, acpToolUpdate{
		ToolCallID: "m2",
		Name:       "mcp_google-gmail_send_message",
		RawInput:   object{"to": []string{"bob@example.com"}, "subject": "Hello"},
	}) {
		t.Fatal("expected eager MCP tool update to emit")
	}
	if !updateACPTool(run, acpToolUpdate{
		ToolCallID: "m3",
		Name:       "mcp_google-calendar_list_calendars",
		RawInput:   object{"toolSummary": "List user calendars"},
	}) {
		t.Fatal("expected eager MCP toolSummary-only update to emit")
	}
	if !updateACPTool(run, acpToolUpdate{
		ToolCallID: "m4",
		Name:       "mcp_google-calendar_list_events",
		RawInput:   object{"toolSummary": "List Lucie events", "calendarId": "lucie@example.com"},
	}) {
		t.Fatal("expected eager MCP toolSummary+arg update to emit")
	}
	want := []chatStep{
		{Kind: "mail", Summary: "Gmail · search threads", Detail: "from:alice", Status: "running"},
		{Kind: "mail", Summary: "Gmail · send message", Detail: `{"subject":"Hello","to":["bob@example.com"]}`, Status: "running"},
		{Kind: "calendar", Summary: "List user calendars", Status: "running"},
		{Kind: "calendar", Summary: "List Lucie events", Detail: "lucie@example.com", Status: "running"},
	}
	if !slices.Equal(run.steps, want) || run.text() != "" {
		t.Fatalf("unexpected MCP tool steps:\ngot:  %+v\nwant: %+v", run.steps, want)
	}
	if got := run.activity(); got != "List Lucie events" {
		t.Fatalf("activity should follow the running tool, got %q", got)
	}
}

func TestPermissionRulesHonorPrecedenceAndAutoApproveMCP(t *testing.T) {
	b, _ := testBackend(t)
	safeDir := t.TempDir()
	otherDir := t.TempDir()
	settings := object{
		"permissions": object{
			"allow": []string{
				"mcp(google-gmail/*)",
				"mcp(google-tasks/list_tasks)",
				"read_file(" + safeDir + ")",
			},
			"ask": []string{
				"mcp(google-gmail/send_message)",
			},
			"deny": []string{
				"mcp(google-gmail/trash_thread)",
			},
		},
	}
	raw, _ := json.Marshal(settings)
	if err := os.WriteFile(b.permissionPaths["gemini"], raw, 0600); err != nil {
		t.Fatal(err)
	}

	cases := []struct {
		name string
		u    acpToolUpdate
		want string
	}{
		{
			name: "lazy mcp wildcard allow",
			u:    acpToolUpdate{Name: "call_mcp_tool", RawInput: object{"ServerName": "google-gmail", "ToolName": "search_threads"}},
			want: "allow",
		},
		{
			name: "eager mcp wildcard allow",
			u:    acpToolUpdate{Name: "mcp_google-gmail_get_thread"},
			want: "allow",
		},
		{
			name: "ask overrides allow",
			u:    acpToolUpdate{Name: "call_mcp_tool", RawInput: object{"ServerName": "google-gmail", "ToolName": "send_message"}},
			want: "ask",
		},
		{
			name: "deny overrides allow",
			u:    acpToolUpdate{Name: "call_mcp_tool", RawInput: object{"ServerName": "google-gmail", "ToolName": "trash_thread"}},
			want: "deny",
		},
		{
			name: "exact mcp tool allow",
			u:    acpToolUpdate{Name: "call_mcp_tool", RawInput: object{"ServerName": "google-tasks", "ToolName": "list_tasks"}},
			want: "allow",
		},
		{
			name: "other mcp tool still asks",
			u:    acpToolUpdate{Name: "call_mcp_tool", RawInput: object{"ServerName": "google-tasks", "ToolName": "delete_task"}},
			want: "ask",
		},
		{
			name: "read_file inside allowed dir",
			u:    acpToolUpdate{Name: "read_file", RawInput: object{"Path": filepath.Join(safeDir, "sub", "shot.png")}},
			want: "allow",
		},
		{
			name: "read_file traversal blocked",
			u:    acpToolUpdate{Name: "read_file", RawInput: object{"Path": filepath.Join(safeDir, "..", filepath.Base(otherDir), "secret")}},
			want: "ask",
		},
		{
			name: "shell command never auto-allowed by mcp/read rules",
			u:    acpToolUpdate{Name: "run_command", RawInput: object{"CommandLine": "rm -rf /tmp/x"}},
			want: "ask",
		},
	}
	for _, tc := range cases {
		if got := b.evaluatePermission("gemini", tc.u); got != tc.want {
			t.Errorf("%s: got %q, want %q", tc.name, got, tc.want)
		}
	}

	// End-to-end ACP flow: allowed MCP tool completes without ever pausing for user approval.
	events := &lockedBuffer{}
	b.mu.Lock()
	b.out = events
	b.mu.Unlock()
	if _, err := b.send("gemini", "mcp_allow check", nil); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool {
		return !running && len(rows) == 2 && rows[1].State == "complete"
	})
	reply := b.state.Conversations["gemini"].Messages[1]
	if !strings.Contains(reply.Content, "Boîte de réception consultée.") {
		t.Fatalf("expected auto-approved MCP turn to complete, got: %q", reply.Content)
	}
	if strings.Contains(events.String(), `"permission":{`) {
		t.Fatalf("auto-approved MCP call should not emit an interactive permission prompt:\n%s", events.String())
	}
}

func TestPermissionPresentationFormatsEmailsAndCommands(t *testing.T) {
	title, sub, detail := permissionPresentation(acpToolUpdate{
		Name: "mcp_google-gmail_send_message",
		RawInput: object{
			"toolSummary": "Send dinner email",
			"to":          []any{"lucie@example.com"},
			"subject":     "Ce soir",
			"body":        "On mange à 20h ?",
			"attachments": []any{"/home/ian/Downloads/menu.pdf"},
		},
	})
	if title != "Send dinner email" || sub != "google-gmail · send_message" {
		t.Fatalf("unexpected email header: title=%q sub=%q", title, sub)
	}
	if !strings.Contains(detail, "To: lucie@example.com") || !strings.Contains(detail, "Subject: Ce soir") || !strings.Contains(detail, "Attachments: menu.pdf") || !strings.Contains(detail, "On mange à 20h ?") {
		t.Fatalf("unexpected email detail:\n%s", detail)
	}

	_, bSub, bDetail := permissionPresentation(acpToolUpdate{
		Name:     "mcp_beeper_send_message",
		RawInput: object{"toolSummary": "Répond à Lucie", "chatID": "!c1", "chatTitle": "Lucie", "text": "J'arrive !"},
	})
	if bSub != "beeper · send_message" || bDetail != "To: Lucie\n\nJ'arrive !" {
		t.Fatalf("unexpected Beeper presentation: %q / %q", bSub, bDetail)
	}

	cTitle, cSub, cDetail := permissionPresentation(acpToolUpdate{
		Name:     "run_command",
		RawInput: object{"toolSummary": "Remove old file", "CommandLine": "rm /tmp/old.txt"},
	})
	if cTitle != "Remove old file" || cSub != "run_command" || cDetail != "rm /tmp/old.txt" {
		t.Fatalf("unexpected command presentation: %q / %q / %q", cTitle, cSub, cDetail)
	}
}

func TestActivityHeadlineAndTrailingComment(t *testing.T) {
	cases := map[string]string{
		"**Checking the inbox**\n\nI will search.":                     "Checking the inbox",
		"User wants the latest mail. Searching the inbox next.":        "User wants the latest mail.",
		"Looking at version 1.2 first: then the rest":                  "Looking at version 1.2 first",
		"Request targets emailing a screenshot\nto a specific address": "Request targets emailing a screenshot",
	}
	for in, want := range cases {
		if got := thoughtHeadline(in); got != want {
			t.Errorf("thoughtHeadline(%q) = %q, want %q", in, got, want)
		}
	}

	run := &agentRun{thought: "Old idea.\n\nFresh plan here."}
	if got := run.activity(); got != "Fresh plan here." {
		t.Fatalf("activity should use the latest reasoning paragraph, got %q", got)
	}
	run.current = "Je regarde."
	updateACPTool(run, acpToolUpdate{ToolCallID: "t", Name: "run_command", Status: "completed", RawInput: object{"CommandLine": "ls"}})
	if got := run.activity(); got != "" {
		t.Fatalf("reasoning from before the tool call must not be shown again, got %q", got)
	}
	run.current = "Rien trouvé."
	run.commentsToSteps()
	run.reclaimTrailingNote()
	if run.text() != "Rien trouvé." || len(run.steps) != 2 {
		t.Fatalf("a comment after the last tool must stay the answer: %q %+v", run.text(), run.steps)
	}
}

func TestCommandOutputMarksCompletedStepAsFailed(t *testing.T) {
	run := &agentRun{}
	start := func(id string) {
		updateACPTool(run, acpToolUpdate{ToolCallID: id, Name: "run_command", Kind: "execute", Status: "pending",
			RawInput: object{"CommandLine": "dig +short github.com", "toolSummary": "Résolution DNS"}})
	}
	finish := func(id string, content, rawOutput string) {
		u := acpToolUpdate{ToolCallID: id, Status: "completed"}
		if content != "" {
			u.Content = json.RawMessage(content)
		}
		if rawOutput != "" {
			u.RawOutput = json.RawMessage(rawOutput)
		}
		updateACPTool(run, u)
	}
	start("sandbox")
	finish("sandbox", `[{"type":"content","content":{"type":"text","text":"Command failed to run: connecting to sandbox server"}}]`, "")
	start("missing")
	finish("missing", `[{"type":"content","content":{"type":"text","text":"Created At: x\nCommand exited with code 127.\n\nCommand output:\nbash: dig: command not found"}}]`, "")
	start("exitcode")
	finish("exitcode", "", `{"exitCode":2}`)
	start("ok")
	finish("ok", `[{"type":"content","content":{"type":"text","text":"Command exited with code 0.\n\nCommand output:\n4.163.8.144"}}]`, "")
	got := []string{}
	for _, step := range run.steps {
		got = append(got, step.Status)
	}
	if want := []string{"failed", "failed", "failed", "done"}; !slices.Equal(got, want) {
		t.Fatalf("statuses = %v, want %v", got, want)
	}
}

func TestCommandPermissionRules(t *testing.T) {
	b, _ := testBackend(t)
	write := func(allow ...string) {
		raw, _ := json.Marshal(object{"permissions": object{"allow": allow}})
		if err := os.WriteFile(b.permissionPaths["gemini"], raw, 0600); err != nil {
			t.Fatal(err)
		}
	}
	run := func(cmd string) acpToolUpdate {
		return acpToolUpdate{Name: "run_command", Kind: "execute", RawInput: object{"CommandLine": cmd, "BypassSandbox": true}}
	}
	write("command(*)")
	if got := b.evaluatePermission("gemini", run("nix shell nixpkgs#dig -c dig github.com")); got != "allow" {
		t.Fatalf("command(*) should allow every command, got %s", got)
	}
	if got := b.evaluatePermission("gemini", acpToolUpdate{Name: "call_mcp_tool", RawInput: object{"ServerName": "google-gmail", "ToolName": "send_message"}}); got != "ask" {
		t.Fatalf("command(*) must not allow MCP tools, got %s", got)
	}
	write("command(git)")
	for cmd, want := range map[string]string{
		"git status": "allow", "git": "allow", "gitk": "ask", "rm -rf /tmp/x": "ask",
		"git status && git diff": "allow", "git status && rm -rf ~": "ask", "git log | rm x": "ask",
	} {
		if got := b.evaluatePermission("gemini", run(cmd)); got != want {
			t.Errorf("command(git) on %q = %s, want %s", cmd, got, want)
		}
	}
	// Every command of a line counts, wherever it hides.
	raw, _ := json.Marshal(object{"permissions": object{"allow": []string{"command(*)"}, "ask": []string{"command(rm)", "command(git push)"}}})
	if err := os.WriteFile(b.permissionPaths["gemini"], raw, 0600); err != nil {
		t.Fatal(err)
	}
	for cmd, want := range map[string]string{
		"ls -la":                           "allow",
		"git push origin main":             "ask",
		"git pushy":                        "allow",
		"cd /tmp; rm -rf x":                "ask",
		"echo $(rm x)":                     "ask",
		"for f in *; do FOO=1 rm $f; done": "ask",
		"if true\nthen rm x\nfi":           "ask",
		"rmdir x":                          "allow",
	} {
		if got := b.evaluatePermission("gemini", run(cmd)); got != want {
			t.Errorf("%q = %s, want %s", cmd, got, want)
		}
	}
}

func TestFileReadAndWritePermissionRules(t *testing.T) {
	b, _ := testBackend(t)
	raw, _ := json.Marshal(object{"permissions": object{"allow": []string{"read_file(*)", "write_file(*)"}}})
	if err := os.WriteFile(b.permissionPaths["gemini"], raw, 0600); err != nil {
		t.Fatal(err)
	}
	for _, u := range []acpToolUpdate{
		{Name: "view_file", RawInput: object{"AbsolutePath": "/home/ian/Downloads/devis.pdf"}},
		{Name: "list_dir", RawInput: object{"DirectoryPath": "/etc"}},
		{Name: "write_to_file", RawInput: object{"TargetFile": "/home/ian/Pictures/smiley.png"}},
		{Name: "replace_file_content", RawInput: object{"TargetFile": "/home/ian/notes.md"}},
	} {
		if got := b.evaluatePermission("gemini", u); got != "allow" {
			t.Errorf("%s should be allowed, got %s", u.Name, got)
		}
	}
	if got := b.evaluatePermission("gemini", acpToolUpdate{Name: "call_mcp_tool", RawInput: object{"ServerName": "google-gmail", "ToolName": "send_message"}}); got != "ask" {
		t.Fatalf("file rules must not allow sending mail, got %s", got)
	}

	raw, _ = json.Marshal(object{"permissions": object{"allow": []string{"write_file(/home/ian/Pictures)"}}})
	_ = os.WriteFile(b.permissionPaths["gemini"], raw, 0600)
	if got := b.evaluatePermission("gemini", acpToolUpdate{Name: "write_to_file", RawInput: object{"TargetFile": "/home/ian/Pictures/a.png"}}); got != "allow" {
		t.Fatalf("write inside the allowed folder, got %s", got)
	}
	if got := b.evaluatePermission("gemini", acpToolUpdate{Name: "write_to_file", RawInput: object{"TargetFile": "/home/ian/.bashrc"}}); got != "ask" {
		t.Fatalf("write outside the allowed folder must ask, got %s", got)
	}
}

func TestURLPermissionRules(t *testing.T) {
	b, _ := testBackend(t)
	write := func(allow ...string) {
		raw, _ := json.Marshal(object{"permissions": object{"allow": allow}})
		if err := os.WriteFile(b.permissionPaths["gemini"], raw, 0600); err != nil {
			t.Fatal(err)
		}
	}
	read := func(u string) acpToolUpdate {
		return acpToolUpdate{Name: "read_url_content", RawInput: object{"Url": u}}
	}
	write("read_url(*)", "download_url(*)")
	if got := b.evaluatePermission("gemini", read("https://nixos.org/manual")); got != "allow" {
		t.Fatalf("read_url(*) should allow reading pages, got %s", got)
	}
	if got := b.evaluatePermission("gemini", acpToolUpdate{Name: "webview_browser", RawInput: object{"Url": "https://bank.example"}}); got != "ask" {
		t.Fatalf("read_url(*) must not allow driving the browser, got %s", got)
	}
	write("read_url(wikipedia.org)")
	for u, want := range map[string]string{
		"https://fr.wikipedia.org/wiki/NixOS": "allow",
		"https://wikipedia.org/":              "allow",
		"https://notwikipedia.org/":           "ask",
		"https://wikipedia.org.evil.example/": "ask",
	} {
		if got := b.evaluatePermission("gemini", read(u)); got != want {
			t.Errorf("read_url(wikipedia.org) on %s = %s, want %s", u, got, want)
		}
	}
}

func TestPastedImagesAreSentToTheAgentAndKeptInHistory(t *testing.T) {
	b, logFile := testBackend(t)
	png := []byte("\x89PNG\r\n\x1a\nfake")
	b.readClipboard = func(_ context.Context, args ...string) ([]byte, error) {
		if args[0] == "--list-types" {
			return []byte("text/html\nimage/png\n"), nil
		}
		return png, nil
	}
	res, err := b.handle(b.ctx, "pasteImage", parameters{Conversation: "gemini"})
	if err != nil {
		t.Fatal(err)
	}
	path := res.(object)["path"].(string)
	if filepath.Dir(path) != b.attachmentsDir() || filepath.Ext(path) != ".png" {
		t.Fatalf("pasted image saved at %s", path)
	}
	if _, err := b.send("gemini", "", []string{"/etc/passwd"}); err == nil {
		t.Fatal("only pasted images may be attached")
	}
	if _, err := b.send("gemini", "Décris l'image", []string{path}); err != nil {
		t.Fatal(err)
	}
	waitChat(t, b, "gemini", func(rows []chatMessage, running bool) bool { return !running && len(rows) == 2 })
	user := b.state.Conversations["gemini"].Messages[0]
	if !slices.Equal(user.Images, []string{path}) || user.display()["images"].([]string)[0] != fileURL(path) {
		t.Fatalf("image not kept in history: %+v", user)
	}
	sawImage := false
	for _, rec := range readACPLog(t, logFile) {
		if rec.Kind == "rpc" && rec.Payload["method"] == "session/prompt" {
			params, _ := rec.Payload["params"].(map[string]any)
			blocks, _ := params["prompt"].([]any)
			if len(blocks) == 2 {
				img, _ := blocks[0].(map[string]any)
				sawImage = img["type"] == "image" && img["mimeType"] == "image/png" && img["data"] == base64.StdEncoding.EncodeToString(png)
			}
		}
	}
	if !sawImage {
		t.Fatal("the image was not sent in the ACP prompt")
	}
	if _, err := b.reset("gemini"); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("reset should delete the images of the cleared messages")
	}
}

func TestToolKindsCoverAntigravityTools(t *testing.T) {
	cases := map[string]string{
		"run_command": "terminal", "read_file": "read", "edit_file": "edit", "write_file": "edit",
		"search_web": "search", "read_url_content": "web", "browser_get_dom": "browser",
		"generate_image": "image", "update_steps": "plan", "manage_task": "plan",
		"invoke_subagent": "agent", "ask_question": "question",
		"mcp_google-gmail_send_message": "mail", "mcp_google-calendar_list_events": "calendar",
		"mcp_google-tasks_create_task": "tasks", "something_new": "tool",
		"mcp_beeper_send_message": "messages", "mcp_beeper_list_messages": "messages",
		"mcp_chrome_click": "browser", "mcp_chrome_take_snapshot": "browser",
		"codebase_search": "read", "task_boundary": "plan", "notify_user": "question",
		"wait_5_seconds": "wait", "browser_subagent": "browser", "browser_click_element": "browser",
	}
	for name, want := range cases {
		server, _, _ := splitMCPToolName(name, nil)
		if got := toolKind(name, server, ""); got != want {
			t.Errorf("toolKind(%q) = %q, want %q", name, got, want)
		}
	}
	actions := map[string]string{
		"click": "click", "hover": "hover", "navigate_page": "navigate", "fill_form": "type",
		"take_snapshot": "read", "take_screenshot": "look", "wait_for": "wait",
		"evaluate_script": "script", "lighthouse_audit": "",
	}
	for name, want := range actions {
		if got := browserAction(name); got != want {
			t.Errorf("browserAction(%q) = %q, want %q", name, got, want)
		}
	}
	run := &agentRun{}
	updateACPTool(run, acpToolUpdate{ToolCallID: "c", Name: "mcp_chrome_click", Status: "pending", RawInput: object{"uid": "1_4", "toolSummary": "Clic sur Répondre"}})
	updateACPTool(run, acpToolUpdate{ToolCallID: "r", Name: "run_command", Status: "pending", RawInput: object{"CommandLine": "ls"}})
	if run.steps[0].Action != "click" || run.steps[0].Summary != "Clic sur Répondre" || run.steps[1].Action != "" {
		t.Fatalf("only browser steps carry their action: %+v", run.steps)
	}
	if got := toolKind("call_mcp_tool", "google-tasks", ""); got != "tasks" {
		t.Errorf("lazy Google Tasks call = %q", got)
	}
	b, _ := testBackend(t)
	raw, _ := json.Marshal(object{"permissions": object{"allow": []string{"write_file(*)"}}})
	_ = os.WriteFile(b.permissionPaths["gemini"], raw, 0600)
	if got := b.evaluatePermission("gemini", acpToolUpdate{Name: "write_file", RawInput: object{"TargetFile": "/tmp/a"}}); got != "allow" {
		t.Fatalf("write_file(*) must cover the write_file tool, got %s", got)
	}
}
