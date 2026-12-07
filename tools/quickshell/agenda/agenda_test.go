package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

var paris = func() *time.Location {
	loc, err := time.LoadLocation("Europe/Paris")
	if err != nil {
		return time.FixedZone("CET", 3600)
	}
	return loc
}()

func titles(items []agendaItem) []string {
	var out []string
	for _, item := range items {
		out = append(out, item.Title)
	}
	return out
}

func TestBuildAgenda(t *testing.T) {
	now := time.Date(2026, 12, 5, 9, 0, 0, 0, paris)
	from, to := fetchWindow(now)
	if from.Format(dateLayout) != "2026-10-01" || to.Format(dateLayout) != "2027-07-01" {
		t.Fatalf("window %s → %s", from, to)
	}
	calendars := []calendarEvents{{
		calendar: calendarEntry{Summary: "Perso", SummaryOverride: "Moi", BackgroundColor: "#9fe1e7"},
		events: []eventRaw{
			{Summary: "Vacances", Start: eventTime{Date: "2026-12-05"}, End: eventTime{Date: "2026-12-07"}},
			{Summary: "Dentiste", ColorID: "11", Location: " Lyon ",
				Start: eventTime{DateTime: "2026-12-05T14:30:00+01:00"}, End: eventTime{DateTime: "2026-12-05T15:00:00+01:00"}},
			{Summary: "Café", Start: eventTime{DateTime: "2026-12-05T08:00:00Z"}, End: eventTime{DateTime: "2026-12-05T09:00:00Z"}},
			{Summary: "Soirée", Start: eventTime{DateTime: "2026-12-05T22:00:00+01:00"}, End: eventTime{DateTime: "2026-12-06T02:00:00+01:00"}},
			{Summary: "Jusqu'à minuit", Start: eventTime{DateTime: "2026-12-06T20:00:00+01:00"}, End: eventTime{DateTime: "2026-12-07T00:00:00+01:00"}},
			{Summary: "Annulé", Status: "cancelled", Start: eventTime{Date: "2026-12-05"}},
			{Summary: "Bureau", EventType: "workingLocation", Start: eventTime{Date: "2026-12-05"}},
			{Summary: "Refusé", Start: eventTime{DateTime: "2026-12-05T10:00:00+01:00"}, End: eventTime{DateTime: "2026-12-05T11:00:00+01:00"},
				Attendees: []struct {
					Self           bool   `json:"self"`
					ResponseStatus string `json:"responseStatus"`
				}{{Self: true, ResponseStatus: "declined"}}},
		},
	}}
	lists := []taskListTasks{{list: taskListRaw{Title: "Courses"}, tasks: []taskRaw{
		{Title: "Pain", Due: "2026-12-05T00:00:00.000Z"},
		{Title: "Vieux", Due: "2025-01-02T00:00:00.000Z"},
		{Title: "Fait", Status: "completed", Due: "2026-12-05T00:00:00.000Z"},
		{Title: "  "},
		{Title: "Un jour"},
	}}}
	data := buildAgenda(now, from, to, calendars, lists)

	day := data.Days["2026-12-05"]
	want := []string{"Vacances", "Café", "Dentiste", "Soirée", "Pain"}
	if strings.Join(titles(day), ",") != strings.Join(want, ",") {
		t.Fatalf("2026-12-05 = %v, want %v", titles(day), want)
	}
	if !day[0].AllDay || day[0].Source != "Moi" || day[0].Color != "#9fe1e7" {
		t.Errorf("all-day item %+v", day[0])
	}
	if day[1].Start != "09:00" || day[1].End != "10:00" {
		t.Errorf("UTC event not converted to local time: %+v", day[1])
	}
	if day[2].Color != "#dc2127" || day[2].Location != "Lyon" {
		t.Errorf("event color/location %+v", day[2])
	}
	if day[3].Start != "22:00" || day[3].End != "" || day[3].Continues {
		t.Errorf("overnight first day %+v", day[3])
	}
	if day[4].Kind != "task" || day[4].Source != "Courses" {
		t.Errorf("task %+v", day[4])
	}

	next := data.Days["2026-12-06"]
	if strings.Join(titles(next), ",") != "Vacances,Soirée,Jusqu'à minuit" {
		t.Fatalf("2026-12-06 = %v", titles(next))
	}
	if !next[1].Continues || next[1].End != "02:00" || next[1].Start != "" {
		t.Errorf("overnight second day %+v", next[1])
	}
	if _, ok := data.Days["2026-12-07"]; ok {
		t.Errorf("exclusive all-day end or midnight end leaked into 2026-12-07: %v", titles(data.Days["2026-12-07"]))
	}
	if titles(data.Days["2025-01-02"])[0] != "Vieux" {
		t.Error("overdue task outside the event window must be kept")
	}
	if len(data.Undated) != 1 || data.Undated[0].Title != "Un jour" {
		t.Errorf("undated %+v", data.Undated)
	}
}

type fakeSource struct {
	calendars []calendarEvents
	err       error
}

func (f fakeSource) Fetch(context.Context, time.Time, time.Time) ([]calendarEvents, []taskListTasks, error) {
	return f.calendars, nil, f.err
}

