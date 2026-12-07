package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const dataVersion = 1

type agendaItem struct {
	Kind      string `json:"kind"` // "event" or "task"
	Title     string `json:"title"`
	Color     string `json:"color"`
	Source    string `json:"source"`
	AllDay    bool   `json:"allDay,omitempty"`
	Start     string `json:"start,omitempty"` // local HH:MM on this day
	End       string `json:"end,omitempty"`
	Continues bool   `json:"continues,omitempty"` // began on an earlier day
	Location  string `json:"location,omitempty"`
	sortKey   string
}

type agendaData struct {
	Version   int                     `json:"version"`
	UpdatedAt int64                   `json:"updatedAt"`
	From      string                  `json:"from"`
	To        string                  `json:"to"`
	Days      map[string][]agendaItem `json:"days"`
	Undated   []agendaItem            `json:"undated"`
}

type report struct {
	State string      `json:"state"` // "ok", "auth" or "error"
	Stale bool        `json:"stale"`
	Error string      `json:"error,omitempty"`
	Data  *agendaData `json:"data"`
}

// Google's fixed event palette, used when an event overrides its calendar color.
var eventColors = map[string]string{
	"1": "#a4bdfc", "2": "#7ae7bf", "3": "#dbadff", "4": "#ff887c", "5": "#fbd75b", "6": "#ffb878",
	"7": "#46d6db", "8": "#e1e1e1", "9": "#5484ed", "10": "#51b749", "11": "#dc2127",
}

const dateLayout = "2006-01-02"

// fetchWindow covers the months the panel is likely to browse.
func fetchWindow(now time.Time) (time.Time, time.Time) {
	from := time.Date(now.Year(), now.Month()-2, 1, 0, 0, 0, 0, now.Location())
	return from, time.Date(now.Year(), now.Month()+7, 1, 0, 0, 0, 0, now.Location())
}

func buildAgenda(now time.Time, from, to time.Time, calendars []calendarEvents, lists []taskListTasks) *agendaData {
	loc := now.Location()
	data := &agendaData{Version: dataVersion, UpdatedAt: now.Unix(), From: from.Format(dateLayout),
		To: to.Format(dateLayout), Days: map[string][]agendaItem{}, Undated: []agendaItem{}}
	add := func(day time.Time, item agendaItem) {
		key := day.Format(dateLayout)
		data.Days[key] = append(data.Days[key], item)
	}
	for _, calendar := range calendars {
		name := calendar.calendar.SummaryOverride
		if name == "" {
			name = calendar.calendar.Summary
		}
		for _, event := range calendar.events {
			if !visibleEvent(event) {
				continue
			}
			item := agendaItem{Kind: "event", Title: strings.TrimSpace(event.Summary), Source: name,
				Location: strings.TrimSpace(event.Location), Color: calendar.calendar.BackgroundColor}
			if item.Title == "" {
				item.Title = "(Sans titre)"
			}
			if color, ok := eventColors[event.ColorID]; ok {
				item.Color = color
			}
			if event.Start.Date != "" {
				start, err1 := time.ParseInLocation(dateLayout, event.Start.Date, loc)
				end, err2 := time.ParseInLocation(dateLayout, event.End.Date, loc)
				if err1 != nil {
					continue
				}
				if err2 != nil || !end.After(start) {
					end = start.AddDate(0, 0, 1)
				}
				item.AllDay, item.sortKey = true, "0"+item.Title
				for day, n := start, 0; day.Before(end) && n < 62; day, n = day.AddDate(0, 0, 1), n+1 {
					add(day, item)
				}
				continue
			}
			start, err1 := time.Parse(time.RFC3339, event.Start.DateTime)
			end, err2 := time.Parse(time.RFC3339, event.End.DateTime)
			if err1 != nil {
				continue
			}
			start = start.In(loc)
			if err2 != nil || end.Before(start) {
				end = start
			}
			end = end.In(loc)
			first := startOfDay(start)
			last := startOfDay(end)
			if end.Equal(last) && end.After(start) {
				last = last.AddDate(0, 0, -1) // ends exactly at midnight
			}
			for day, n := first, 0; !day.After(last) && n < 62; day, n = day.AddDate(0, 0, 1), n+1 {
				part := item
				if day.Equal(first) {
					part.Start = start.Format("15:04")
				} else {
					part.Continues = true
				}
				if day.Equal(last) {
					part.End = end.Format("15:04")
				}
				part.sortKey = "1" + part.Start + part.Title
				if part.Continues {
					part.sortKey = "1\x00" + part.Title // before every HH:MM start
				}
				add(day, part)
			}
		}
	}
	for _, list := range lists {
		for _, task := range list.tasks {
			title := strings.TrimSpace(task.Title)
			if title == "" || task.Status == "completed" || task.Hidden {
				continue
			}
			item := agendaItem{Kind: "task", Title: title, Source: list.list.Title, sortKey: "2" + title}
			// The Tasks API only exposes a due date; the time of day is discarded.
			if len(task.Due) >= 10 {
				if day, err := time.ParseInLocation(dateLayout, task.Due[:10], loc); err == nil {
					add(day, item)
					continue
				}
			}
			data.Undated = append(data.Undated, item)
		}
	}
	for key := range data.Days {
		items := data.Days[key]
		sort.SliceStable(items, func(i, j int) bool { return items[i].sortKey < items[j].sortKey })
	}
	sort.SliceStable(data.Undated, func(i, j int) bool { return data.Undated[i].Title < data.Undated[j].Title })
	return data
}

