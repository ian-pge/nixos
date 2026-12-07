package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"sort"
	"strings"
	"time"
)

func calendarToolDefinitions() []object {
	ro := object{"readOnlyHint": true, "destructiveHint": false, "openWorldHint": false}
	rw := object{"readOnlyHint": false, "destructiveHint": false, "openWorldHint": false}
	dest := object{"readOnlyHint": false, "destructiveHint": true, "openWorldHint": false}

	return []object{
		{
			"name":        "list_calendars",
			"description": "List all Google Calendars the user owns or subscribes to (including shared calendars) with their IDs, names, access roles, and time zones.",
			"annotations": ro,
			"inputSchema": object{
				"type": "object",
				"properties": object{
					"pageSize":  object{"type": "integer", "description": "Max calendars per page (default 100)."},
					"pageToken": object{"type": "string", "description": "Pagination token."},
				},
			},
		},
		{
			"name":        "list_events",
			"description": "List events on a Google Calendar (default: primary). Expands recurring events and orders by start time. Accepts ISO 8601 timestamps with or without timezone offset.",
			"annotations": ro,
			"inputSchema": object{
				"type": "object",
				"properties": object{
					"calendarId": object{"type": "string", "description": "Calendar ID (email address from list_calendars, or 'primary')."},
					"startTime":  object{"type": "string", "description": "Lower bound ISO 8601 timestamp (default: now if omitted and no query)."},
					"endTime":    object{"type": "string", "description": "Optional upper bound ISO 8601 timestamp."},
					"query":      object{"type": "string", "description": "Optional free-text filter matching summary, description, location, or attendees."},
					"eventTypes": object{"type": "array", "items": object{"type": "string", "enum": []string{"default", "outOfOffice", "focusTime", "workingLocation", "birthday", "fromGmail"}}, "description": "Optional filter by event types."},
					"timeZone":   object{"type": "string", "description": "Optional IANA time zone (e.g. 'Europe/Paris')."},
					"pageSize":   object{"type": "integer", "description": "Max events to return (1-250, default 25)."},
					"pageToken":  object{"type": "string", "description": "Pagination token."},
				},
			},
		},
		{
			"name":        "search_events",
			"description": "Search events on a Google Calendar (default: primary) by keyword.",
			"annotations": ro,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"query"},
				"properties": object{
					"query":      object{"type": "string", "description": "Search query string."},
					"calendarId": object{"type": "string", "description": "Calendar ID (default: 'primary')."},
					"startTime":  object{"type": "string", "description": "Optional lower bound ISO 8601 timestamp."},
					"endTime":    object{"type": "string", "description": "Optional upper bound ISO 8601 timestamp."},
					"pageSize":   object{"type": "integer", "description": "Max events to return (default 20)."},
					"pageToken":  object{"type": "string", "description": "Pagination token."},
				},
			},
		},
		{
			"name":        "get_event",
			"description": "Fetch details for a single Google Calendar event by eventId.",
			"annotations": ro,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"eventId"},
				"properties": object{
					"eventId":    object{"type": "string", "description": "Event ID."},
					"calendarId": object{"type": "string", "description": "Calendar ID (default: 'primary')."},
				},
			},
		},
		{
			"name":        "create_event",
			"description": "Create a new Google Calendar event (supports Google Meet links, recurrence, reminders, availability, visibility, colors, and event types). For all-day events, set allDay=true with YYYY-MM-DD startTime and exclusive endTime (day after last day).",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"summary", "startTime", "endTime"},
				"properties": object{
					"calendarId":          object{"type": "string", "description": "Calendar ID (default: 'primary')."},
					"summary":             object{"type": "string", "description": "Event title."},
					"description":         object{"type": "string", "description": "Event description."},
					"location":            object{"type": "string", "description": "Event location."},
					"startTime":           object{"type": "string", "description": "Start ISO 8601 date or timestamp."},
					"endTime":             object{"type": "string", "description": "End ISO 8601 date or timestamp."},
					"allDay":              object{"type": "boolean", "description": "True for all-day events."},
					"timeZone":            object{"type": "string", "description": "Optional IANA time zone."},
					"attendees":           object{"type": "array", "items": object{"type": "string"}, "description": "Optional attendee email addresses."},
					"addGoogleMeetUrl":    object{"type": "boolean", "description": "Generate and attach a Google Meet video link."},
					"eventType":           object{"type": "string", "enum": []string{"default", "outOfOffice", "focusTime", "workingLocation"}, "description": "Calendar event type."},
					"availability":        object{"type": "string", "enum": []string{"busy", "free"}, "description": "Whether the event blocks time ('busy') or leaves it free ('free')."},
					"visibility":          object{"type": "string", "enum": []string{"default", "public", "private"}, "description": "Event visibility."},
					"colorId":             object{"type": "string", "description": "Optional Google Calendar color ID ('1'..'11')."},
					"recurrence":          object{"type": "array", "items": object{"type": "string"}, "description": "Optional RFC 5545 recurrence rules (e.g. ['RRULE:FREQ=WEEKLY;BYDAY=MO,WE'])."},
					"useDefaultReminders": object{"type": "boolean", "description": "Use the calendar's default reminders (set false with reminders=[] to disable reminders)."},
					"reminders": object{
						"type":        "array",
						"description": "Custom reminder overrides (replaces default reminders).",
						"items": object{
							"type": "object",
							"properties": object{
								"method":  object{"type": "string", "enum": []string{"popup", "email"}},
								"minutes": object{"type": "integer"},
							},
						},
					},
					"notificationLevel": object{"type": "string", "enum": []string{"all", "externalOnly", "none"}, "description": "Attendee email notifications to send (default: 'all')."},
				},
			},
		},
		{
			"name":        "update_event",
			"description": "Update fields on an existing Google Calendar event (supports adding/removing attendees, Google Meet links, reminders, recurrence, colors, availability, and visibility).",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"eventId"},
				"properties": object{
					"eventId":               object{"type": "string", "description": "Event ID."},
					"calendarId":            object{"type": "string", "description": "Calendar ID (default: 'primary')."},
					"summary":               object{"type": "string", "description": "New event title."},
					"description":           object{"type": "string", "description": "New description."},
					"location":              object{"type": "string", "description": "New location."},
					"startTime":             object{"type": "string", "description": "New start ISO 8601 date or timestamp."},
					"endTime":               object{"type": "string", "description": "New end ISO 8601 date or timestamp."},
					"allDay":                object{"type": "boolean", "description": "True for all-day events."},
					"timeZone":              object{"type": "string", "description": "Optional IANA time zone."},
					"attendees":             object{"type": "array", "items": object{"type": "string"}, "description": "Full replacement attendee email addresses."},
					"addedAttendees":        object{"type": "array", "items": object{"type": "string"}, "description": "Attendee email addresses to add without removing existing guests."},
					"removedAttendeeEmails": object{"type": "array", "items": object{"type": "string"}, "description": "Attendee email addresses to remove."},
					"addGoogleMeetUrl":      object{"type": "boolean", "description": "Generate and attach a Google Meet video link."},
					"availability":          object{"type": "string", "enum": []string{"busy", "free"}},
					"visibility":            object{"type": "string", "enum": []string{"default", "public", "private"}},
					"colorId":               object{"type": "string", "description": "New color ID ('1'..'11')."},
					"recurrence":            object{"type": "array", "items": object{"type": "string"}, "description": "Replacement RFC 5545 recurrence rules."},
					"useDefaultReminders":   object{"type": "boolean"},
					"reminders": object{
						"type": "array",
						"items": object{
							"type": "object",
							"properties": object{
								"method":  object{"type": "string", "enum": []string{"popup", "email"}},
								"minutes": object{"type": "integer"},
							},
						},
					},
					"notificationLevel": object{"type": "string", "enum": []string{"all", "externalOnly", "none"}},
				},
			},
		},
		{
			"name":        "delete_event",
			"description": "Delete a Google Calendar event.",
			"annotations": dest,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"eventId"},
				"properties": object{
					"eventId":           object{"type": "string", "description": "Event ID."},
					"calendarId":        object{"type": "string", "description": "Calendar ID (default: 'primary')."},
					"notificationLevel": object{"type": "string", "enum": []string{"all", "externalOnly", "none"}},
				},
			},
		},
		{
			"name":        "respond_to_event",
			"description": "Accept, decline, or tentatively accept a Google Calendar invitation.",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"eventId", "responseStatus"},
				"properties": object{
					"eventId":           object{"type": "string", "description": "Event ID."},
					"calendarId":        object{"type": "string", "description": "Calendar ID (default: 'primary')."},
					"responseStatus":    object{"type": "string", "enum": []string{"accepted", "declined", "tentative"}, "description": "RSVP status."},
					"comment":           object{"type": "string", "description": "Optional RSVP comment."},
					"notificationLevel": object{"type": "string", "enum": []string{"all", "externalOnly", "none"}},
				},
			},
		},
		{
			"name":        "suggest_time",
			"description": "Find free meeting time slots across one or more calendars/attendees using Google Calendar FreeBusy.",
			"annotations": ro,
			"inputSchema": object{
				"type": "object",
				"properties": object{
					"attendees":         object{"type": "array", "items": object{"type": "string"}, "description": "Calendar IDs or attendee emails to check (default: ['primary'])."},
					"durationMinutes":   object{"type": "integer", "description": "Required slot length in minutes (default 30)."},
					"startTime":         object{"type": "string", "description": "Window start ISO 8601 timestamp (default: now)."},
					"endTime":           object{"type": "string", "description": "Window end ISO 8601 timestamp (default: startTime + 7 days)."},
					"timeZone":          object{"type": "string", "description": "Optional IANA time zone (e.g. 'Europe/Paris')."},
					"workingHoursStart": object{"type": "integer", "description": "Start of day hour 0-23 (default 9)."},
					"workingHoursEnd":   object{"type": "integer", "description": "End of day hour 1-24 (default 18)."},
					"includeWeekends":   object{"type": "boolean", "description": "Include Saturday and Sunday (default false)."},
					"maxSuggestions":    object{"type": "integer", "description": "Maximum free slots to return (default 5)."},
				},
			},
		},
	}
}

