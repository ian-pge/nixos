// quickshell-assistant serves the Gemini chat of the Quickshell bottom notch
// through Antigravity ACP and shares the spelling correction engine.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"sync"
	"syscall"
	"time"
)

// llama-server (system/llama-cpp.nix) serving Qwen 4 for local spelling
// correction, through its OpenAI-compatible API.
const localModelURL = "http://127.0.0.1:8012/v1/chat/completions"

type object = map[string]any
type request struct {
	ID     json.RawMessage `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
}
type rpcError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e *rpcError) Error() string     { return e.Message }
func fail(code, message string) error { return &rpcError{code, message} }

func safeError(err error) *rpcError {
	var r *rpcError
	if errors.As(err, &r) {
		return r
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return &rpcError{"timeout", "The local model did not respond in time."}
	}
	return &rpcError{"unavailable", "Action unavailable. Check that llama-server is running."}
}

type parameters struct {
	Action       string   `json:"action"`
	ReportID     string   `json:"reportId"`
	Status       string   `json:"status"`
	Review       bool     `json:"review"`
	Conversation string   `json:"conversation"`
	Text         string   `json:"text"`
	Query        string   `json:"query"`
	Cursor       string   `json:"cursor"`
	Level        string   `json:"level"`
	RequestID    string   `json:"requestId"`
	OptionID     string   `json:"optionId"`
	Images       []string `json:"images"`
}

type backend struct {
	mu       sync.Mutex
	writeMu  sync.Mutex
	out      io.Writer
	ctx      context.Context
	stateDir string
	// Each conversation's permission rules file; none means every request asks.
	permissionPaths  map[string]string
	readClipboard    func(ctx context.Context, args ...string) ([]byte, error)
	state            *diskState
	chatURL          string
	acpCommands      map[string][]string
	acpJobs          sync.WaitGroup
	streamInterval   time.Duration
	permSeq          uint64
	runtimes         map[string]*conversationRuntime
	revision         uint64
	correcting       bool
	correction       object
	correctionReview *correctionReview
	correctionJobs   sync.WaitGroup
}

func main() {
	nativeCorrection := flag.Bool("correction-native", false, "Chrome native messaging host for local spelling correction")
	workspaceMCP := flag.Bool("workspace-mcp", false, "Local MCP stdio server (arg: gmail|calendar|tasks|beeper, or login CLIENT.json)")
	flag.Bool("stdio", true, "JSONL protocol on stdin/stdout (default)")
	flag.Parse()
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	if *nativeCorrection {
		if err := serveNativeCorrection(ctx, os.Stdin, os.Stdout, ""); err != nil {
			fmt.Fprintln(os.Stderr, "Native correction request failed.")
		}
		return
	}
	if *workspaceMCP {
		service := "gmail"
		if flag.NArg() > 0 {
			service = flag.Arg(0)
		}
		if service == "login" {
			if err := workspaceLogin(ctx, flag.Arg(1), os.Stderr); err != nil {
				fmt.Fprintln(os.Stderr, "Google login failed:", err)
				os.Exit(1)
			}
			return
		}
		if err := serveWorkspaceMCP(ctx, service, os.Stdin, os.Stdout); err != nil {
			fmt.Fprintf(os.Stderr, "Workspace MCP (%s) failed: %v\n", service, err)
			os.Exit(1)
		}
		return
	}
	stateDir := os.Getenv("XDG_STATE_HOME")
	if stateDir == "" {
		home, _ := os.UserHomeDir()
		stateDir = filepath.Join(home, ".local", "state")
	}
	b, err := newBackend(ctx, os.Stdout, filepath.Join(stateDir, "quickshell-assistant"))
	if err != nil {
		fmt.Fprintln(os.Stderr, "quickshell-assistant: cannot open private local state:", err)
		os.Exit(1)
	}
	go func() { <-ctx.Done(); os.Stdin.Close() }()
	if closeSocket, err := b.serveCorrectionSocket(); err == nil {
		defer closeSocket()
	} else {
		fmt.Fprintln(os.Stderr, "Correction panel bridge unavailable.")
	}
	if err := b.serve(os.Stdin); err != nil {
		fmt.Fprintln(os.Stderr, "quickshell-assistant: invalid input stream")
	}
	b.shutdown()
	cancel()
}

func newBackend(ctx context.Context, out io.Writer, dir string) (*backend, error) {
	state, err := loadState(dir)
	if err != nil {
		return nil, err
	}
	// A reply cannot survive a restart; never present it as still running.
	for _, c := range state.Conversations {
		for i := range c.Messages {
			if c.Messages[i].State == "generating" {
				c.Messages[i].State = "interrupted"
			}
		}
	}
	// Gemini keeps Antigravity's own rules; Qwen has a file of its own, from Nix.
	permissionPaths := map[string]string{"qwen": os.Getenv("QUICKSHELL_ASSISTANT_QWEN_PERMISSIONS")}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		permissionPaths["gemini"] = filepath.Join(home, ".gemini", "antigravity-cli", "settings.json")
	}
	b := &backend{
		ctx:             ctx,
		out:             out,
		stateDir:        dir,
		permissionPaths: permissionPaths,
		state:           state,
		chatURL:         localModelURL,
		acpCommands:     map[string][]string{},
		streamInterval:  16 * time.Millisecond,
		runtimes:        map[string]*conversationRuntime{},
	}
	// Pasted images that no message kept, e.g. removed before sending.
	b.pruneAttachmentsLocked()
	return b, nil
}

func (b *backend) write(v any) {
	b.writeMu.Lock()
	defer b.writeMu.Unlock()
	_ = json.NewEncoder(b.out).Encode(v)
}
func (b *backend) emit(event string, data any) { b.write(object{"event": event, "data": data}) }

func (b *backend) serve(in io.Reader) error {
	var jobs sync.WaitGroup
	defer jobs.Wait()
	// Correction waits on a model. Everything else is ordered and immediate,
	// so a stop, permission response or reset is never queued behind it.
	slots := make(chan struct{}, 4)
	respond := func(req request, p parameters) {
		timeout := 90 * time.Second
		if req.Method == "correctText" {
			timeout = correctionBridgeTimeout
		}
		ctx, cancel := context.WithTimeout(b.ctx, timeout)
		defer cancel()
		result, err := b.handle(ctx, req.Method, p)
		if err != nil {
			b.write(object{"id": req.ID, "error": safeError(err)})
		} else {
			b.write(object{"id": req.ID, "result": result})
		}
	}
	s := bufio.NewScanner(in)
	s.Buffer(make([]byte, 64*1024), 1024*1024)
	for s.Scan() {
		var req request
		if err := json.Unmarshal(s.Bytes(), &req); err != nil || len(req.ID) == 0 || req.Method == "" {
			b.write(object{"id": nil, "error": &rpcError{"invalid_request", "Invalid JSONL request."}})
			continue
		}
		var p parameters
		if len(req.Params) > 0 && string(req.Params) != "null" {
			if err := json.Unmarshal(req.Params, &p); err != nil {
				b.write(object{"id": req.ID, "error": &rpcError{"invalid_params", "Invalid parameters."}})
				continue
			}
		}
		if req.Method != "correctText" {
			respond(req, p)
			continue
		}
		select {
		case slots <- struct{}{}:
			jobs.Add(1)
			go func() { defer jobs.Done(); defer func() { <-slots }(); respond(req, p) }()
		default:
			b.write(object{"id": req.ID, "error": &rpcError{"busy", "Several actions are running. Try again in a moment."}})
		}
	}
	return s.Err()
}

func (b *backend) shutdown() {
	b.mu.Lock()
	review := b.correctionReview
	if review != nil {
		review.cancel()
	}
	clients := []*acpClient{}
	for _, r := range b.runtimes {
		if r.run != nil {
			if r.run.permission != nil {
				r.run.permission.decide("")
			}
			if r.run.cancel != nil {
				r.run.cancel()
			}
		}
		if r.client != nil {
			clients = append(clients, r.client)
			r.client = nil
		}
	}
	b.mu.Unlock()

	var wait sync.WaitGroup
	for _, client := range clients {
		wait.Add(1)
		go func(c *acpClient) { defer wait.Done(); c.stop() }(client)
	}
	wait.Wait()
	b.acpJobs.Wait()
	b.correctionJobs.Wait()
}

func (b *backend) handle(ctx context.Context, method string, p parameters) (any, error) {
	if method == "correctText" {
		return b.runCorrection(ctx, p)
	}
	if method == "finishCorrection" {
		return b.finishCorrection(p)
	}
	if method == "decideCorrection" {
		return b.decideCorrection(p)
	}
	key, err := b.conversationKey(p.Conversation)
	if err != nil {
		return nil, err
	}
	switch method {
	case "select":
		return b.selectConversation(key)
	case "status":
		b.mu.Lock()
		defer b.mu.Unlock()
		return b.snapshotLocked(key), nil
	case "messages":
		b.mu.Lock()
		defer b.mu.Unlock()
		return b.pageLocked(key, p.Cursor)
	case "search":
		b.mu.Lock()
		defer b.mu.Unlock()
		return b.searchLocked(key, p.Query), nil
	case "send":
		return b.send(key, p.Text, p.Images)
	case "pasteImage":
		return b.pasteImage(ctx)
	case "respondPermission":
		return b.respondPermission(key, p.RequestID, p.OptionID)
	case "setThinking":
		return b.setThinking(key, p.Level)
	case "cancel":
		b.cancel(key)
		return object{}, nil
	case "reset":
		return b.reset(key)
	case "getDraft":
		b.mu.Lock()
		defer b.mu.Unlock()
		return object{"text": b.state.Conversations[key].Draft}, nil
	case "saveDraft":
		if len(p.Text) > 64*1024 {
			return nil, fail("invalid_params", "The draft is too long to save.")
		}
		b.mu.Lock()
		defer b.mu.Unlock()
		c := b.state.Conversations[key]
		before := c.Draft
		c.Draft = p.Text
		if err := b.persistLocked(); err != nil {
			c.Draft = before
			return nil, fail("storage", "Could not save the draft.")
		}
		return object{"text": p.Text}, nil
	}
	return nil, fail("unknown_method", "Unknown command.")
}
