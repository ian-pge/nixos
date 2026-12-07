package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

var httpClient = &http.Client{Timeout: 20 * time.Second}

var (
	calendarBase = "https://www.googleapis.com/calendar/v3"
	tasksBase    = "https://tasks.googleapis.com/tasks/v1"
)

type calendarEntry struct {
	ID              string `json:"id"`
	Summary         string `json:"summary"`
	SummaryOverride string `json:"summaryOverride"`
	BackgroundColor string `json:"backgroundColor"`
	Selected        bool   `json:"selected"`
	Primary         bool   `json:"primary"`
}

type eventTime struct {
	Date     string `json:"date"`
	DateTime string `json:"dateTime"`
}

type eventRaw struct {
	ID        string    `json:"id"`
	Status    string    `json:"status"`
	Summary   string    `json:"summary"`
	Location  string    `json:"location"`
	ColorID   string    `json:"colorId"`
	EventType string    `json:"eventType"`
	Start     eventTime `json:"start"`
	End       eventTime `json:"end"`
	Attendees []struct {
		Self           bool   `json:"self"`
		ResponseStatus string `json:"responseStatus"`
	} `json:"attendees"`
}

type taskListRaw struct {
	ID    string `json:"id"`
	Title string `json:"title"`
}

type taskRaw struct {
	ID     string `json:"id"`
	Title  string `json:"title"`
	Status string `json:"status"`
	Due    string `json:"due"`
	Hidden bool   `json:"hidden"`
}

type calendarEvents struct {
	calendar calendarEntry
	events   []eventRaw
}

type taskListTasks struct {
	list  taskListRaw
	tasks []taskRaw
}

type agendaSource interface {
	Fetch(ctx context.Context, from, to time.Time) ([]calendarEvents, []taskListTasks, error)
}

type googleAPI struct {
	store credentialStore
	token string
}

func newGoogleAPI(store credentialStore) *googleAPI { return &googleAPI{store: store} }

type apiError struct {
	status int
	body   string
}

func (e *apiError) Error() string { return fmt.Sprintf("HTTP %d %s", e.status, e.body) }

func (g *googleAPI) get(ctx context.Context, rawURL string, query url.Values, out any) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL+"?"+query.Encode(), nil)
	if err != nil {
		return err
	}
	request.Header.Set("Authorization", "Bearer "+g.token)
	response, err := httpClient.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	body := io.LimitReader(response.Body, 32<<20)
	if response.StatusCode == http.StatusUnauthorized {
		return errNotAuthorized
	}
	if response.StatusCode != http.StatusOK {
		text, _ := io.ReadAll(io.LimitReader(body, 512))
		return &apiError{response.StatusCode, strings.TrimSpace(string(text))}
	}
	return json.NewDecoder(body).Decode(out)
}

// pages follows nextPageToken; Google caps every list endpoint.
func pages[T any](ctx context.Context, g *googleAPI, rawURL string, query url.Values) ([]T, error) {
	var all []T
	for page := 0; page < 50; page++ {
		var response struct {
			Items         []T    `json:"items"`
			NextPageToken string `json:"nextPageToken"`
		}
		if err := g.get(ctx, rawURL, query, &response); err != nil {
			return nil, err
		}
		all = append(all, response.Items...)
		if response.NextPageToken == "" {
			return all, nil
		}
		query.Set("pageToken", response.NextPageToken)
	}
	return all, nil
}

func (g *googleAPI) Fetch(ctx context.Context, from, to time.Time) ([]calendarEvents, []taskListTasks, error) {
	token, err := accessToken(ctx, g.store)
	if err != nil {
		return nil, nil, err
	}
	g.token = token

	calendars, err := pages[calendarEntry](ctx, g, calendarBase+"/users/me/calendarList",
		url.Values{"maxResults": {"250"}, "showHidden": {"false"}})
	if err != nil {
		return nil, nil, fmt.Errorf("calendar list: %w", err)
	}
	var selected []calendarEntry
	for _, calendar := range calendars {
		// Only calendars ticked in Google Calendar, like its own grid.
		if calendar.Selected || calendar.Primary {
			selected = append(selected, calendar)
		}
	}
	lists, err := pages[taskListRaw](ctx, g, tasksBase+"/users/@me/lists", url.Values{"maxResults": {"100"}})
	if err != nil {
		return nil, nil, fmt.Errorf("task lists: %w", err)
	}

	events := make([]calendarEvents, len(selected))
	tasks := make([]taskListTasks, len(lists))
	errs := make([]error, len(selected)+len(lists))
	var wait sync.WaitGroup
	limit := make(chan struct{}, 4)
	for i, calendar := range selected {
		wait.Add(1)
		go func() {
			defer wait.Done()
			limit <- struct{}{}
			defer func() { <-limit }()
			items, err := pages[eventRaw](ctx, g, calendarBase+"/calendars/"+url.PathEscape(calendar.ID)+"/events", url.Values{
				"singleEvents": {"true"}, "orderBy": {"startTime"}, "maxResults": {"2500"},
				"timeMin": {from.Format(time.RFC3339)}, "timeMax": {to.Format(time.RFC3339)},
			})
			events[i], errs[i] = calendarEvents{calendar, items}, err
		}()
	}
	for i, list := range lists {
		wait.Add(1)
		go func() {
			defer wait.Done()
			limit <- struct{}{}
			defer func() { <-limit }()
			items, err := pages[taskRaw](ctx, g, tasksBase+"/lists/"+url.PathEscape(list.ID)+"/tasks", url.Values{
				"showCompleted": {"false"}, "showHidden": {"false"}, "showDeleted": {"false"}, "maxResults": {"100"},
			})
			tasks[i], errs[len(selected)+i] = taskListTasks{list, items}, err
		}()
	}
	wait.Wait()
	if err := errors.Join(errs...); err != nil {
		return nil, nil, err
	}
	return events, tasks, nil
}