func (s *workspaceMCPServer) callCalendarTool(ctx context.Context, name string, args map[string]any) (any, error) {
	switch name {
	case "list_calendars":
		return s.toolListCalendars(ctx, args)
	case "list_events":
		return s.toolListEvents(ctx, args, false)
	case "search_events":
		return s.toolListEvents(ctx, args, true)
	case "get_event":
		return s.toolGetEvent(ctx, args)
	case "create_event":
		return s.toolCreateEvent(ctx, args)
	case "update_event":
		return s.toolUpdateEvent(ctx, args)
	case "delete_event":
		return s.toolDeleteEvent(ctx, args)
	case "respond_to_event":
		return s.toolRespondToEvent(ctx, args)
	case "suggest_time":
		return s.toolSuggestTime(ctx, args)
	default:
		return nil, fmt.Errorf("unknown calendar tool: %s", name)
	}
}

func calendarIDArg(args map[string]any) string {
	if id := argString(args, "calendarId"); id != "" {
		return id
	}
	return "primary"
}

func sendUpdatesParam(args map[string]any) string {
	switch strings.ToLower(argString(args, "notificationLevel", "sendUpdates")) {
	case "all":
		return "all"
	case "externalonly", "external_only":
		return "externalOnly"
	case "none":
		return "none"
	default:
		return ""
	}
}

