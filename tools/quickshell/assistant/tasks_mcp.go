package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"time"
)

func tasksToolDefinitions() []object {
	ro := object{"readOnlyHint": true, "destructiveHint": false, "openWorldHint": false}
	rw := object{"readOnlyHint": false, "destructiveHint": false, "openWorldHint": false}
	dest := object{"readOnlyHint": false, "destructiveHint": true, "openWorldHint": false}

	return []object{
		{
			"name":        "list_task_lists",
			"description": "List all Google Tasks lists of the authenticated user.",
			"annotations": ro,
			"inputSchema": object{
				"type": "object",
				"properties": object{
					"pageSize": object{"type": "integer", "description": "Max task lists to return (default 100)."},
				},
			},
		},
		{
			"name":        "list_tasks",
			"description": "List Google Tasks. If taskListId is omitted, lists tasks from all task lists. By default returns uncompleted tasks only.",
			"annotations": ro,
			"inputSchema": object{
				"type": "object",
				"properties": object{
					"taskListId":    object{"type": "string", "description": "Optional task list ID (omit to query all task lists)."},
					"showCompleted": object{"type": "boolean", "description": "Include completed tasks (default false)."},
					"dueMin":        object{"type": "string", "description": "Optional lower bound due date (ISO 8601)."},
					"dueMax":        object{"type": "string", "description": "Optional upper bound due date (ISO 8601)."},
					"pageSize":      object{"type": "integer", "description": "Max tasks per list (default 50)."},
				},
			},
		},
		{
			"name":        "get_task",
			"description": "Fetch a single Google Task by taskId.",
			"annotations": ro,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"taskId"},
				"properties": object{
					"taskId":     object{"type": "string", "description": "Task ID."},
					"taskListId": object{"type": "string", "description": "Task list ID (default: '@default')."},
				},
			},
		},
		{
			"name":        "create_task",
			"description": "Create a new Google Task.",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"title"},
				"properties": object{
					"title":      object{"type": "string", "description": "Task title."},
					"notes":      object{"type": "string", "description": "Optional task notes/description."},
					"due":        object{"type": "string", "description": "Optional due date (YYYY-MM-DD or RFC 3339)."},
					"taskListId": object{"type": "string", "description": "Task list ID (default: '@default')."},
					"parent":     object{"type": "string", "description": "Optional parent task ID for subtasks."},
				},
			},
		},
		{
			"name":        "update_task",
			"description": "Update title, notes, or due date of an existing Google Task.",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"taskId"},
				"properties": object{
					"taskId":     object{"type": "string", "description": "Task ID."},
					"taskListId": object{"type": "string", "description": "Task list ID (default: '@default')."},
					"title":      object{"type": "string", "description": "New task title."},
					"notes":      object{"type": "string", "description": "New notes."},
					"due":        object{"type": "string", "description": "New due date (YYYY-MM-DD or RFC 3339)."},
				},
			},
		},
		{
			"name":        "complete_task",
			"description": "Mark a Google Task as completed.",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"taskId"},
				"properties": object{
					"taskId":     object{"type": "string", "description": "Task ID."},
					"taskListId": object{"type": "string", "description": "Task list ID (default: '@default')."},
				},
			},
		},
		{
			"name":        "uncomplete_task",
			"description": "Mark a completed Google Task as not completed.",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"taskId"},
				"properties": object{
					"taskId":     object{"type": "string", "description": "Task ID."},
					"taskListId": object{"type": "string", "description": "Task list ID (default: '@default')."},
				},
			},
		},
		{
			"name":        "delete_task",
			"description": "Delete a Google Task.",
			"annotations": dest,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"taskId"},
				"properties": object{
					"taskId":     object{"type": "string", "description": "Task ID."},
					"taskListId": object{"type": "string", "description": "Task list ID (default: '@default')."},
				},
			},
		},
		{
			"name":        "move_task",
			"description": "Move a Google Task to another position or under a parent task (subtask).",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"taskId"},
				"properties": object{
					"taskId":     object{"type": "string", "description": "Task ID."},
					"taskListId": object{"type": "string", "description": "Task list ID (default: '@default')."},
					"parent":     object{"type": "string", "description": "New parent task ID (omit to make top-level)."},
					"previous":   object{"type": "string", "description": "Previous sibling task ID (omit to place first)."},
				},
			},
		},
		{
			"name":        "create_task_list",
			"description": "Create a new Google Tasks list.",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"title"},
				"properties": object{
					"title": object{"type": "string", "description": "Title of the new task list."},
				},
			},
		},
		{
			"name":        "update_task_list",
			"description": "Rename an existing Google Tasks list.",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"taskListId", "title"},
				"properties": object{
					"taskListId": object{"type": "string", "description": "Task list ID."},
					"title":      object{"type": "string", "description": "New task list title."},
				},
			},
		},
		{
			"name":        "delete_task_list",
			"description": "Delete a Google Tasks list and its tasks.",
			"annotations": dest,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"taskListId"},
				"properties": object{
					"taskListId": object{"type": "string", "description": "Task list ID."},
				},
			},
		},
	}
}

