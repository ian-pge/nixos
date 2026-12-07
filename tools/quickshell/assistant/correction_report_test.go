package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
)

func TestCorrectionProvidersReportsAndToolIsolation(t *testing.T) {
	b, log := testBackend(t)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		jsonResponse(w, object{"done": true, "message": object{"content": `{"text":"Les filles","explanations":[{"from":"fille","to":"filles","reason":"Avec les, le nom est au pluriel."},{"from":"other","to":"word","reason":"must not appear"}]}`}})
	}))
	defer server.Close()
	b.chatURL = server.URL
	for _, provider := range []string{"qwen", "openai"} {
		r, err := b.runCorrection(context.Background(), parameters{Conversation: provider, Text: "Les fille", Review: true})
		if err != nil {
			t.Fatal(err)
		}
		if r.Text != "Les filles" || r.ReportID == "" || len(r.Explanations) != 1 || !strings.Contains(r.Explanations[0].Reason, "pluriel") {
			t.Fatalf("bad report: %+v", r)
		}
		if !strings.Contains(correctionSnapshot(b)["html"].(string), `color:#ed8796`) {
			t.Fatal("correction not highlighted")
		}
		b.correctionJobs.Wait()
		b.decideCorrection(parameters{ReportID: r.ReportID, Status: "accept"})
		b.finishCorrection(parameters{ReportID: r.ReportID, Status: "applied"})
		if correctionSnapshot(b)["state"] != "applied" {
			t.Fatal("missing applied status")
		}
	}
	records := readACPLog(t, log)
	sawNewWithSystemPrompt, sawReadOnly, sawDelete := false, false, false
	for _, rec := range records {
		if rec.Agent != "openai" || rec.Kind != "rpc" {
			continue
		}
		params, _ := rec.Payload["params"].(map[string]any)
		switch rec.Payload["method"] {
		case "session/new":
			if _, ok := params["systemPrompt"]; ok {
				sawNewWithSystemPrompt = true
			}
		case "session/set_config_option":
			if params["configId"] == "mode" && params["value"] == "read-only" {
				sawReadOnly = true
			}
		case "session/delete":
			sawDelete = true
		}
	}
	if !sawNewWithSystemPrompt || !sawReadOnly || !sawDelete {
		t.Fatalf("missing correction isolation/cleanup: sp=%v ro=%v del=%v", sawNewWithSystemPrompt, sawReadOnly, sawDelete)
	}
	if len(b.state.Conversations["gemini"].Messages) != 0 {
		t.Fatal("correction polluted chat history")
	}
}
func TestCorrectionSocketUsesPanelAndRejectsUnknownProviders(t *testing.T) {
	b, _ := testBackend(t)
	runtime, err := os.MkdirTemp("/tmp", "qc-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(runtime)
	t.Setenv("XDG_RUNTIME_DIR", runtime)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		jsonResponse(w, object{"done": true, "message": object{"content": `{"text":"Les filles","explanations":[]}`}})
	}))
	defer server.Close()
	b.chatURL = server.URL
	stop, err := b.serveCorrectionSocket()
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	response, err := requestCorrectionPanel(context.Background(), parameters{Action: "correct", Conversation: "qwen", Text: "Les fille", Review: true})
	if err != nil || response["ok"] != true {
		t.Fatalf("%v %v", response, err)
	}
	if b.correction == nil || b.correction["source"] != "Les fille" {
		t.Fatal("Chrome correction did not reach the panel")
	}
	response, err = requestCorrectionPanel(context.Background(), parameters{Action: "correct", Conversation: "unknown", Text: "private"})
	if err != nil || response["ok"] != false {
		t.Fatal("unsupported provider accepted")
	}
}