type calendarRawEvent struct {
	ID             string   `json:"id"`
	Status         string   `json:"status"`
	EventType      string   `json:"eventType"`
	Summary        string   `json:"summary"`
	Description    string   `json:"description"`
	Location       string   `json:"location"`
	HTMLLink       string   `json:"htmlLink"`
	HangoutLink    string   `json:"hangoutLink"`
	Transparency   string   `json:"transparency"`
	Visibility     string   `json:"visibility"`
	ColorID        string   `json:"colorId"`
	Recurrence     []string `json:"recurrence"`
	ConferenceData *struct {
		EntryPoints []struct {
			EntryPointType string `json:"entryPointType"`
			URI            string `json:"uri"`
		} `json:"entryPoints"`
	} `json:"conferenceData"`
	Reminders *struct {
		UseDefault bool `json:"useDefault"`
		Overrides  []struct {
			Method  string `json:"method"`
			Minutes int    `json:"minutes"`
		} `json:"overrides"`
	} `json:"reminders"`
	Attachments []struct {
		Title    string `json:"title"`
		FileURL  string `json:"fileUrl"`
		MimeType string `json:"mimeType"`
	} `json:"attachments"`
	Start struct {
		Date     string `json:"date"`
		DateTime string `json:"dateTime"`
		TimeZone string `json:"timeZone"`
	} `json:"start"`
	End struct {
		Date     string `json:"date"`
		DateTime string `json:"dateTime"`
		TimeZone string `json:"timeZone"`
	} `json:"end"`
	Organizer struct {
		Email       string `json:"email"`
		DisplayName string `json:"displayName"`
	} `json:"organizer"`
	Attendees []struct {
		Email          string `json:"email"`
		DisplayName    string `json:"displayName"`
		ResponseStatus string `json:"responseStatus"`
		Self           bool   `json:"self"`
		Comment        string `json:"comment"`
	} `json:"attendees"`
}

