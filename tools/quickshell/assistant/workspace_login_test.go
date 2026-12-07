package main

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestWorkspaceLoginSavesDesktopClientCredentials(t *testing.T) {
	dir := t.TempDir()
	client := filepath.Join(dir, "client.json")
	os.WriteFile(client, []byte(`{"installed":{"client_id":"desktop-id","client_secret":"desktop-secret"}}`), 0o600)

	var exchanged url.Values
	google := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		r.ParseForm()
		exchanged = r.PostForm
		io.WriteString(w, `{"access_token":"at","token_type":"Bearer","refresh_token":"rt","expires_in":3599,
			"scope":"https://mail.google.com/ https://www.googleapis.com/auth/calendar https://www.googleapis.com/auth/tasks"}`)
	}))
	defer google.Close()
	oldAuth, oldToken, oldOpen := googleAuthEndpoint, googleTokenEndpoint, openBrowser
	googleAuthEndpoint, googleTokenEndpoint = "https://accounts.example/auth", google.URL
	var requested url.Values
	openBrowser = func(target string) {
		parsed, _ := url.Parse(target)
		requested = parsed.Query()
		go func() {
			response, err := http.Get(requested.Get("redirect_uri") + "/?code=c0de&state=" + url.QueryEscape(requested.Get("state")))
			if err == nil {
				response.Body.Close()
			}
		}()
	}
	var saved googleCredentials
	oldSave := saveGoogleCredentials
	saveGoogleCredentials = func(_ context.Context, creds googleCredentials) error { saved = creds; return nil }
	defer func() {
		googleAuthEndpoint, googleTokenEndpoint, openBrowser, saveGoogleCredentials = oldAuth, oldToken, oldOpen, oldSave
	}()

	var log strings.Builder
	if err := workspaceLogin(context.Background(), client, &log); err != nil {
		t.Fatal(err, log.String())
	}
	if !strings.HasPrefix(requested.Get("redirect_uri"), "http://127.0.0.1:") || requested.Get("code_challenge_method") != "S256" ||
		requested.Get("access_type") != "offline" || requested.Get("scope") != strings.Join(workspaceLoginScopes, " ") {
		t.Fatalf("authorization request %v", requested)
	}
	if exchanged.Get("code") != "c0de" || exchanged.Get("code_verifier") == "" || exchanged.Get("client_secret") != "desktop-secret" {
		t.Fatalf("token exchange %v", exchanged)
	}
	if strings.Contains(log.String(), "Attention") {
		t.Fatalf("all scopes were granted: %s", log.String())
	}

	if saved != (googleCredentials{ClientID: "desktop-id", ClientSecret: "desktop-secret", RefreshToken: "rt"}) {
		t.Fatalf("saved credentials %+v", saved)
	}
}

func TestReadDesktopClientRejectsWebClients(t *testing.T) {
	path := filepath.Join(t.TempDir(), "web.json")
	os.WriteFile(path, []byte(`{"web":{"client_id":"x"}}`), 0o600)
	if _, _, err := readDesktopClient(path); err == nil {
		t.Fatal("web client accepted")
	}
	if _, _, err := readDesktopClient(""); err == nil {
		t.Fatal("missing path accepted")
	}
}