func TestRefreshCacheAndErrors(t *testing.T) {
	cache := filepath.Join(t.TempDir(), "agenda", "agenda.json")
	now := time.Date(2026, 12, 5, 9, 0, 0, 0, paris)
	ok := refresh(context.Background(), fakeSource{calendars: []calendarEvents{{events: []eventRaw{
		{Summary: "A", Start: eventTime{Date: "2026-12-05"}, End: eventTime{Date: "2026-12-06"}}}}}}, cache, now)
	if ok.State != "ok" || ok.Stale || len(ok.Data.Days["2026-12-05"]) != 1 {
		t.Fatalf("ok report %+v", ok)
	}
	if info, err := os.Stat(cache); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("cache not private: %v %v", info, err)
	}
	offline := refresh(context.Background(), fakeSource{err: errors.New("dial tcp: no route")}, cache, now)
	if offline.State != "error" || !offline.Stale || offline.Data == nil || offline.Data.Days["2026-12-05"][0].Title != "A" {
		t.Fatalf("offline report %+v", offline)
	}
	auth := refresh(context.Background(), fakeSource{err: errors.Join(errors.New("x"), errNotAuthorized)}, cache, now)
	if auth.State != "auth" || auth.Error == "" {
		t.Fatalf("auth report %+v", auth)
	}
	raw, _ := json.Marshal(ok)
	if strings.Contains(string(raw), "sortKey") {
		t.Error("internal sort key leaked into JSON")
	}
}

type memoryStore struct{ creds credentials }

func (m *memoryStore) Load(context.Context) (credentials, error) {
	if m.creds.RefreshToken == "" {
		return m.creds, errNotAuthorized
	}
	return m.creds, nil
}
func (m *memoryStore) Save(_ context.Context, c credentials) error { m.creds = c; return nil }
func (m *memoryStore) Clear(context.Context) error                 { m.creds = credentials{}; return nil }

func TestGoogleFetch(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/token" {
			r.ParseForm()
			if r.Form.Get("refresh_token") == "revoked" {
				w.WriteHeader(400)
				w.Write([]byte(`{"error":"invalid_grant"}`))
				return
			}
			w.Write([]byte(`{"access_token":"access"}`))
			return
		}
		if r.Header.Get("Authorization") != "Bearer access" {
			w.WriteHeader(401)
			return
		}
		switch {
		case r.URL.Path == "/calendar/users/me/calendarList":
			w.Write([]byte(`{"items":[{"id":"me@x","summary":"Moi","primary":true,"selected":true},
				{"id":"hidden","summary":"Caché"},{"id":"fam/ily","summary":"Famille","selected":true}]}`))
		case strings.HasPrefix(r.URL.Path, "/calendar/calendars/"):
			if r.URL.Query().Get("singleEvents") != "true" {
				t.Error("recurring events must be expanded")
			}
			if strings.Contains(r.URL.Path, "hidden") {
				t.Error("unselected calendar fetched")
			}
			if r.URL.Query().Get("pageToken") == "" && strings.Contains(r.URL.RawPath+r.URL.Path, "fam") {
				w.Write([]byte(`{"items":[{"summary":"p1","start":{"date":"2026-12-05"}}],"nextPageToken":"n"}`))
				return
			}
			w.Write([]byte(`{"items":[{"summary":"p2","start":{"date":"2026-12-05"}}]}`))
		case r.URL.Path == "/tasks/users/@me/lists":
			w.Write([]byte(`{"items":[{"id":"l1","title":"Liste"}]}`))
		case r.URL.Path == "/tasks/lists/l1/tasks":
			if r.URL.Query().Get("showCompleted") != "false" {
				t.Error("completed tasks requested")
			}
			w.Write([]byte(`{"items":[{"title":"T","due":"2026-12-05T00:00:00.000Z"}]}`))
		default:
			t.Errorf("unexpected %s", r.URL)
			w.WriteHeader(404)
		}
	}))
	defer server.Close()
	oldToken, oldCalendar, oldTasks := tokenURL, calendarBase, tasksBase
	tokenURL, calendarBase, tasksBase = server.URL+"/token", server.URL+"/calendar", server.URL+"/tasks"
	defer func() { tokenURL, calendarBase, tasksBase = oldToken, oldCalendar, oldTasks }()

	store := &memoryStore{credentials{ClientID: "c", RefreshToken: "r"}}
	now := time.Date(2026, 12, 5, 9, 0, 0, 0, paris)
	got := refresh(context.Background(), newGoogleAPI(store), filepath.Join(t.TempDir(), "a.json"), now)
	if got.State != "ok" {
		t.Fatalf("report %+v", got)
	}
	if strings.Join(titles(got.Data.Days["2026-12-05"]), ",") != "p1,p2,p2,T" {
		t.Fatalf("day = %v", titles(got.Data.Days["2026-12-05"]))
	}

	store.creds.RefreshToken = "revoked"
	if got := refresh(context.Background(), newGoogleAPI(store), filepath.Join(t.TempDir(), "a.json"), now); got.State != "auth" {
		t.Fatalf("revoked token report %+v", got)
	}
	store.creds = credentials{}
	if got := refresh(context.Background(), newGoogleAPI(store), filepath.Join(t.TempDir(), "a.json"), now); got.State != "auth" {
		t.Fatalf("logged out report %+v", got)
	}
}

func TestReadClientFile(t *testing.T) {
	dir := t.TempDir()
	desktop := filepath.Join(dir, "desktop.json")
	os.WriteFile(desktop, []byte(`{"installed":{"client_id":"id","client_secret":"s"}}`), 0o600)
	if creds, err := readClientFile(desktop); err != nil || creds.ClientID != "id" || creds.ClientSecret != "s" {
		t.Fatalf("%+v %v", creds, err)
	}
	web := filepath.Join(dir, "web.json")
	os.WriteFile(web, []byte(`{"web":{"client_id":"id"}}`), 0o600)
	if _, err := readClientFile(web); err == nil {
		t.Fatal("a Web client must be rejected")
	}
	if _, err := readClientFile(""); err == nil {
		t.Fatal("missing --client must fail")
	}
}