func formatCalendarEvent(ev calendarRawEvent) object {
	start := ev.Start.DateTime
	allDay := false
	if start == "" && ev.Start.Date != "" {
		start = ev.Start.Date
		allDay = true
	}
	end := ev.End.DateTime
	if end == "" {
		end = ev.End.Date
	}
	out := object{
		"id":      ev.ID,
		"summary": ev.Summary,
		"start":   start,
		"end":     end,
		"allDay":  allDay,
	}
	if ev.Status != "" && ev.Status != "confirmed" {
		out["status"] = ev.Status
	}
	if ev.EventType != "" && ev.EventType != "default" {
		out["eventType"] = ev.EventType
	}
	if ev.Location != "" {
		out["location"] = ev.Location
	}
	if ev.Description != "" {
		out["description"] = ev.Description
	}
	if ev.HTMLLink != "" {
		out["htmlLink"] = ev.HTMLLink
	}
	meetURL := ev.HangoutLink
	if meetURL == "" && ev.ConferenceData != nil {
		for _, ep := range ev.ConferenceData.EntryPoints {
			if ep.EntryPointType == "video" && ep.URI != "" {
				meetURL = ep.URI
				break
			}
		}
	}
	if meetURL != "" {
		out["meetUrl"] = meetURL
	}
	if ev.Transparency == "transparent" {
		out["availability"] = "free"
	}
	if ev.Visibility != "" && ev.Visibility != "default" {
		out["visibility"] = ev.Visibility
	}
	if ev.ColorID != "" {
		out["colorId"] = ev.ColorID
	}
	if len(ev.Recurrence) > 0 {
		out["recurrence"] = ev.Recurrence
	}
	if ev.Reminders != nil && !ev.Reminders.UseDefault {
		rems := make([]object, 0, len(ev.Reminders.Overrides))
		for _, r := range ev.Reminders.Overrides {
			rems = append(rems, object{"method": r.Method, "minutes": r.Minutes})
		}
		out["reminders"] = rems
	}
	if len(ev.Attachments) > 0 {
		atts := make([]object, 0, len(ev.Attachments))
		for _, a := range ev.Attachments {
			atts = append(atts, object{"title": a.Title, "fileUrl": a.FileURL, "mimeType": a.MimeType})
		}
		out["attachments"] = atts
	}
	if ev.Organizer.Email != "" {
		out["organizer"] = ev.Organizer.Email
	}
	if len(ev.Attendees) > 0 {
		att := make([]object, 0, len(ev.Attendees))
		for _, a := range ev.Attendees {
			item := object{"email": a.Email, "status": a.ResponseStatus}
			if a.DisplayName != "" {
				item["name"] = a.DisplayName
			}
			if a.Self {
				item["self"] = true
			}
			att = append(att, item)
		}
		out["attendees"] = att
	}
	return out
}

func (s *workspaceMCPServer) toolListCalendars(ctx context.Context, args map[string]any) (any, error) {
	pageSize := argInt(args, 100, "pageSize", "maxResults")
	if pageSize < 1 {
		pageSize = 1
	}
	if pageSize > 250 {
		pageSize = 250
	}
	q := url.Values{"maxResults": {fmt.Sprintf("%d", pageSize)}}
	if tok := argString(args, "pageToken"); tok != "" {
		q.Set("pageToken", tok)
	}
	var resp struct {
		Items []struct {
			ID              string `json:"id"`
			Summary         string `json:"summary"`
			SummaryOverride string `json:"summaryOverride"`
			Description     string `json:"description"`
			Primary         bool   `json:"primary"`
			AccessRole      string `json:"accessRole"`
			TimeZone        string `json:"timeZone"`
			Selected        bool   `json:"selected"`
		} `json:"items"`
		NextPageToken string `json:"nextPageToken"`
	}
	if err := s.apiDo(ctx, http.MethodGet, "/users/me/calendarList", q, nil, &resp); err != nil {
		return nil, err
	}
	cals := make([]object, 0, len(resp.Items))
	for _, c := range resp.Items {
		name := c.SummaryOverride
		if name == "" {
			name = c.Summary
		}
		item := object{
			"id":         c.ID,
			"summary":    name,
			"primary":    c.Primary,
			"accessRole": c.AccessRole,
			"timeZone":   c.TimeZone,
		}
		if c.Description != "" {
			item["description"] = c.Description
		}
		cals = append(cals, item)
	}
	out := object{"calendars": cals}
	if resp.NextPageToken != "" {
		out["nextPageToken"] = resp.NextPageToken
	}
	return out, nil
}