func (s *workspaceMCPServer) callTasksTool(ctx context.Context, name string, args map[string]any) (any, error) {
	switch name {
	case "list_task_lists":
		return s.toolListTaskLists(ctx, args)
	case "create_task_list":
		return s.toolCreateTaskList(ctx, args)
	case "update_task_list":
		return s.toolUpdateTaskList(ctx, args)
	case "delete_task_list":
		return s.toolDeleteTaskList(ctx, args)
	case "list_tasks":
		return s.toolListTasks(ctx, args)
	case "get_task":
		return s.toolGetTask(ctx, args)
	case "create_task":
		return s.toolCreateTask(ctx, args)
	case "update_task":
		return s.toolUpdateTask(ctx, args)
	case "complete_task":
		return s.toolSetTaskCompleted(ctx, args, true)
	case "uncomplete_task":
		return s.toolSetTaskCompleted(ctx, args, false)
	case "move_task":
		return s.toolMoveTask(ctx, args)
	case "delete_task":
		return s.toolDeleteTask(ctx, args)
	default:
		return nil, fmt.Errorf("unknown tasks tool: %s", name)
	}
}

func taskListIDArg(args map[string]any) string {
	if id := argString(args, "taskListId"); id != "" {
		return id
	}
	return "@default"
}

type taskRaw struct {
	ID        string `json:"id"`
	Title     string `json:"title"`
	Notes     string `json:"notes"`
	Status    string `json:"status"`
	Due       string `json:"due"`
	Completed string `json:"completed"`
	Parent    string `json:"parent"`
	Position  string `json:"position"`
	Updated   string `json:"updated"`
}

func formatTask(t taskRaw, listID, listTitle string) object {
	out := object{
		"id":         t.ID,
		"taskListId": listID,
		"title":      t.Title,
		"status":     t.Status,
	}
	if listTitle != "" {
		out["taskListTitle"] = listTitle
	}
	if t.Notes != "" {
		out["notes"] = t.Notes
	}
	if t.Due != "" {
		out["due"] = t.Due
	}
	if t.Completed != "" {
		out["completed"] = t.Completed
	}
	if t.Parent != "" {
		out["parent"] = t.Parent
	}
	return out
}

func (s *workspaceMCPServer) toolListTaskLists(ctx context.Context, args map[string]any) (any, error) {
	pageSize := argInt(args, 100, "pageSize", "maxResults")
	if pageSize < 1 {
		pageSize = 1
	}
	if pageSize > 100 {
		pageSize = 100
	}
	var resp struct {
		Items []struct {
			ID      string `json:"id"`
			Title   string `json:"title"`
			Updated string `json:"updated"`
		} `json:"items"`
	}
	if err := s.apiDo(ctx, http.MethodGet, "/users/@me/lists", url.Values{"maxResults": {fmt.Sprintf("%d", pageSize)}}, nil, &resp); err != nil {
		return nil, err
	}
	lists := make([]object, 0, len(resp.Items))
	for _, l := range resp.Items {
		lists = append(lists, object{"id": l.ID, "title": l.Title, "updated": l.Updated})
	}
	return object{"taskLists": lists}, nil
}