func visibleEvent(event eventRaw) bool {
	if event.Status == "cancelled" || event.EventType == "workingLocation" {
		return false
	}
	for _, attendee := range event.Attendees {
		if attendee.Self && attendee.ResponseStatus == "declined" {
			return false
		}
	}
	return true
}

func startOfDay(t time.Time) time.Time {
	return time.Date(t.Year(), t.Month(), t.Day(), 0, 0, 0, 0, t.Location())
}

func cachePath() string {
	base := os.Getenv("XDG_CACHE_HOME")
	if base == "" {
		home, _ := os.UserHomeDir()
		base = filepath.Join(home, ".cache")
	}
	return filepath.Join(base, "quickshell-agenda", "agenda.json")
}

func loadCache(path string) *agendaData {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var data agendaData
	if json.Unmarshal(raw, &data) != nil || data.Version != dataVersion || data.Days == nil {
		return nil
	}
	return &data
}

func saveCache(path string, data *agendaData) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	raw, err := json.Marshal(data)
	if err != nil {
		return err
	}
	temporary, err := os.CreateTemp(filepath.Dir(path), ".agenda-*.json")
	if err != nil {
		return err
	}
	defer os.Remove(temporary.Name())
	if _, err := temporary.Write(raw); err != nil {
		temporary.Close()
		return err
	}
	if err := temporary.Close(); err != nil {
		return err
	}
	return os.Rename(temporary.Name(), path)
}

func refresh(ctx context.Context, source agendaSource, cache string, now time.Time) report {
	from, to := fetchWindow(now)
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	calendars, lists, err := source.Fetch(ctx, from, to)
	if err == nil {
		data := buildAgenda(now, from, to, calendars, lists)
		_ = saveCache(cache, data)
		return report{State: "ok", Data: data}
	}
	cached := loadCache(cache)
	if errors.Is(err, errNotAuthorized) {
		return report{State: "auth", Stale: cached != nil, Error: "Agenda Google non connecté", Data: cached}
	}
	message := "Agenda hors ligne"
	var api *apiError
	if errors.As(err, &api) && api.status == 403 {
		message = "Accès Google refusé (API activée ?)"
	}
	return report{State: "error", Stale: true, Error: message, Data: cached}
}