func (s *workspaceMCPServer) toolListEvents(ctx context.Context, args map[string]any, requireQuery bool) (any, error) {
	calID := calendarIDArg(args)
	queryStr := argString(args, "query", "fullText", "q")
	if requireQuery && queryStr == "" {
		return nil, errors.New("missing required parameter: query")
	}
	tz := argString(args, "timeZone")
	pageSize := argInt(args, 25, "pageSize", "maxResults")
	if pageSize < 1 {
		pageSize = 1
	}
	if pageSize > 250 {
		pageSize = 250
	}

	q := url.Values{
		"singleEvents": {"true"},
		"orderBy":      {"startTime"},
		"maxResults":   {fmt.Sprintf("%d", pageSize)},
	}
	if queryStr != "" {
		q.Set("q", queryStr)
	}
	for _, et := range argStringSlice(args, "eventTypes", "eventType") {
		q.Add("eventTypes", et)
	}
	if tz != "" {
		q.Set("timeZone", tz)
	}
	if tok := argString(args, "pageToken"); tok != "" {
		q.Set("pageToken", tok)
	}

	startRaw := argString(args, "startTime", "timeMin")
	endRaw := argString(args, "endTime", "timeMax")
	if startRaw != "" {
		tMin, err := normalizeRFC3339(startRaw, tz, false)
		if err != nil {
			return nil, err
		}
		q.Set("timeMin", tMin)
	} else if !requireQuery && endRaw == "" {
		q.Set("timeMin", s.now().Format(time.RFC3339))
	}
	if endRaw != "" {
		tMax, err := normalizeRFC3339(endRaw, tz, true)
		if err != nil {
			return nil, err
		}
		q.Set("timeMax", tMax)
	}

	var resp struct {
		Summary       string             `json:"summary"`
		TimeZone      string             `json:"timeZone"`
		Items         []calendarRawEvent `json:"items"`
		NextPageToken string             `json:"nextPageToken"`
	}
	if err := s.apiDo(ctx, http.MethodGet, "/calendars/"+url.PathEscape(calID)+"/events", q, nil, &resp); err != nil {
		return nil, err
	}
	events := make([]object, 0, len(resp.Items))
	for _, ev := range resp.Items {
		events = append(events, formatCalendarEvent(ev))
	}
	out := object{
		"calendarId": calID,
		"summary":    resp.Summary,
		"timeZone":   resp.TimeZone,
		"events":     events,
	}
	if resp.NextPageToken != "" {
		out["nextPageToken"] = resp.NextPageToken
	}
	return out, nil
}

func (s *workspaceMCPServer) toolGetEvent(ctx context.Context, args map[string]any) (any, error) {
	evID := argString(args, "eventId", "id")
	if evID == "" {
		return nil, errors.New("missing required parameter: eventId")
	}
	calID := calendarIDArg(args)
	var ev calendarRawEvent
	if err := s.apiDo(ctx, http.MethodGet, "/calendars/"+url.PathEscape(calID)+"/events/"+url.PathEscape(evID), nil, nil, &ev); err != nil {
		return nil, err
	}
	return formatCalendarEvent(ev), nil
}

func buildCalendarTimeObj(raw, tz string, allDay, isEnd bool) (object, error) {
	if allDay {
		datePart := strings.TrimSpace(raw)
		if len(datePart) >= 10 {
			datePart = datePart[:10]
		}
		if _, err := time.Parse("2006-01-02", datePart); err != nil {
			return nil, fmt.Errorf("invalid all-day date %q (expected YYYY-MM-DD)", raw)
		}
		return object{"date": datePart}, nil
	}
	ts, err := normalizeRFC3339(raw, tz, isEnd)
	if err != nil {
		return nil, err
	}
	obj := object{"dateTime": ts}
	if tz != "" {
		obj["timeZone"] = tz
	}
	return obj, nil
}

func applyCalendarExtraFields(body object, args map[string]any, query url.Values) {
	if et := argString(args, "eventType"); et != "" {
		body["eventType"] = et
	}
	switch strings.ToLower(argString(args, "availability")) {
	case "free", "availability_free":
		body["transparency"] = "transparent"
	case "busy", "availability_busy":
		body["transparency"] = "opaque"
	}
	if vis := argString(args, "visibility"); vis != "" {
		body["visibility"] = vis
	}
	if cid := argString(args, "colorId"); cid != "" {
		body["colorId"] = cid
	}
	if rec := argStringSlice(args, "recurrence"); len(rec) > 0 {
		body["recurrence"] = rec
	}
	if argBool(args, "addGoogleMeetUrl") {
		body["conferenceData"] = object{
			"createRequest": object{
				"requestId": randomBoundary("meet"),
				"conferenceSolutionKey": object{
					"type": "hangoutsMeet",
				},
			},
		}
		query.Set("conferenceDataVersion", "1")
	}
	if rawRems, hasRems := args["reminders"]; hasRems {
		overrides := []object{}
		if list, ok := rawRems.([]any); ok {
			for _, item := range list {
				if m, ok := item.(map[string]any); ok {
					method := argString(m, "method")
					if method == "" {
						method = "popup"
					}
					mins := argInt(m, 10, "minutes")
					overrides = append(overrides, object{"method": method, "minutes": mins})
				}
			}
		}
		body["reminders"] = object{"useDefault": false, "overrides": overrides}
	} else if v, hasDefault := args["useDefaultReminders"].(bool); hasDefault {
		if v {
			body["reminders"] = object{"useDefault": true}
		} else {
			body["reminders"] = object{"useDefault": false, "overrides": []object{}}
		}
	}
	if su := sendUpdatesParam(args); su != "" {
		query.Set("sendUpdates", su)
	}
}