func (s *workspaceMCPServer) toolListTasks(ctx context.Context, args map[string]any) (any, error) {
	showCompleted := argBool(args, "showCompleted")
	pageSize := argInt(args, 50, "pageSize", "maxResults")
	if pageSize < 1 {
		pageSize = 1
	}
	if pageSize > 100 {
		pageSize = 100
	}
	q := url.Values{
		"maxResults":    {fmt.Sprintf("%d", pageSize)},
		"showCompleted": {fmt.Sprintf("%t", showCompleted)},
		"showHidden":    {fmt.Sprintf("%t", showCompleted)},
	}
	if dueMin := argString(args, "dueMin"); dueMin != "" {
		ts, err := normalizeRFC3339(dueMin, "UTC", false)
		if err != nil {
			return nil, err
		}
		q.Set("dueMin", ts)
	}
	if dueMax := argString(args, "dueMax"); dueMax != "" {
		ts, err := normalizeRFC3339(dueMax, "UTC", true)
		if err != nil {
			return nil, err
		}
		q.Set("dueMax", ts)
	}

	type listRef struct{ id, title string }
	var targets []listRef
	if singleID := argString(args, "taskListId"); singleID != "" {
		targets = []listRef{{id: singleID}}
	} else {
		var listsResp struct {
			Items []struct {
				ID    string `json:"id"`
				Title string `json:"title"`
			} `json:"items"`
		}
		if err := s.apiDo(ctx, http.MethodGet, "/users/@me/lists", url.Values{"maxResults": {"100"}}, nil, &listsResp); err != nil {
			return nil, err
		}
		for _, l := range listsResp.Items {
			targets = append(targets, listRef{id: l.ID, title: l.Title})
		}
	}

	tasks := []object{}
	for _, ref := range targets {
		var resp struct {
			Items []taskRaw `json:"items"`
		}
		if err := s.apiDo(ctx, http.MethodGet, "/lists/"+url.PathEscape(ref.id)+"/tasks", q, nil, &resp); err != nil {
			return nil, err
		}
		for _, t := range resp.Items {
			tasks = append(tasks, formatTask(t, ref.id, ref.title))
		}
	}
	return object{"tasks": tasks}, nil
}

func (s *workspaceMCPServer) toolGetTask(ctx context.Context, args map[string]any) (any, error) {
	taskID := argString(args, "taskId", "id")
	if taskID == "" {
		return nil, errors.New("missing required parameter: taskId")
	}
	listID := taskListIDArg(args)
	var t taskRaw
	if err := s.apiDo(ctx, http.MethodGet, "/lists/"+url.PathEscape(listID)+"/tasks/"+url.PathEscape(taskID), nil, nil, &t); err != nil {
		return nil, err
	}
	return formatTask(t, listID, ""), nil
}

func normalizeTaskDue(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", nil
	}
	if _, err := time.Parse(time.RFC3339Nano, s); err == nil {
		return s, nil
	}
	if _, err := time.Parse("2006-01-02", s); err == nil {
		return s + "T00:00:00Z", nil
	}
	return normalizeRFC3339(s, "UTC", false)
}

func (s *workspaceMCPServer) toolCreateTask(ctx context.Context, args map[string]any) (any, error) {
	title := argString(args, "title")
	if title == "" {
		return nil, errors.New("missing required parameter: title")
	}
	listID := taskListIDArg(args)
	body := object{"title": title}
	if notes := argString(args, "notes"); notes != "" {
		body["notes"] = notes
	}
	if dueVal, hasDue := args["due"]; hasDue {
		if dueStr, ok := dueVal.(string); ok && strings.TrimSpace(dueStr) != "" {
			due, err := normalizeTaskDue(dueStr)
			if err != nil {
				return nil, err
			}
			body["due"] = due
		} else {
			body["due"] = nil
		}
	}
	q := url.Values{}
	if parent := argString(args, "parent"); parent != "" {
		q.Set("parent", parent)
	}
	var created taskRaw
	if err := s.apiDo(ctx, http.MethodPost, "/lists/"+url.PathEscape(listID)+"/tasks", q, body, &created); err != nil {
		return nil, err
	}
	return formatTask(created, listID, ""), nil
}

func (s *workspaceMCPServer) toolUpdateTask(ctx context.Context, args map[string]any) (any, error) {
	taskID := argString(args, "taskId", "id")
	if taskID == "" {
		return nil, errors.New("missing required parameter: taskId")
	}
	listID := taskListIDArg(args)
	body := object{}
	if v, ok := args["title"].(string); ok {
		body["title"] = v
	}
	if v, ok := args["notes"].(string); ok {
		body["notes"] = v
	}
	if dueVal, hasDue := args["due"]; hasDue {
		if dueStr, ok := dueVal.(string); ok && strings.TrimSpace(dueStr) != "" {
			due, err := normalizeTaskDue(dueStr)
			if err != nil {
				return nil, err
			}
			body["due"] = due
		} else {
			body["due"] = nil
		}
	}
	if len(body) == 0 {
		return nil, errors.New("no fields provided to update")
	}
	var updated taskRaw
	if err := s.apiDo(ctx, http.MethodPatch, "/lists/"+url.PathEscape(listID)+"/tasks/"+url.PathEscape(taskID), nil, body, &updated); err != nil {
		return nil, err
	}
	return formatTask(updated, listID, ""), nil
}

