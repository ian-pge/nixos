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

// Narrow read-only scopes: calendar list, events and tasks. No write access.
var oauthScopes = []string{
	"https://www.googleapis.com/auth/calendar.calendarlist.readonly",
	"https://www.googleapis.com/auth/calendar.events.readonly",
	"https://www.googleapis.com/auth/tasks.readonly",
}

const (
	authEndpoint  = "https://accounts.google.com/o/oauth2/v2/auth"
	tokenEndpoint = "https://oauth2.googleapis.com/token"
)

var errNotAuthorized = errors.New("not authorized")

// credentials are kept together in the keyring: impermanence keeps
// ~/.local/share/keyrings, and nothing else has to be persisted.
type credentials struct {
	ClientID     string `json:"client_id"`
	ClientSecret string `json:"client_secret"`
	RefreshToken string `json:"refresh_token"`
}

type credentialStore interface {
	Load(context.Context) (credentials, error)
	Save(context.Context, credentials) error
	Clear(context.Context) error
}

type secretToolStore struct{}

var secretAttributes = []string{"application", "quickshell-agenda", "service", "google-oauth"}

func (secretToolStore) Load(ctx context.Context) (credentials, error) {
	raw, err := exec.CommandContext(ctx, "secret-tool", append([]string{"lookup"}, secretAttributes...)...).Output()
	var creds credentials
	if err != nil || len(strings.TrimSpace(string(raw))) == 0 {
		return creds, errNotAuthorized
	}
	if err := json.Unmarshal(raw, &creds); err != nil || creds.RefreshToken == "" || creds.ClientID == "" {
		return creds, errNotAuthorized
	}
	return creds, nil
}

func (secretToolStore) Save(ctx context.Context, creds credentials) error {
	raw, err := json.Marshal(creds)
	if err != nil {
		return err
	}
	args := append([]string{"store", "--label=Quickshell · Google Agenda"}, secretAttributes...)
	cmd := exec.CommandContext(ctx, "secret-tool", args...)
	cmd.Stdin = strings.NewReader(string(raw))
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("secret-tool store: %v %s", err, strings.TrimSpace(string(out)))
	}
	return nil
}

func (secretToolStore) Clear(ctx context.Context) error {
	cmd := exec.CommandContext(ctx, "secret-tool", append([]string{"clear"}, secretAttributes...)...)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("secret-tool clear: %v %s", err, strings.TrimSpace(string(out)))
	}
	return nil
}

type clientFile struct {
	Installed *struct {
		ClientID     string `json:"client_id"`
		ClientSecret string `json:"client_secret"`
	} `json:"installed"`
}

func readClientFile(path string) (credentials, error) {
	var creds credentials
	if path == "" {
		return creds, errors.New("--client is required: the JSON of a « Desktop app » OAuth client from Google Cloud Console")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return creds, err
	}
	var file clientFile
	if err := json.Unmarshal(raw, &file); err != nil {
		return creds, fmt.Errorf("invalid client JSON: %w", err)
	}
	if file.Installed == nil || file.Installed.ClientID == "" {
		return creds, errors.New("this is not a « Desktop app » OAuth client (missing \"installed\")")
	}
	creds.ClientID, creds.ClientSecret = file.Installed.ClientID, file.Installed.ClientSecret
	return creds, nil
}

func randomURLString(bytes int) string {
	buffer := make([]byte, bytes)
	if _, err := rand.Read(buffer); err != nil {
		panic(err)
	}
	return base64.RawURLEncoding.EncodeToString(buffer)
}

// login runs the installed-app flow: loopback redirect on 127.0.0.1 and PKCE.
func login(ctx context.Context, store credentialStore, clientPath string, log io.Writer) error {
	creds, err := readClientFile(clientPath)
	if err != nil {
		return err
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return err
	}
	defer listener.Close()
	redirect := "http://" + listener.Addr().String()
	verifier, state := randomURLString(48), randomURLString(24)
	challenge := sha256.Sum256([]byte(verifier))
	authURL := authEndpoint + "?" + url.Values{
		"client_id":             {creds.ClientID},
		"redirect_uri":          {redirect},
		"response_type":         {"code"},
		"scope":                 {strings.Join(oauthScopes, " ")},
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
		message := "Agenda connecté. Vous pouvez fermer cet onglet."
		if res.err != nil {
			message = "Échec : " + res.err.Error()
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		fmt.Fprintf(w, "<!doctype html><meta charset=utf-8><title>Quickshell Agenda</title><p style=\"font:16px sans-serif;margin:3em\">%s</p>", html.EscapeString(message))
		select {
		case results <- res:
		default:
		}
	})}
	go server.Serve(listener)
	defer server.Close()

	fmt.Fprintln(log, "Ouverture du navigateur pour autoriser l'accès en lecture seule à Google Agenda et Google Tasks.")
	fmt.Fprintln(log, "Si rien ne s'ouvre, ouvrez cette adresse :\n"+authURL)
	_ = exec.Command("xdg-open", authURL).Start()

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
	token, err := postToken(ctx, url.Values{
		"grant_type":    {"authorization_code"},
		"code":          {res.code},
		"client_id":     {creds.ClientID},
		"client_secret": {creds.ClientSecret},
		"redirect_uri":  {redirect},
		"code_verifier": {verifier},
	})
	if err != nil {
		return err
	}
	if token.RefreshToken == "" {
		return errors.New("Google returned no refresh token")
	}
	granted := " " + token.Scope + " "
	for _, scope := range oauthScopes {
		if !strings.Contains(granted, " "+scope+" ") {
			fmt.Fprintln(log, "Attention : accès non accordé à", scope, "(case décochée sur l'écran Google).")
		}
	}
	creds.RefreshToken = token.RefreshToken
	if err := store.Save(ctx, creds); err != nil {
		return err
	}
	fmt.Fprintln(log, "Autorisation enregistrée dans le trousseau GNOME. Le calendrier se mettra à jour tout seul.")
	return nil
}

type tokenResponse struct {
	AccessToken  string `json:"access_token"`
	RefreshToken string `json:"refresh_token"`
	Scope        string `json:"scope"`
	Error        string `json:"error"`
}

var tokenURL = tokenEndpoint

func postToken(ctx context.Context, form url.Values) (tokenResponse, error) {
	var token tokenResponse
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, tokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return token, err
	}
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	response, err := httpClient.Do(request)
	if err != nil {
		return token, err
	}
	defer response.Body.Close()
	_ = json.NewDecoder(io.LimitReader(response.Body, 1<<20)).Decode(&token)
	// invalid_grant: revoked, expired (Testing consent screen) or password change.
	if token.Error == "invalid_grant" || token.Error == "invalid_client" || token.Error == "unauthorized_client" {
		return token, errNotAuthorized
	}
	if response.StatusCode != http.StatusOK || token.AccessToken == "" {
		return token, fmt.Errorf("token endpoint: HTTP %d %s", response.StatusCode, token.Error)
	}
	return token, nil
}

func accessToken(ctx context.Context, store credentialStore) (string, error) {
	creds, err := store.Load(ctx)
	if err != nil {
		return "", err
	}
	token, err := postToken(ctx, url.Values{
		"grant_type":    {"refresh_token"},
		"refresh_token": {creds.RefreshToken},
		"client_id":     {creds.ClientID},
		"client_secret": {creds.ClientSecret},
	})
	if err != nil {
		return "", err
	}
	return token.AccessToken, nil
}