func (s *workspaceMCPServer) toolCreateEvent(ctx context.Context, args map[string]any) (any, error) {
	summary := argString(args, "summary")
	startRaw := argString(args, "startTime")
	endRaw := argString(args, "endTime")
	if summary == "" || startRaw == "" || endRaw == "" {
		return nil, errors.New("missing required parameters: summary, startTime, endTime")
	}
	calID := calendarIDArg(args)
	tz := argString(args, "timeZone")
	allDay := argBool(args, "allDay")
	startObj, err := buildCalendarTimeObj(startRaw, tz, allDay, false)
	if err != nil {
		return nil, err
	}
	endObj, err := buildCalendarTimeObj(endRaw, tz, allDay, true)
	if err != nil {
		return nil, err
	}
	body := object{"summary": summary, "start": startObj, "end": endObj}
	if desc := argString(args, "description"); desc != "" {
		body["description"] = desc
	}
	if loc := argString(args, "location"); loc != "" {
		body["location"] = loc
	}
	if emails := argStringSlice(args, "attendees"); len(emails) > 0 {
		att := make([]object, 0, len(emails))
		for _, e := range emails {
			att = append(att, object{"email": e})
		}
		body["attendees"] = att
	}
	q := url.Values{}
	applyCalendarExtraFields(body, args, q)
	var created calendarRawEvent
	if err := s.apiDo(ctx, http.MethodPost, "/calendars/"+url.PathEscape(calID)+"/events", q, body, &created); err != nil {
		return nil, err
	}
	return formatCalendarEvent(created), nil
}

func (s *workspaceMCPServer) toolUpdateEvent(ctx context.Context, args map[string]any) (any, error) {
	evID := argString(args, "eventId", "id")
	if evID == "" {
		return nil, errors.New("missing required parameter: eventId")
	}
	calID := calendarIDArg(args)
	tz := argString(args, "timeZone")
	allDay := argBool(args, "allDay")
	body := object{}
	if v, ok := args["summary"].(string); ok {
		body["summary"] = v
	}
	if v, ok := args["description"].(string); ok {
		body["description"] = v
	}
	if v, ok := args["location"].(string); ok {
		body["location"] = v
	}
	if startRaw := argString(args, "startTime"); startRaw != "" {
		obj, err := buildCalendarTimeObj(startRaw, tz, allDay, false)
		if err != nil {
			return nil, err
		}
		body["start"] = obj
	}
	if endRaw := argString(args, "endTime"); endRaw != "" {
		obj, err := buildCalendarTimeObj(endRaw, tz, allDay, true)
		if err != nil {
			return nil, err
		}
		body["end"] = obj
	}
	added := argStringSlice(args, "addedAttendees")
	removed := argStringSlice(args, "removedAttendeeEmails")
	if emails := argStringSlice(args, "attendees"); emails != nil {
		att := make([]object, 0, len(emails))
		for _, e := range emails {
			att = append(att, object{"email": e})
		}
		body["attendees"] = att
	} else if len(added) > 0 || len(removed) > 0 {
		var cur calendarRawEvent
		evPath := "/calendars/" + url.PathEscape(calID) + "/events/" + url.PathEscape(evID)
		if err := s.apiDo(ctx, http.MethodGet, evPath, nil, nil, &cur); err != nil {
			return nil, err
		}
		remSet := map[string]bool{}
		for _, r := range removed {
			remSet[strings.ToLower(r)] = true
		}
		seen := map[string]bool{}
		att := make([]object, 0, len(cur.Attendees)+len(added))
		for _, a := range cur.Attendees {
			low := strings.ToLower(a.Email)
			if remSet[low] {
				continue
			}
			seen[low] = true
			item := object{"email": a.Email, "responseStatus": a.ResponseStatus}
			if a.DisplayName != "" {
				item["displayName"] = a.DisplayName
			}
			if a.Comment != "" {
				item["comment"] = a.Comment
			}
			att = append(att, item)
		}
		for _, e := range added {
			low := strings.ToLower(e)
			if !seen[low] && !remSet[low] {
				seen[low] = true
				att = append(att, object{"email": e})
			}
		}
		body["attendees"] = att
	}
	q := url.Values{}
	applyCalendarExtraFields(body, args, q)
	if len(body) == 0 {
		return nil, errors.New("no fields provided to update")
	}
	var updated calendarRawEvent
	if err := s.apiDo(ctx, http.MethodPatch, "/calendars/"+url.PathEscape(calID)+"/events/"+url.PathEscape(evID), q, body, &updated); err != nil {
		return nil, err
	}
	return formatCalendarEvent(updated), nil
}