func (s *workspaceMCPServer) toolSetTaskCompleted(ctx context.Context, args map[string]any, completed bool) (any, error) {
	taskID := argString(args, "taskId", "id")
	if taskID == "" {
		return nil, errors.New("missing required parameter: taskId")
	}
	listID := taskListIDArg(args)
	body := object{"status": "needsAction", "completed": nil}
	if completed {
		body = object{"status": "completed"}
	}
	var updated taskRaw
	if err := s.apiDo(ctx, http.MethodPatch, "/lists/"+url.PathEscape(listID)+"/tasks/"+url.PathEscape(taskID), nil, body, &updated); err != nil {
		return nil, err
	}
	return formatTask(updated, listID, ""), nil
}

func (s *workspaceMCPServer) toolDeleteTask(ctx context.Context, args map[string]any) (any, error) {
	taskID := argString(args, "taskId", "id")
	if taskID == "" {
		return nil, errors.New("missing required parameter: taskId")
	}
	listID := taskListIDArg(args)
	if err := s.apiDo(ctx, http.MethodDelete, "/lists/"+url.PathEscape(listID)+"/tasks/"+url.PathEscape(taskID), nil, nil, nil); err != nil {
		return nil, err
	}
	return object{"id": taskID, "taskListId": listID, "deleted": true}, nil
}

func (s *workspaceMCPServer) toolMoveTask(ctx context.Context, args map[string]any) (any, error) {
	taskID := argString(args, "taskId", "id")
	if taskID == "" {
		return nil, errors.New("missing required parameter: taskId")
	}
	listID := taskListIDArg(args)
	q := url.Values{}
	if p := argString(args, "parent"); p != "" {
		q.Set("parent", p)
	}
	if prev := argString(args, "previous"); prev != "" {
		q.Set("previous", prev)
	}
	var moved taskRaw
	if err := s.apiDo(ctx, http.MethodPost, "/lists/"+url.PathEscape(listID)+"/tasks/"+url.PathEscape(taskID)+"/move", q, nil, &moved); err != nil {
		return nil, err
	}
	return formatTask(moved, listID, ""), nil
}

func (s *workspaceMCPServer) toolCreateTaskList(ctx context.Context, args map[string]any) (any, error) {
	title := argString(args, "title")
	if title == "" {
		return nil, errors.New("missing required parameter: title")
	}
	var created struct {
		ID      string `json:"id"`
		Title   string `json:"title"`
		Updated string `json:"updated"`
	}
	if err := s.apiDo(ctx, http.MethodPost, "/users/@me/lists", nil, object{"title": title}, &created); err != nil {
		return nil, err
	}
	return object{"id": created.ID, "title": created.Title, "updated": created.Updated}, nil
}

func (s *workspaceMCPServer) toolUpdateTaskList(ctx context.Context, args map[string]any) (any, error) {
	id := argString(args, "taskListId", "id")
	title := argString(args, "title")
	if id == "" || title == "" {
		return nil, errors.New("missing required parameters: taskListId, title")
	}
	var updated struct {
		ID      string `json:"id"`
		Title   string `json:"title"`
		Updated string `json:"updated"`
	}
	if err := s.apiDo(ctx, http.MethodPatch, "/users/@me/lists/"+url.PathEscape(id), nil, object{"title": title}, &updated); err != nil {
		return nil, err
	}
	return object{"id": updated.ID, "title": updated.Title, "updated": updated.Updated}, nil
}

func (s *workspaceMCPServer) toolDeleteTaskList(ctx context.Context, args map[string]any) (any, error) {
	id := argString(args, "taskListId", "id")
	if id == "" {
		return nil, errors.New("missing required parameter: taskListId")
	}
	if err := s.apiDo(ctx, http.MethodDelete, "/users/@me/lists/"+url.PathEscape(id), nil, nil, nil); err != nil {
		return nil, err
	}
	return object{"id": id, "deleted": true}, nil
}
