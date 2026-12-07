package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"time"
)

// Full Gmail, Calendar and Tasks access, which the bridge's tools (send,
// drafts, labels, event and task edits) need.
var workspaceLoginScopes = []string{
	"https://mail.google.com/",
	"https://www.googleapis.com/auth/calendar",
	"https://www.googleapis.com/auth/tasks",
}

var (
	googleAuthEndpoint  = "https://accounts.google.com/o/oauth2/v2/auth"
	googleTokenEndpoint = "https://oauth2.googleapis.com/token"
	// openBrowser is replaced in tests.
	openBrowser = func(target string) { _ = exec.Command("xdg-open", target).Start() }
)

// workspaceLogin authorizes a Google « Desktop app » OAuth client with the
// loopback redirect and PKCE, then stores the client and its refresh token in
// the GNOME keyring. No authorized domain or web redirect is involved.
func workspaceLogin(ctx context.Context, clientPath string, log io.Writer) error {
	clientID, clientSecret, err := readDesktopClient(clientPath)
	if err != nil {
		return err
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return err
	}
	defer listener.Close()
	redirect := "http://" + listener.Addr().String()
	verifier, state := randomToken(48), randomToken(24)
	challenge := sha256.Sum256([]byte(verifier))
	authURL := googleAuthEndpoint + "?" + url.Values{
		"client_id":             {clientID},
		"redirect_uri":          {redirect},
		"response_type":         {"code"},
		"scope":                 {strings.Join(workspaceLoginScopes, " ")},
		"code_challenge":        {base64.RawURLEncoding.EncodeToString(challenge[:])},
		"code_challenge_method": {"S256"},
		"state":                 {state},
		"access_type":           {"offline"},
		"prompt":                {"consent"},
	}.Encode()

	type result struct {
		code string
		err  error
	}
	results := make(chan result, 1)
	server := &http.Server{ReadHeaderTimeout: 10 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		query := r.URL.Query()
		var res result
		switch {
		case query.Get("state") != state:
			res.err = errors.New("OAuth state mismatch")
		case query.Get("error") != "":
			res.err = errors.New("Google refused: " + query.Get("error"))
		case query.Get("code") == "":
			res.err = errors.New("no authorization code")
		default:
			res.code = query.Get("code")
		}
		message := "Gmail, Agenda et Tasks connectés. Vous pouvez fermer cet onglet."
		if res.err != nil {
			message = "Échec : " + res.err.Error()
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		fmt.Fprintf(w, "<!doctype html><meta charset=utf-8><title>Quickshell</title><p style=\"font:16px sans-serif;margin:3em\">%s</p>", html.EscapeString(message))
		select {
		case results <- res:
		default:
		}
	})}
	go server.Serve(listener)
	defer server.Close()

	fmt.Fprintln(log, "Ouverture du navigateur pour autoriser Gmail, Google Agenda et Google Tasks.")
	fmt.Fprintln(log, "Si rien ne s'ouvre, ouvrez cette adresse :\n"+authURL)
	openBrowser(authURL)

	waitCtx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	var res result
	select {
	case res = <-results:
	case <-waitCtx.Done():
		return errors.New("timed out waiting for the browser authorization")
	}
	if res.err != nil {
		return res.err
	}
	form := url.Values{
		"grant_type":    {"authorization_code"},
		"code":          {res.code},
		"client_id":     {clientID},
		"client_secret": {clientSecret},
		"redirect_uri":  {redirect},
		"code_verifier": {verifier},
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, googleTokenEndpoint, strings.NewReader(form.Encode()))
	if err != nil {
		return err
	}
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	response, err := (&http.Client{Timeout: 30 * time.Second}).Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	var token struct {
		RefreshToken string `json:"refresh_token"`
		Scope        string `json:"scope"`
		Error        string `json:"error"`
	}
	_ = json.NewDecoder(io.LimitReader(response.Body, 1<<20)).Decode(&token)
	if response.StatusCode != http.StatusOK || token.RefreshToken == "" {
		return fmt.Errorf("Google token exchange failed (HTTP %d %s)", response.StatusCode, token.Error)
	}
	granted := " " + token.Scope + " "
	for _, scope := range workspaceLoginScopes {
		if !strings.Contains(granted, " "+scope+" ") {
			fmt.Fprintln(log, "Attention : accès non accordé à", scope, "(case décochée sur l'écran Google).")
		}
	}
	if err := saveGoogleCredentials(ctx, googleCredentials{ClientID: clientID, ClientSecret: clientSecret, RefreshToken: token.RefreshToken}); err != nil {
		return err
	}
	fmt.Fprintln(log, "Autorisation enregistrée dans le trousseau GNOME.")
	return nil
}

// saveGoogleCredentials is replaced in tests.
var saveGoogleCredentials = func(ctx context.Context, creds googleCredentials) error {
	raw, err := json.Marshal(creds)
	if err != nil {
		return err
	}
	args := append([]string{"store", "--label=Quickshell · Google (Gmail, Agenda, Tasks)"}, googleSecretAttributes...)
	cmd := exec.CommandContext(ctx, "secret-tool", args...)
	cmd.Stdin = strings.NewReader(string(raw))
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("secret-tool store: %v %s", err, strings.TrimSpace(string(out)))
	}
	return nil
}

func readDesktopClient(path string) (string, string, error) {
	if path == "" {
		return "", "", errors.New("usage: quickshell-workspace-mcp login CLIENT.json (a « Desktop app » OAuth client from Google Cloud)")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return "", "", err
	}
	var file struct {
		Installed *struct {
			ClientID     string `json:"client_id"`
			ClientSecret string `json:"client_secret"`
		} `json:"installed"`
	}
	if err := json.Unmarshal(data, &file); err != nil {
		return "", "", fmt.Errorf("invalid client JSON: %w", err)
	}
	if file.Installed == nil || file.Installed.ClientID == "" {
		return "", "", errors.New("this is not a « Desktop app » OAuth client (missing \"installed\")")
	}
	return file.Installed.ClientID, file.Installed.ClientSecret, nil
}

func randomToken(size int) string {
	buffer := make([]byte, size)
	if _, err := rand.Read(buffer); err != nil {
		panic(err)
	}
	return base64.RawURLEncoding.EncodeToString(buffer)
}