func (s *workspaceMCPServer) toolDeleteEvent(ctx context.Context, args map[string]any) (any, error) {
	evID := argString(args, "eventId", "id")
	if evID == "" {
		return nil, errors.New("missing required parameter: eventId")
	}
	calID := calendarIDArg(args)
	q := url.Values{}
	if su := sendUpdatesParam(args); su != "" {
		q.Set("sendUpdates", su)
	}
	if err := s.apiDo(ctx, http.MethodDelete, "/calendars/"+url.PathEscape(calID)+"/events/"+url.PathEscape(evID), q, nil, nil); err != nil {
		return nil, err
	}
	return object{"id": evID, "calendarId": calID, "deleted": true}, nil
}

func (s *workspaceMCPServer) toolRespondToEvent(ctx context.Context, args map[string]any) (any, error) {
	evID := argString(args, "eventId", "id")
	status := argString(args, "responseStatus")
	if evID == "" || status == "" {
		return nil, errors.New("missing required parameters: eventId, responseStatus")
	}
	switch status {
	case "accepted", "declined", "tentative":
	default:
		return nil, fmt.Errorf("invalid responseStatus %q (expected accepted, declined, or tentative)", status)
	}
	calID := calendarIDArg(args)
	var ev calendarRawEvent
	path := "/calendars/" + url.PathEscape(calID) + "/events/" + url.PathEscape(evID)
	if err := s.apiDo(ctx, http.MethodGet, path, nil, nil, &ev); err != nil {
		return nil, err
	}
	comment := argString(args, "comment", "responseComment")
	foundSelf := false
	att := make([]object, 0, len(ev.Attendees))
	for _, a := range ev.Attendees {
		item := object{"email": a.Email, "responseStatus": a.ResponseStatus}
		if a.DisplayName != "" {
			item["displayName"] = a.DisplayName
		}
		if a.Comment != "" {
			item["comment"] = a.Comment
		}
		if a.Self {
			foundSelf = true
			item["responseStatus"] = status
			if comment != "" {
				item["comment"] = comment
			}
		}
		att = append(att, item)
	}
	if !foundSelf {
		return nil, errors.New("current user is not listed as an attendee on this event")
	}
	q := url.Values{}
	if su := sendUpdatesParam(args); su != "" {
		q.Set("sendUpdates", su)
	}
	var updated calendarRawEvent
	if err := s.apiDo(ctx, http.MethodPatch, path, q, object{"attendees": att}, &updated); err != nil {
		return nil, err
	}
	return formatCalendarEvent(updated), nil
}

