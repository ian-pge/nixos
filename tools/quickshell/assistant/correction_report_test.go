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
	for _, provider := range []string{"qwen", "gemini"} {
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
	var model, thought, prompt, closed, refused bool
	for _, rec := range readACPLog(t, log) {
		params, _ := rec.Payload["params"].(map[string]any)
		switch {
		case rec.Kind == "permission":
			outcome, _ := rec.Payload["outcome"].(map[string]any)
			refused = outcome["outcome"] == "cancelled"
		case rec.Payload["method"] == "session/set_config_option":
			model = model || params["configId"] == "model" && params["value"] == correctionModel
			thought = thought || params["configId"] == "thought_level" && params["value"] == "low"
		case rec.Payload["method"] == "session/prompt":
			blocks, _ := params["prompt"].([]any)
			first, _ := blocks[0].(map[string]any)
			prompt = first["text"] == correctionMessage("Les fille")
		case rec.Payload["method"] == "session/close":
			closed = true
		}
	}
	if !model || !thought || !prompt || !closed || !refused {
		t.Fatalf("Gemini correction setup: model=%v thought=%v prompt=%v close=%v refused=%v", model, thought, prompt, closed, refused)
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