func (s *workspaceMCPServer) toolSuggestTime(ctx context.Context, args map[string]any) (any, error) {
	attendees := argStringSlice(args, "attendees", "calendarIds")
	if len(attendees) == 0 {
		attendees = []string{"primary"}
	}
	durMin := argInt(args, 30, "durationMinutes")
	if durMin < 5 {
		durMin = 5
	}
	if durMin > 480 {
		durMin = 480
	}
	duration := time.Duration(durMin) * time.Minute
	maxSugg := argInt(args, 5, "maxSuggestions")
	if maxSugg < 1 {
		maxSugg = 1
	}
	if maxSugg > 20 {
		maxSugg = 20
	}
	workStart := argInt(args, 9, "workingHoursStart")
	workEnd := argInt(args, 18, "workingHoursEnd")
	if workStart < 0 || workStart > 23 {
		workStart = 9
	}
	if workEnd <= workStart || workEnd > 24 {
		workEnd = 18
	}
	includeWeekends := argBool(args, "includeWeekends")
	tz := argString(args, "timeZone")
	loc := time.Local
	if tz != "" {
		if loaded, err := time.LoadLocation(tz); err == nil {
			loc = loaded
		}
	}

	now := s.now().In(loc)
	winStart := now.Truncate(15 * time.Minute)
	if winStart.Before(now) {
		winStart = winStart.Add(15 * time.Minute)
	}
	if raw := argString(args, "startTime", "timeMin"); raw != "" {
		ts, err := normalizeRFC3339(raw, tz, false)
		if err != nil {
			return nil, err
		}
		t, err := time.Parse(time.RFC3339Nano, ts)
		if err != nil {
			return nil, err
		}
		winStart = t.In(loc)
	}
	winEnd := winStart.Add(7 * 24 * time.Hour)
	if raw := argString(args, "endTime", "timeMax"); raw != "" {
		ts, err := normalizeRFC3339(raw, tz, true)
		if err != nil {
			return nil, err
		}
		t, err := time.Parse(time.RFC3339Nano, ts)
		if err != nil {
			return nil, err
		}
		winEnd = t.In(loc)
	}
	if !winEnd.After(winStart) {
		return nil, errors.New("endTime must be after startTime")
	}

	items := make([]object, 0, len(attendees))
	for _, a := range attendees {
		items = append(items, object{"id": a})
	}
	reqBody := object{
		"timeMin": winStart.Format(time.RFC3339),
		"timeMax": winEnd.Format(time.RFC3339),
		"items":   items,
	}
	if tz != "" {
		reqBody["timeZone"] = tz
	}
	var fbResp struct {
		Calendars map[string]struct {
			Errors []struct {
				Domain string `json:"domain"`
				Reason string `json:"reason"`
			} `json:"errors"`
			Busy []struct {
				Start string `json:"start"`
				End   string `json:"end"`
			} `json:"busy"`
		} `json:"calendars"`
	}
	if err := s.apiDo(ctx, http.MethodPost, "/freeBusy", nil, reqBody, &fbResp); err != nil {
		return nil, err
	}

	type interval struct{ start, end time.Time }
	var busy []interval
	calErrors := map[string]string{}
	for id, cal := range fbResp.Calendars {
		if len(cal.Errors) > 0 {
			calErrors[id] = cal.Errors[0].Reason
		}
		for _, b := range cal.Busy {
			st, err1 := time.Parse(time.RFC3339Nano, b.Start)
			en, err2 := time.Parse(time.RFC3339Nano, b.End)
			if err1 == nil && err2 == nil && en.After(st) {
				busy = append(busy, interval{st.In(loc), en.In(loc)})
			}
		}
	}
	sort.Slice(busy, func(i, j int) bool { return busy[i].start.Before(busy[j].start) })
	merged := make([]interval, 0, len(busy))
	for _, b := range busy {
		if len(merged) == 0 || b.start.After(merged[len(merged)-1].end) {
			merged = append(merged, b)
		} else if b.end.After(merged[len(merged)-1].end) {
			merged[len(merged)-1].end = b.end
		}
	}

	suggestions := []object{}
	day := time.Date(winStart.Year(), winStart.Month(), winStart.Day(), 0, 0, 0, 0, loc)
	lastDay := time.Date(winEnd.Year(), winEnd.Month(), winEnd.Day(), 0, 0, 0, 0, loc)
	for !day.After(lastDay) && len(suggestions) < maxSugg {
		wd := day.Weekday()
		if !includeWeekends && (wd == time.Saturday || wd == time.Sunday) {
			day = day.AddDate(0, 0, 1)
			continue
		}
		dStart := time.Date(day.Year(), day.Month(), day.Day(), workStart, 0, 0, 0, loc)
		dEnd := time.Date(day.Year(), day.Month(), day.Day(), workEnd, 0, 0, 0, loc)
		if dStart.Before(winStart) {
			dStart = winStart
		}
		if dEnd.After(winEnd) {
			dEnd = winEnd
		}
		cursor := dStart
		for _, b := range merged {
			if !b.end.After(cursor) {
				continue
			}
			if !b.start.Before(dEnd) {
				break
			}
			if b.start.Sub(cursor) >= duration {
				suggestions = append(suggestions, object{
					"start": cursor.Format(time.RFC3339),
					"end":   cursor.Add(duration).Format(time.RFC3339),
				})
				if len(suggestions) >= maxSugg {
					break
				}
			}
			if b.end.After(cursor) {
				cursor = b.end
			}
		}
		if len(suggestions) < maxSugg && dEnd.Sub(cursor) >= duration {
			suggestions = append(suggestions, object{
				"start": cursor.Format(time.RFC3339),
				"end":   cursor.Add(duration).Format(time.RFC3339),
			})
		}
		day = day.AddDate(0, 0, 1)
	}

	out := object{
		"attendees":       attendees,
		"durationMinutes": durMin,
		"suggestions":     suggestions,
	}
	if len(calErrors) > 0 {
		out["calendarErrors"] = calErrors
	}
	return out, nil
}
