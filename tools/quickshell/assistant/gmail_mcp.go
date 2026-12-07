package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"html"
	"mime"
	"net/http"
	"net/mail"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"unicode/utf8"
)

const (
	gmailAPIDefaultBase   = "https://gmail.googleapis.com/gmail/v1/users/me"
	gmailDefaultMaxBody   = 12000
	gmailMaxAttachBytes   = 25 << 20 // 25 MiB combined limit
	gmailTextPreviewLimit = 32 * 1024
)

var (
	reStyleScript = regexp.MustCompile(`(?is)<(style|script|head)[^>]*>.*?</(style|script|head)>`)
	reHTMLBreaks  = regexp.MustCompile(`(?i)<\s*(br|/p|/div|/tr|/li|h[1-6]|/h[1-6])[^>]*>`)
	reHTMLTags    = regexp.MustCompile(`<[^>]+>`)
	reMultiBlank  = regexp.MustCompile(`\n{3,}`)
)

func gmailToolDefinitions() []object {
	ro := object{"readOnlyHint": true, "destructiveHint": false, "openWorldHint": false}
	rw := object{"readOnlyHint": false, "destructiveHint": false, "openWorldHint": false}
	dest := object{"readOnlyHint": false, "destructiveHint": true, "openWorldHint": false}
	ext := object{"readOnlyHint": false, "destructiveHint": false, "openWorldHint": true}

	composeProps := func(extra object) object {
		props := object{
			"to":               object{"type": "array", "items": object{"type": "string"}, "description": "Recipient email addresses."},
			"cc":               object{"type": "array", "items": object{"type": "string"}, "description": "CC email addresses."},
			"bcc":              object{"type": "array", "items": object{"type": "string"}, "description": "BCC email addresses."},
			"subject":          object{"type": "string", "description": "Email subject line."},
			"body":             object{"type": "string", "description": "Plain-text body content (no Markdown)."},
			"htmlBody":         object{"type": "string", "description": "Rich HTML body content (use valid HTML tags such as p, b, ul, li, a)."},
			"attachments":      object{"type": "array", "items": object{"type": "string"}, "description": "Optional local file paths to attach (combined max 25 MB)."},
			"includeSignature": object{"type": "boolean", "description": "Append the user's configured Gmail signature (default false)."},
			"replyToMessageId": object{"type": "string", "description": "Optional messageId being replied to (sets threadId and In-Reply-To headers)."},
			"replyThreadId":    object{"type": "string", "description": "Optional threadId to attach this message to."},
		}
		for k, v := range extra {
			props[k] = v
		}
		return props
	}

	return []object{
		{
			"name":        "search_threads",
			"description": "Search or list Gmail threads using standard Gmail query syntax (e.g. 'in:inbox', 'is:unread', 'from:alice', 'has:attachment'). Returns thread summaries with subject, sender, date, labels, and snippet.",
			"annotations": ro,
			"inputSchema": object{
				"type": "object",
				"properties": object{
					"query":            object{"type": "string", "description": "Gmail search query (same syntax as the Gmail search box)."},
					"pageSize":         object{"type": "integer", "description": "Max threads to return (1-50, default 10)."},
					"pageToken":        object{"type": "string", "description": "Pagination token from a previous search_threads result."},
					"includeSpamTrash": object{"type": "boolean", "description": "Include messages from Spam and Trash."},
				},
			},
		},
		{
			"name":        "get_thread",
			"description": "Fetch a full Gmail thread by threadId, with decoded headers, plain-text message bodies, labels, and attachment metadata (including attachmentId for download_attachment).",
			"annotations": ro,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"threadId"},
				"properties": object{
					"threadId":     object{"type": "string", "description": "The Gmail thread ID."},
					"maxBodyChars": object{"type": "integer", "description": "Max characters per message body (default 12000)."},
				},
			},
		},
		{
			"name":        "get_message",
			"description": "Fetch a single Gmail message by messageId, with decoded headers, plain-text body, labels, and attachment metadata (including attachmentId for download_attachment).",
			"annotations": ro,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"messageId"},
				"properties": object{
					"messageId":    object{"type": "string", "description": "The Gmail message ID."},
					"maxBodyChars": object{"type": "integer", "description": "Max characters for the message body (default 12000)."},
				},
			},
		},
		{
			"name":        "download_attachment",
			"description": "Download an email attachment to a local cache path so it can be inspected with read_file (works for PDFs, images, text, etc.). For small text files, also returns textPreview inline.",
			"annotations": ro,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"messageId", "attachmentId"},
				"properties": object{
					"messageId":    object{"type": "string", "description": "The Gmail message ID containing the attachment."},
					"attachmentId": object{"type": "string", "description": "The attachmentId returned by get_thread or get_message."},
					"filename":     object{"type": "string", "description": "Optional filename hint (auto-detected from message metadata if omitted)."},
				},
			},
		},
		{
			"name":        "list_labels",
			"description": "List all Gmail labels (system and user labels) with their IDs and names.",
			"annotations": ro,
			"inputSchema": object{"type": "object", "properties": object{}},
		},
		{
			"name":        "create_label",
			"description": "Create a new Gmail user label.",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"name"},
				"properties": object{
					"name":                  object{"type": "string", "description": "Display name of the label (use '/' for nested labels, e.g. 'Work/Invoices')."},
					"labelListVisibility":   object{"type": "string", "enum": []string{"labelShow", "labelShowIfUnread", "labelHide"}, "description": "Visibility in the label list."},
					"messageListVisibility": object{"type": "string", "enum": []string{"show", "hide"}, "description": "Visibility in message list."},
					"textColor":             object{"type": "string", "description": "Optional hex text color (e.g. '#ffffff')."},
					"backgroundColor":       object{"type": "string", "description": "Optional hex background color (e.g. '#16a765')."},
				},
			},
		},
		{
			"name":        "update_label",
			"description": "Rename or update visibility/colors of an existing Gmail user label.",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"labelId"},
				"properties": object{
					"labelId":               object{"type": "string", "description": "Label ID from list_labels."},
					"name":                  object{"type": "string", "description": "New display name."},
					"labelListVisibility":   object{"type": "string", "enum": []string{"labelShow", "labelShowIfUnread", "labelHide"}},
					"messageListVisibility": object{"type": "string", "enum": []string{"show", "hide"}},
					"textColor":             object{"type": "string", "description": "Optional hex text color."},
					"backgroundColor":       object{"type": "string", "description": "Optional hex background color."},
				},
			},
		},
		{
			"name":        "list_drafts",
			"description": "List Gmail drafts with their IDs, subjects, recipients, and snippets.",
			"annotations": ro,
			"inputSchema": object{
				"type": "object",
				"properties": object{
					"query":     object{"type": "string", "description": "Optional Gmail search query to filter drafts."},
					"pageSize":  object{"type": "integer", "description": "Max drafts to return (1-50, default 10)."},
					"pageToken": object{"type": "string", "description": "Pagination token from a previous list_drafts result."},
				},
			},
		},
		{
			"name":        "get_draft",
			"description": "Fetch a Gmail draft by draftId with its decoded message headers, body, and attachment metadata.",
			"annotations": ro,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"draftId"},
				"properties": object{
					"draftId": object{"type": "string", "description": "The Gmail draft ID."},
				},
			},
		},
		{
			"name":        "create_draft",
			"description": "Create a new Gmail draft supporting plain text, rich HTML (htmlBody), local file attachments, Gmail signature, and reply threading.",
			"annotations": rw,
			"inputSchema": object{
				"type":       "object",
				"properties": composeProps(nil),
			},
		},
		{
			"name":        "update_draft",
			"description": "Update an existing Gmail draft. Omitted recipient/subject/body fields preserve existing draft values. Pass attachments to attach local files.",
			"annotations": rw,
			"inputSchema": object{
				"type":       "object",
				"required":   []string{"draftId"},
				"properties": composeProps(object{"draftId": object{"type": "string", "description": "The Gmail draft ID to update."}}),
			},
		},
		{
			"name":        "modify_thread_labels",
			"description": "Add and/or remove labels on a Gmail thread (e.g. remove 'INBOX' to archive, remove 'UNREAD' to mark read, add 'STARRED', or move to a CATEGORY_* tab).",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"threadId"},
				"properties": object{
					"threadId":       object{"type": "string", "description": "The Gmail thread ID."},
					"addLabelIds":    object{"type": "array", "items": object{"type": "string"}, "description": "Label IDs to add."},
					"removeLabelIds": object{"type": "array", "items": object{"type": "string"}, "description": "Label IDs to remove."},
				},
			},
		},
		{
			"name":        "modify_message_labels",
			"description": "Add and/or remove labels on a single Gmail message.",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"messageId"},
				"properties": object{
					"messageId":      object{"type": "string", "description": "The Gmail message ID."},
					"addLabelIds":    object{"type": "array", "items": object{"type": "string"}, "description": "Label IDs to add."},
					"removeLabelIds": object{"type": "array", "items": object{"type": "string"}, "description": "Label IDs to remove."},
				},
			},
		},
		{
			"name":        "trash_thread",
			"description": "Move a Gmail thread to the Trash (recoverable for 30 days).",
			"annotations": dest,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"threadId"},
				"properties": object{
					"threadId": object{"type": "string", "description": "The Gmail thread ID."},
				},
			},
		},
		{
			"name":        "untrash_thread",
			"description": "Remove a Gmail thread from the Trash.",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"threadId"},
				"properties": object{
					"threadId": object{"type": "string", "description": "The Gmail thread ID."},
				},
			},
		},
		{
			"name":        "trash_message",
			"description": "Move a single Gmail message to the Trash.",
			"annotations": dest,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"messageId"},
				"properties": object{
					"messageId": object{"type": "string", "description": "The Gmail message ID."},
				},
			},
		},
		{
			"name":        "untrash_message",
			"description": "Remove a single Gmail message from the Trash.",
			"annotations": rw,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"messageId"},
				"properties": object{
					"messageId": object{"type": "string", "description": "The Gmail message ID."},
				},
			},
		},
		{
			"name":        "mark_spam",
			"description": "Mark or unmark a Gmail thread or message as spam.",
			"annotations": rw,
			"inputSchema": object{
				"type": "object",
				"properties": object{
					"threadId":  object{"type": "string", "description": "The Gmail thread ID (provide threadId or messageId)."},
					"messageId": object{"type": "string", "description": "The Gmail message ID (provide threadId or messageId)."},
					"spam":      object{"type": "boolean", "description": "True to mark as spam, false to unmark spam and return to inbox (default true)."},
				},
			},
		},
		{
			"name":        "send_message",
			"description": "Send an email immediately via Gmail, either from an existing draftId or with explicit recipients, subject, plain-text/HTML body, local file attachments, and optional Gmail signature.",
			"annotations": ext,
			"inputSchema": object{
				"type":       "object",
				"properties": composeProps(object{"draftId": object{"type": "string", "description": "Existing draft ID to send. If set, other fields are ignored."}}),
			},
		},
		{
			"name":        "reply",
			"description": "Reply directly to a Gmail message (supports replyAll, plain text or HTML body, local file attachments, and Gmail signature).",
			"annotations": ext,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"messageId"},
				"properties": object{
					"messageId":        object{"type": "string", "description": "The Gmail message ID to reply to."},
					"replyAll":         object{"type": "boolean", "description": "Include all original To and Cc recipients (default false)."},
					"cc":               object{"type": "array", "items": object{"type": "string"}, "description": "Additional CC email addresses."},
					"bcc":              object{"type": "array", "items": object{"type": "string"}, "description": "Optional BCC email addresses."},
					"body":             object{"type": "string", "description": "Plain-text reply content."},
					"htmlBody":         object{"type": "string", "description": "Rich HTML reply content."},
					"attachments":      object{"type": "array", "items": object{"type": "string"}, "description": "Optional local file paths to attach."},
					"includeSignature": object{"type": "boolean", "description": "Append the user's configured Gmail signature."},
				},
			},
		},
		{
			"name":        "forward",
			"description": "Forward an existing Gmail message to new recipients, automatically preserving its original attachments unless includeAttachments=false.",
			"annotations": ext,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"messageId", "to"},
				"properties": object{
					"messageId":          object{"type": "string", "description": "The Gmail message ID to forward."},
					"to":                 object{"type": "array", "items": object{"type": "string"}, "description": "Recipient email addresses."},
					"cc":                 object{"type": "array", "items": object{"type": "string"}, "description": "Optional CC email addresses."},
					"bcc":                object{"type": "array", "items": object{"type": "string"}, "description": "Optional BCC email addresses."},
					"body":               object{"type": "string", "description": "Optional plain-text note added above the forwarded message."},
					"htmlBody":           object{"type": "string", "description": "Optional HTML note added above the forwarded message."},
					"includeAttachments": object{"type": "boolean", "description": "Re-attach original message attachments (default true)."},
					"attachments":        object{"type": "array", "items": object{"type": "string"}, "description": "Optional additional local file paths to attach."},
					"includeSignature":   object{"type": "boolean", "description": "Append the user's configured Gmail signature."},
				},
			},
		},
		{
			"name":        "list_filters",
			"description": "List all Gmail filters configured on the account.",
			"annotations": ro,
			"inputSchema": object{"type": "object", "properties": object{}},
		},
		{
			"name":        "create_filter",
			"description": "Create a Gmail filter to automatically label, archive, star, mark read, or forward matching incoming emails.",
			"annotations": rw,
			"inputSchema": object{
				"type": "object",
				"properties": object{
					"from":           object{"type": "string", "description": "Match sender."},
					"to":             object{"type": "string", "description": "Match recipient."},
					"subject":        object{"type": "string", "description": "Match subject words."},
					"query":          object{"type": "string", "description": "Match messages containing these terms."},
					"negatedQuery":   object{"type": "string", "description": "Exclude messages containing these terms."},
					"hasAttachment":  object{"type": "boolean", "description": "Match only messages with attachments."},
					"addLabelIds":    object{"type": "array", "items": object{"type": "string"}, "description": "Label IDs to apply (e.g. 'STARRED', 'TRASH', or user label IDs)."},
					"removeLabelIds": object{"type": "array", "items": object{"type": "string"}, "description": "Label IDs to remove (e.g. 'INBOX' to archive, 'UNREAD' to mark read)."},
					"forward":        object{"type": "string", "description": "Optional email address to forward matching messages to."},
				},
			},
		},
		{
			"name":        "delete_filter",
			"description": "Delete a Gmail filter by its filterId.",
			"annotations": dest,
			"inputSchema": object{
				"type":     "object",
				"required": []string{"filterId"},
				"properties": object{
					"filterId": object{"type": "string", "description": "Filter ID from list_filters."},
				},
			},
		},
	}
}

func (s *workspaceMCPServer) callGmailTool(ctx context.Context, name string, args map[string]any) (any, error) {
	switch name {
	case "search_threads":
		return s.toolSearchThreads(ctx, args)
	case "get_thread":
		return s.toolGetThread(ctx, args)
	case "get_message":
		return s.toolGetMessage(ctx, args)
	case "download_attachment":
		return s.toolDownloadAttachment(ctx, args)
	case "list_labels":
		return s.toolListLabels(ctx)
	case "create_label":
		return s.toolCreateLabel(ctx, args)
	case "update_label":
		return s.toolUpdateLabel(ctx, args)
	case "list_drafts":
		return s.toolListDrafts(ctx, args)
	case "get_draft":
		return s.toolGetDraft(ctx, args)
	case "create_draft":
		return s.toolCreateDraft(ctx, args)
	case "update_draft":
		return s.toolUpdateDraft(ctx, args)
	case "modify_thread_labels":
		return s.toolModifyThreadLabels(ctx, args)
	case "modify_message_labels":
		return s.toolModifyMessageLabels(ctx, args)
	case "trash_thread":
		return s.toolTrashThread(ctx, args, true)
	case "untrash_thread":
		return s.toolTrashThread(ctx, args, false)
	case "trash_message":
		return s.toolTrashMessage(ctx, args, true)
	case "untrash_message":
		return s.toolTrashMessage(ctx, args, false)
	case "mark_spam":
		return s.toolMarkSpam(ctx, args)
	case "send_message":
		return s.toolSendMessage(ctx, args)
	case "reply":
		return s.toolReply(ctx, args)
	case "forward":
		return s.toolForward(ctx, args)
	case "list_filters":
		return s.toolListFilters(ctx)
	case "create_filter":
		return s.toolCreateFilter(ctx, args)
	case "delete_filter":
		return s.toolDeleteFilter(ctx, args)
	default:
		return nil, fmt.Errorf("unknown gmail tool: %s", name)
	}
}

type gmailRawHeader struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

type gmailRawPart struct {
	PartID   string           `json:"partId"`
	MimeType string           `json:"mimeType"`
	Filename string           `json:"filename"`
	Headers  []gmailRawHeader `json:"headers"`
	Body     struct {
		AttachmentID string `json:"attachmentId"`
		Size         int    `json:"size"`
		Data         string `json:"data"`
	} `json:"body"`
	Parts []gmailRawPart `json:"parts"`
}

type gmailRawMessage struct {
	ID           string       `json:"id"`
	ThreadID     string       `json:"threadId"`
	LabelIDs     []string     `json:"labelIds"`
	Snippet      string       `json:"snippet"`
	InternalDate string       `json:"internalDate"`
	Payload      gmailRawPart `json:"payload"`
}

type gmailRawThread struct {
	ID        string            `json:"id"`
	HistoryID string            `json:"historyId"`
	Snippet   string            `json:"snippet"`
	Messages  []gmailRawMessage `json:"messages"`
}

type mimeAttachment struct {
	Filename string
	MimeType string
	Data     []byte
}

func headerValue(headers []gmailRawHeader, name string) string {
	for _, h := range headers {
		if strings.EqualFold(h.Name, name) {
			return h.Value
		}
	}
	return ""
}

func decodeBase64URLBytes(s string) ([]byte, error) {
	if s == "" {
		return nil, nil
	}
	if decoded, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(s, "=")); err == nil {
		return decoded, nil
	}
	return base64.URLEncoding.DecodeString(s)
}

func decodeBase64URL(s string) string {
	b, err := decodeBase64URLBytes(s)
	if err != nil {
		return ""
	}
	return string(b)
}

func stripHTMLToText(raw string) string {
	s := reStyleScript.ReplaceAllString(raw, "")
	s = reHTMLBreaks.ReplaceAllString(s, "\n")
	s = reHTMLTags.ReplaceAllString(s, "")
	s = html.UnescapeString(s)
	lines := strings.Split(s, "\n")
	cleaned := make([]string, 0, len(lines))
	for _, line := range lines {
		cleaned = append(cleaned, strings.TrimSpace(line))
	}
	return strings.TrimSpace(reMultiBlank.ReplaceAllString(strings.Join(cleaned, "\n"), "\n\n"))
}

func extractBodyAndAttachments(part gmailRawPart) (plainText, htmlText string, attachments []object) {
	if part.Filename != "" {
		att := object{
			"filename": part.Filename,
			"mimeType": part.MimeType,
			"size":     part.Body.Size,
		}
		if part.Body.AttachmentID != "" {
			att["attachmentId"] = part.Body.AttachmentID
		}
		attachments = append(attachments, att)
	}
	if len(part.Parts) == 0 {
		switch {
		case strings.HasPrefix(strings.ToLower(part.MimeType), "text/plain") && part.Filename == "":
			plainText = decodeBase64URL(part.Body.Data)
		case strings.HasPrefix(strings.ToLower(part.MimeType), "text/html") && part.Filename == "":
			htmlText = decodeBase64URL(part.Body.Data)
		}
		return plainText, htmlText, attachments
	}
	var plains, htmls []string
	for _, child := range part.Parts {
		p, h, att := extractBodyAndAttachments(child)
		if p != "" {
			plains = append(plains, p)
		}
		if h != "" {
			htmls = append(htmls, h)
		}
		attachments = append(attachments, att...)
	}
	return strings.Join(plains, "\n"), strings.Join(htmls, "\n"), attachments
}

func collectAttachmentParts(part gmailRawPart) []gmailRawPart {
	var out []gmailRawPart
	if part.Filename != "" && (part.Body.AttachmentID != "" || part.Body.Data != "") {
		out = append(out, part)
	}
	for _, child := range part.Parts {
		out = append(out, collectAttachmentParts(child)...)
	}
	return out
}

func formatGmailMessage(m gmailRawMessage, maxBody int) object {
	plain, htmlBody, attachments := extractBodyAndAttachments(m.Payload)
	body := strings.TrimSpace(plain)
	if body == "" && htmlBody != "" {
		body = stripHTMLToText(htmlBody)
	}
	truncated := false
	if maxBody > 0 {
		if runes := []rune(body); len(runes) > maxBody {
			body = string(runes[:maxBody]) + "…"
			truncated = true
		}
	}
	out := object{
		"id":       m.ID,
		"threadId": m.ThreadID,
		"from":     headerValue(m.Payload.Headers, "From"),
		"to":       headerValue(m.Payload.Headers, "To"),
		"subject":  headerValue(m.Payload.Headers, "Subject"),
		"date":     headerValue(m.Payload.Headers, "Date"),
		"snippet":  html.UnescapeString(m.Snippet),
		"labelIds": m.LabelIDs,
		"body":     body,
	}
	if cc := headerValue(m.Payload.Headers, "Cc"); cc != "" {
		out["cc"] = cc
	}
	if msgID := headerValue(m.Payload.Headers, "Message-ID"); msgID != "" {
		out["rfcMessageId"] = msgID
	}
	if len(attachments) > 0 {
		out["attachments"] = attachments
	}
	if truncated {
		out["bodyTruncated"] = true
	}
	return out
}

func (s *workspaceMCPServer) toolSearchThreads(ctx context.Context, args map[string]any) (any, error) {
	pageSize := argInt(args, 10, "pageSize", "maxResults")
	if pageSize < 1 {
		pageSize = 1
	}
	if pageSize > 50 {
		pageSize = 50
	}
	q := url.Values{"maxResults": {fmt.Sprintf("%d", pageSize)}}
	if query := argString(args, "query", "q"); query != "" {
		q.Set("q", query)
	}
	if pageToken := argString(args, "pageToken"); pageToken != "" {
		q.Set("pageToken", pageToken)
	}
	if argBool(args, "includeSpamTrash") {
		q.Set("includeSpamTrash", "true")
	}

	var listResp struct {
		Threads []struct {
			ID      string `json:"id"`
			Snippet string `json:"snippet"`
		} `json:"threads"`
		NextPageToken      string `json:"nextPageToken"`
		ResultSizeEstimate int    `json:"resultSizeEstimate"`
	}
	if err := s.apiDo(ctx, http.MethodGet, "/threads", q, nil, &listResp); err != nil {
		return nil, err
	}
	results := make([]object, len(listResp.Threads))
	sem := make(chan struct{}, 5)
	var wg sync.WaitGroup
	for i, t := range listResp.Threads {
		wg.Add(1)
		go func(idx int, threadID, fallbackSnippet string) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()

			metaQ := url.Values{
				"format":          {"metadata"},
				"metadataHeaders": {"From", "To", "Subject", "Date"},
			}
			var full gmailRawThread
			if err := s.apiDo(ctx, http.MethodGet, "/threads/"+url.PathEscape(threadID), metaQ, nil, &full); err != nil {
				results[idx] = object{"id": threadID, "snippet": html.UnescapeString(fallbackSnippet)}
				return
			}
			summary := object{
				"id":           full.ID,
				"messageCount": len(full.Messages),
				"snippet":      html.UnescapeString(fallbackSnippet),
			}
			if len(full.Messages) > 0 {
				latest := full.Messages[len(full.Messages)-1]
				first := full.Messages[0]
				subj := headerValue(latest.Payload.Headers, "Subject")
				if subj == "" {
					subj = headerValue(first.Payload.Headers, "Subject")
				}
				summary["subject"] = subj
				summary["from"] = headerValue(latest.Payload.Headers, "From")
				summary["to"] = headerValue(latest.Payload.Headers, "To")
				summary["date"] = headerValue(latest.Payload.Headers, "Date")
				summary["latestMessageId"] = latest.ID
				summary["labelIds"] = latest.LabelIDs
				if latest.Snippet != "" {
					summary["snippet"] = html.UnescapeString(latest.Snippet)
				}
			}
			results[idx] = summary
		}(i, t.ID, t.Snippet)
	}
	wg.Wait()

	out := object{"threads": results, "resultSizeEstimate": listResp.ResultSizeEstimate}
	if listResp.NextPageToken != "" {
		out["nextPageToken"] = listResp.NextPageToken
	}
	return out, nil
}

func (s *workspaceMCPServer) toolGetThread(ctx context.Context, args map[string]any) (any, error) {
	id := argString(args, "threadId", "id")
	if id == "" {
		return nil, errors.New("missing required parameter: threadId")
	}
	maxBody := argInt(args, gmailDefaultMaxBody, "maxBodyChars")
	var full gmailRawThread
	if err := s.apiDo(ctx, http.MethodGet, "/threads/"+url.PathEscape(id), url.Values{"format": {"full"}}, nil, &full); err != nil {
		return nil, err
	}
	msgs := make([]object, 0, len(full.Messages))
	for _, m := range full.Messages {
		msgs = append(msgs, formatGmailMessage(m, maxBody))
	}
	return object{"id": full.ID, "messages": msgs}, nil
}

func (s *workspaceMCPServer) toolGetMessage(ctx context.Context, args map[string]any) (any, error) {
	id := argString(args, "messageId", "id")
	if id == "" {
		return nil, errors.New("missing required parameter: messageId")
	}
	maxBody := argInt(args, gmailDefaultMaxBody, "maxBodyChars")
	var full gmailRawMessage
	if err := s.apiDo(ctx, http.MethodGet, "/messages/"+url.PathEscape(id), url.Values{"format": {"full"}}, nil, &full); err != nil {
		return nil, err
	}
	return formatGmailMessage(full, maxBody), nil
}

func attachmentCacheDir() (string, error) {
	if custom := strings.TrimSpace(os.Getenv("QUICKSHELL_WORKSPACE_MCP_ATTACH_DIR")); custom != "" {
		return custom, os.MkdirAll(custom, 0700)
	}
	cacheDir := os.Getenv("XDG_CACHE_HOME")
	if cacheDir == "" {
		home, err := os.UserHomeDir()
		if err != nil || home == "" {
			return "", errors.New("cannot resolve cache directory for attachments")
		}
		cacheDir = filepath.Join(home, ".cache")
	}
	dir := filepath.Join(cacheDir, "quickshell-workspace-mcp", "attachments")
	return dir, os.MkdirAll(dir, 0700)
}

func sanitizeAttachmentFilename(name string) string {
	base := filepath.Base(strings.ReplaceAll(strings.TrimSpace(name), "\\", "/"))
	base = strings.NewReplacer("\x00", "", "\r", "", "\n", "", "..", "_").Replace(base)
	if base == "" || base == "." || base == "/" {
		return "attachment.bin"
	}
	return base
}

func (s *workspaceMCPServer) toolDownloadAttachment(ctx context.Context, args map[string]any) (any, error) {
	msgID := argString(args, "messageId")
	attID := argString(args, "attachmentId")
	if msgID == "" || attID == "" {
		return nil, errors.New("missing required parameters: messageId, attachmentId")
	}
	filename := argString(args, "filename")
	mimeType := ""
	if filename == "" {
		var full gmailRawMessage
		if err := s.apiDo(ctx, http.MethodGet, "/messages/"+url.PathEscape(msgID), url.Values{"format": {"full"}}, nil, &full); err == nil {
			for _, part := range collectAttachmentParts(full.Payload) {
				if part.Body.AttachmentID == attID {
					filename = part.Filename
					mimeType = part.MimeType
					break
				}
			}
		}
	}
	var resp struct {
		Size int    `json:"size"`
		Data string `json:"data"`
	}
	if err := s.apiDo(ctx, http.MethodGet, "/messages/"+url.PathEscape(msgID)+"/attachments/"+url.PathEscape(attID), nil, nil, &resp); err != nil {
		return nil, err
	}
	data, err := decodeBase64URLBytes(resp.Data)
	if err != nil {
		return nil, fmt.Errorf("failed to decode attachment data: %w", err)
	}
	if mimeType == "" {
		if ext := filepath.Ext(filename); ext != "" {
			mimeType = mime.TypeByExtension(ext)
		}
		if mimeType == "" && len(data) > 0 {
			mimeType = http.DetectContentType(data)
		}
	}
	dir, err := attachmentCacheDir()
	if err != nil {
		return nil, err
	}
	safeName := sanitizeAttachmentFilename(filename)
	prefix := msgID
	if len(prefix) > 10 {
		prefix = prefix[:10]
	}
	prefix = sanitizeAttachmentFilename(prefix)
	destPath := filepath.Join(dir, prefix+"-"+safeName)
	if err := os.WriteFile(destPath, data, 0600); err != nil {
		return nil, fmt.Errorf("failed to save attachment: %w", err)
	}
	out := object{
		"path":     destPath,
		"filename": safeName,
		"mimeType": mimeType,
		"size":     len(data),
	}
	lowerMime := strings.ToLower(mimeType)
	isText := strings.HasPrefix(lowerMime, "text/") || strings.Contains(lowerMime, "json") || strings.Contains(lowerMime, "xml") || strings.Contains(lowerMime, "csv")
	if isText && len(data) > 0 && len(data) <= gmailTextPreviewLimit && utf8.Valid(data) {
		out["textPreview"] = string(data)
	}
	return out, nil
}

func (s *workspaceMCPServer) toolListLabels(ctx context.Context) (any, error) {
	var resp struct {
		Labels []struct {
			ID   string `json:"id"`
			Name string `json:"name"`
			Type string `json:"type"`
		} `json:"labels"`
	}
	if err := s.apiDo(ctx, http.MethodGet, "/labels", nil, nil, &resp); err != nil {
		return nil, err
	}
	labels := make([]object, 0, len(resp.Labels))
	for _, l := range resp.Labels {
		labels = append(labels, object{"id": l.ID, "name": l.Name, "type": l.Type})
	}
	return object{"labels": labels}, nil
}

func (s *workspaceMCPServer) toolCreateLabel(ctx context.Context, args map[string]any) (any, error) {
	name := argString(args, "name")
	if name == "" {
		return nil, errors.New("missing required parameter: name")
	}
	body := object{"name": name}
	if v := argString(args, "labelListVisibility"); v != "" {
		body["labelListVisibility"] = v
	}
	if v := argString(args, "messageListVisibility"); v != "" {
		body["messageListVisibility"] = v
	}
	if tc, bc := argString(args, "textColor"), argString(args, "backgroundColor"); tc != "" || bc != "" {
		color := object{}
		if tc != "" {
			color["textColor"] = tc
		}
		if bc != "" {
			color["backgroundColor"] = bc
		}
		body["color"] = color
	}
	var resp object
	if err := s.apiDo(ctx, http.MethodPost, "/labels", nil, body, &resp); err != nil {
		return nil, err
	}
	return resp, nil
}

func (s *workspaceMCPServer) toolUpdateLabel(ctx context.Context, args map[string]any) (any, error) {
	id := argString(args, "labelId", "id")
	if id == "" {
		return nil, errors.New("missing required parameter: labelId")
	}
	body := object{}
	if v := argString(args, "name"); v != "" {
		body["name"] = v
	}
	if v := argString(args, "labelListVisibility"); v != "" {
		body["labelListVisibility"] = v
	}
	if v := argString(args, "messageListVisibility"); v != "" {
		body["messageListVisibility"] = v
	}
	if tc, bc := argString(args, "textColor"), argString(args, "backgroundColor"); tc != "" || bc != "" {
		color := object{}
		if tc != "" {
			color["textColor"] = tc
		}
		if bc != "" {
			color["backgroundColor"] = bc
		}
		body["color"] = color
	}
	if len(body) == 0 {
		return nil, errors.New("no label fields provided to update")
	}
	var resp object
	if err := s.apiDo(ctx, http.MethodPatch, "/labels/"+url.PathEscape(id), nil, body, &resp); err != nil {
		return nil, err
	}
	return resp, nil
}

func (s *workspaceMCPServer) toolListDrafts(ctx context.Context, args map[string]any) (any, error) {
	pageSize := argInt(args, 10, "pageSize", "maxResults")
	if pageSize < 1 {
		pageSize = 1
	}
	if pageSize > 50 {
		pageSize = 50
	}
	q := url.Values{"maxResults": {fmt.Sprintf("%d", pageSize)}}
	if query := argString(args, "query", "q"); query != "" {
		q.Set("q", query)
	}
	if pageToken := argString(args, "pageToken"); pageToken != "" {
		q.Set("pageToken", pageToken)
	}
	var listResp struct {
		Drafts []struct {
			ID string `json:"id"`
		} `json:"drafts"`
		NextPageToken string `json:"nextPageToken"`
	}
	if err := s.apiDo(ctx, http.MethodGet, "/drafts", q, nil, &listResp); err != nil {
		return nil, err
	}
	items := make([]object, len(listResp.Drafts))
	sem := make(chan struct{}, 5)
	var wg sync.WaitGroup
	for i, d := range listResp.Drafts {
		wg.Add(1)
		go func(idx int, draftID string) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			var raw struct {
				ID      string          `json:"id"`
				Message gmailRawMessage `json:"message"`
			}
			if err := s.apiDo(ctx, http.MethodGet, "/drafts/"+url.PathEscape(draftID), url.Values{"format": {"metadata"}}, nil, &raw); err != nil {
				items[idx] = object{"id": draftID}
				return
			}
			items[idx] = object{
				"id":       raw.ID,
				"threadId": raw.Message.ThreadID,
				"to":       headerValue(raw.Message.Payload.Headers, "To"),
				"subject":  headerValue(raw.Message.Payload.Headers, "Subject"),
				"snippet":  html.UnescapeString(raw.Message.Snippet),
			}
		}(i, d.ID)
	}
	wg.Wait()
	out := object{"drafts": items}
	if listResp.NextPageToken != "" {
		out["nextPageToken"] = listResp.NextPageToken
	}
	return out, nil
}

func (s *workspaceMCPServer) toolGetDraft(ctx context.Context, args map[string]any) (any, error) {
	id := argString(args, "draftId", "id")
	if id == "" {
		return nil, errors.New("missing required parameter: draftId")
	}
	var raw struct {
		ID      string          `json:"id"`
		Message gmailRawMessage `json:"message"`
	}
	if err := s.apiDo(ctx, http.MethodGet, "/drafts/"+url.PathEscape(id), url.Values{"format": {"full"}}, nil, &raw); err != nil {
		return nil, err
	}
	return object{"id": raw.ID, "message": formatGmailMessage(raw.Message, gmailDefaultMaxBody)}, nil
}

func cleanHeaderVal(v string) string {
	return strings.TrimSpace(strings.NewReplacer("\r", " ", "\n", " ").Replace(v))
}

func randomBoundary(prefix string) string {
	var b [12]byte
	_, _ = rand.Read(b[:])
	return prefix + "_" + hex.EncodeToString(b[:])
}

func wrapBase64(data []byte) string {
	encoded := base64.StdEncoding.EncodeToString(data)
	if len(encoded) <= 76 {
		return encoded
	}
	var out strings.Builder
	out.Grow(len(encoded) + len(encoded)/38)
	for i := 0; i < len(encoded); i += 76 {
		end := i + 76
		if end > len(encoded) {
			end = len(encoded)
		}
		if i > 0 {
			out.WriteString("\r\n")
		}
		out.WriteString(encoded[i:end])
	}
	return out.String()
}

func expandLocalPath(raw string) string {
	p := strings.TrimSpace(raw)
	if strings.HasPrefix(p, "~/") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			p = filepath.Join(home, p[2:])
		}
	}
	return filepath.Clean(p)
}

func loadLocalAttachments(paths []string) ([]mimeAttachment, error) {
	if len(paths) == 0 {
		return nil, nil
	}
	var out []mimeAttachment
	var total int64
	for _, raw := range paths {
		p := expandLocalPath(raw)
		info, err := os.Stat(p)
		if err != nil {
			return nil, fmt.Errorf("cannot read attachment %q: %w", raw, err)
		}
		if info.IsDir() {
			return nil, fmt.Errorf("attachment %q is a directory, expected a file", raw)
		}
		total += info.Size()
		if total > gmailMaxAttachBytes {
			return nil, fmt.Errorf("combined attachment size exceeds Gmail's 25 MB limit")
		}
		data, err := os.ReadFile(p)
		if err != nil {
			return nil, fmt.Errorf("cannot read attachment %q: %w", raw, err)
		}
		name := filepath.Base(p)
		mt := mime.TypeByExtension(filepath.Ext(name))
		if mt == "" {
			mt = http.DetectContentType(data)
		}
		out = append(out, mimeAttachment{
			Filename: name,
			MimeType: mt,
			Data:     data,
		})
	}
	return out, nil
}

func composeMIMEMessage(headers []string, plainBody, htmlBody string, attachments []mimeAttachment) string {
	var buf bytes.Buffer
	for _, h := range headers {
		buf.WriteString(h)
		buf.WriteString("\r\n")
	}
	buf.WriteString("MIME-Version: 1.0\r\n")

	writeBodyPart := func(w *bytes.Buffer) {
		switch {
		case htmlBody != "" && plainBody != "":
			alt := randomBoundary("alt")
			w.WriteString("Content-Type: multipart/alternative; boundary=\"" + alt + "\"\r\n\r\n")
			w.WriteString("--" + alt + "\r\n")
			w.WriteString("Content-Type: text/plain; charset=\"UTF-8\"\r\n")
			w.WriteString("Content-Transfer-Encoding: base64\r\n\r\n")
			w.WriteString(wrapBase64([]byte(plainBody)) + "\r\n")
			w.WriteString("--" + alt + "\r\n")
			w.WriteString("Content-Type: text/html; charset=\"UTF-8\"\r\n")
			w.WriteString("Content-Transfer-Encoding: base64\r\n\r\n")
			w.WriteString(wrapBase64([]byte(htmlBody)) + "\r\n")
			w.WriteString("--" + alt + "--\r\n")
		case htmlBody != "":
			alt := randomBoundary("alt")
			fallback := stripHTMLToText(htmlBody)
			w.WriteString("Content-Type: multipart/alternative; boundary=\"" + alt + "\"\r\n\r\n")
			w.WriteString("--" + alt + "\r\n")
			w.WriteString("Content-Type: text/plain; charset=\"UTF-8\"\r\n")
			w.WriteString("Content-Transfer-Encoding: base64\r\n\r\n")
			w.WriteString(wrapBase64([]byte(fallback)) + "\r\n")
			w.WriteString("--" + alt + "\r\n")
			w.WriteString("Content-Type: text/html; charset=\"UTF-8\"\r\n")
			w.WriteString("Content-Transfer-Encoding: base64\r\n\r\n")
			w.WriteString(wrapBase64([]byte(htmlBody)) + "\r\n")
			w.WriteString("--" + alt + "--\r\n")
		default:
			w.WriteString("Content-Type: text/plain; charset=\"UTF-8\"\r\n\r\n")
			w.WriteString(plainBody)
		}
	}

	if len(attachments) == 0 {
		writeBodyPart(&buf)
		return buf.String()
	}

	mixed := randomBoundary("mix")
	buf.WriteString("Content-Type: multipart/mixed; boundary=\"" + mixed + "\"\r\n\r\n")
	buf.WriteString("--" + mixed + "\r\n")
	writeBodyPart(&buf)
	buf.WriteString("\r\n")
	for _, att := range attachments {
		mt := att.MimeType
		if mt == "" {
			mt = "application/octet-stream"
		}
		encName := mime.QEncoding.Encode("utf-8", sanitizeAttachmentFilename(att.Filename))
		buf.WriteString("--" + mixed + "\r\n")
		buf.WriteString(fmt.Sprintf("Content-Type: %s; name=\"%s\"\r\n", mt, encName))
		buf.WriteString("Content-Transfer-Encoding: base64\r\n")
		buf.WriteString(fmt.Sprintf("Content-Disposition: attachment; filename=\"%s\"\r\n\r\n", encName))
		buf.WriteString(wrapBase64(att.Data) + "\r\n")
	}
	buf.WriteString("--" + mixed + "--\r\n")
	return buf.String()
}

func (s *workspaceMCPServer) fetchPrimarySignature(ctx context.Context) (string, error) {
	var resp struct {
		SendAs []struct {
			SendAsEmail string `json:"sendAsEmail"`
			IsPrimary   bool   `json:"isPrimary"`
			IsDefault   bool   `json:"isDefault"`
			Signature   string `json:"signature"`
		} `json:"sendAs"`
	}
	if err := s.apiDo(ctx, http.MethodGet, "/settings/sendAs", nil, nil, &resp); err != nil {
		return "", err
	}
	for _, sa := range resp.SendAs {
		if sa.IsPrimary && strings.TrimSpace(sa.Signature) != "" {
			return sa.Signature, nil
		}
	}
	for _, sa := range resp.SendAs {
		if sa.IsDefault && strings.TrimSpace(sa.Signature) != "" {
			return sa.Signature, nil
		}
	}
	for _, sa := range resp.SendAs {
		if strings.TrimSpace(sa.Signature) != "" {
			return sa.Signature, nil
		}
	}
	return "", nil
}

func (s *workspaceMCPServer) buildMessagePayload(ctx context.Context, args map[string]any, extraAttachments []mimeAttachment) (object, error) {
	to := argStringSlice(args, "to")
	cc := argStringSlice(args, "cc")
	bcc := argStringSlice(args, "bcc")
	subject := cleanHeaderVal(argString(args, "subject"))
	plainBody, _ := args["body"].(string)
	htmlBody, _ := args["htmlBody"].(string)
	replyToID := argString(args, "replyToMessageId")
	threadID := argString(args, "replyThreadId", "threadId")

	var inReplyTo, references string
	if replyToID != "" {
		var orig gmailRawMessage
		metaQ := url.Values{
			"format":          {"metadata"},
			"metadataHeaders": {"Message-ID", "References", "Subject", "From", "Reply-To"},
		}
		if err := s.apiDo(ctx, http.MethodGet, "/messages/"+url.PathEscape(replyToID), metaQ, nil, &orig); err != nil {
			return nil, fmt.Errorf("cannot load replyToMessageId %s: %w", replyToID, err)
		}
		if orig.ThreadID != "" {
			threadID = orig.ThreadID
		}
		if rfcID := cleanHeaderVal(headerValue(orig.Payload.Headers, "Message-ID")); rfcID != "" {
			inReplyTo = rfcID
			prevRefs := cleanHeaderVal(headerValue(orig.Payload.Headers, "References"))
			if prevRefs != "" {
				references = prevRefs + " " + rfcID
			} else {
				references = rfcID
			}
		}
		if subject == "" {
			if origSubj := cleanHeaderVal(headerValue(orig.Payload.Headers, "Subject")); origSubj != "" {
				if strings.HasPrefix(strings.ToLower(origSubj), "re:") {
					subject = origSubj
				} else {
					subject = "Re: " + origSubj
				}
			}
		}
		if len(to) == 0 {
			replyTarget := cleanHeaderVal(headerValue(orig.Payload.Headers, "Reply-To"))
			if replyTarget == "" {
				replyTarget = cleanHeaderVal(headerValue(orig.Payload.Headers, "From"))
			}
			if replyTarget != "" {
				to = []string{replyTarget}
			}
		}
	}

	if argBool(args, "includeSignature") {
		if sig, err := s.fetchPrimarySignature(ctx); err == nil && sig != "" {
			if htmlBody != "" {
				htmlBody += "<br><div class=\"gmail_signature\">" + sig + "</div>"
			}
			if plainBody != "" || htmlBody == "" {
				plainSig := stripHTMLToText(sig)
				if plainSig != "" {
					if plainBody != "" {
						plainBody += "\n\n-- \n" + plainSig
					} else {
						plainBody = "-- \n" + plainSig
					}
				}
			}
		}
	}

	localAtts, err := loadLocalAttachments(argStringSlice(args, "attachments"))
	if err != nil {
		return nil, err
	}
	allAtts := append(append([]mimeAttachment{}, extraAttachments...), localAtts...)
	var combinedSize int64
	for _, a := range allAtts {
		combinedSize += int64(len(a.Data))
	}
	if combinedSize > gmailMaxAttachBytes {
		return nil, errors.New("combined attachment size exceeds Gmail's 25 MB limit")
	}

	var headers []string
	if len(to) > 0 {
		headers = append(headers, "To: "+cleanHeaderVal(strings.Join(to, ", ")))
	}
	if len(cc) > 0 {
		headers = append(headers, "Cc: "+cleanHeaderVal(strings.Join(cc, ", ")))
	}
	if len(bcc) > 0 {
		headers = append(headers, "Bcc: "+cleanHeaderVal(strings.Join(bcc, ", ")))
	}
	if subject != "" {
		headers = append(headers, "Subject: "+mime.QEncoding.Encode("utf-8", subject))
	}
	if inReplyTo != "" {
		headers = append(headers, "In-Reply-To: "+inReplyTo)
	}
	if references != "" {
		headers = append(headers, "References: "+references)
	}

	rawMIME := composeMIMEMessage(headers, plainBody, htmlBody, allAtts)
	msg := object{"raw": base64.RawURLEncoding.EncodeToString([]byte(rawMIME))}
	if threadID != "" {
		msg["threadId"] = threadID
	}
	return msg, nil
}

func (s *workspaceMCPServer) toolCreateDraft(ctx context.Context, args map[string]any) (any, error) {
	msg, err := s.buildMessagePayload(ctx, args, nil)
	if err != nil {
		return nil, err
	}
	var resp struct {
		ID      string `json:"id"`
		Message struct {
			ID       string `json:"id"`
			ThreadID string `json:"threadId"`
		} `json:"message"`
	}
	if err := s.apiDo(ctx, http.MethodPost, "/drafts", nil, object{"message": msg}, &resp); err != nil {
		return nil, err
	}
	return object{"id": resp.ID, "messageId": resp.Message.ID, "threadId": resp.Message.ThreadID}, nil
}

func (s *workspaceMCPServer) toolUpdateDraft(ctx context.Context, args map[string]any) (any, error) {
	id := argString(args, "draftId", "id")
	if id == "" {
		return nil, errors.New("missing required parameter: draftId")
	}
	merged := make(map[string]any, len(args))
	for k, v := range args {
		merged[k] = v
	}
	// Preserve omitted fields (merge semantics, matching Google Gmail MCP).
	_, hasBody := args["body"]
	_, hasHTML := args["htmlBody"]
	if len(argStringSlice(args, "to")) == 0 || argString(args, "subject") == "" || (!hasBody && !hasHTML) {
		var existing struct {
			ID      string          `json:"id"`
			Message gmailRawMessage `json:"message"`
		}
		if err := s.apiDo(ctx, http.MethodGet, "/drafts/"+url.PathEscape(id), url.Values{"format": {"full"}}, nil, &existing); err == nil {
			if len(argStringSlice(merged, "to")) == 0 {
				if v := headerValue(existing.Message.Payload.Headers, "To"); v != "" {
					merged["to"] = []string{v}
				}
			}
			if len(argStringSlice(merged, "cc")) == 0 {
				if v := headerValue(existing.Message.Payload.Headers, "Cc"); v != "" {
					merged["cc"] = []string{v}
				}
			}
			if len(argStringSlice(merged, "bcc")) == 0 {
				if v := headerValue(existing.Message.Payload.Headers, "Bcc"); v != "" {
					merged["bcc"] = []string{v}
				}
			}
			if argString(merged, "subject") == "" {
				if v := headerValue(existing.Message.Payload.Headers, "Subject"); v != "" {
					merged["subject"] = v
				}
			}
			if argString(merged, "replyThreadId", "threadId") == "" && existing.Message.ThreadID != "" {
				merged["replyThreadId"] = existing.Message.ThreadID
			}
			if !hasBody && !hasHTML {
				p, h, _ := extractBodyAndAttachments(existing.Message.Payload)
				if p != "" {
					merged["body"] = p
				}
				if h != "" {
					merged["htmlBody"] = h
				}
			}
		}
	}

	msg, err := s.buildMessagePayload(ctx, merged, nil)
	if err != nil {
		return nil, err
	}
	var resp struct {
		ID      string `json:"id"`
		Message struct {
			ID       string `json:"id"`
			ThreadID string `json:"threadId"`
		} `json:"message"`
	}
	if err := s.apiDo(ctx, http.MethodPut, "/drafts/"+url.PathEscape(id), nil, object{"message": msg}, &resp); err != nil {
		return nil, err
	}
	return object{"id": resp.ID, "messageId": resp.Message.ID, "threadId": resp.Message.ThreadID}, nil
}

func (s *workspaceMCPServer) toolModifyThreadLabels(ctx context.Context, args map[string]any) (any, error) {
	id := argString(args, "threadId", "id")
	if id == "" {
		return nil, errors.New("missing required parameter: threadId")
	}
	add := argStringSlice(args, "addLabelIds")
	rem := argStringSlice(args, "removeLabelIds")
	if len(add) == 0 && len(rem) == 0 {
		return nil, errors.New("provide at least one of addLabelIds or removeLabelIds")
	}
	payload := object{}
	if len(add) > 0 {
		payload["addLabelIds"] = add
	}
	if len(rem) > 0 {
		payload["removeLabelIds"] = rem
	}
	var resp object
	if err := s.apiDo(ctx, http.MethodPost, "/threads/"+url.PathEscape(id)+"/modify", nil, payload, &resp); err != nil {
		return nil, err
	}
	return object{"id": id, "ok": true}, nil
}

func (s *workspaceMCPServer) toolModifyMessageLabels(ctx context.Context, args map[string]any) (any, error) {
	id := argString(args, "messageId", "id")
	if id == "" {
		return nil, errors.New("missing required parameter: messageId")
	}
	add := argStringSlice(args, "addLabelIds")
	rem := argStringSlice(args, "removeLabelIds")
	if len(add) == 0 && len(rem) == 0 {
		return nil, errors.New("provide at least one of addLabelIds or removeLabelIds")
	}
	payload := object{}
	if len(add) > 0 {
		payload["addLabelIds"] = add
	}
	if len(rem) > 0 {
		payload["removeLabelIds"] = rem
	}
	var resp object
	if err := s.apiDo(ctx, http.MethodPost, "/messages/"+url.PathEscape(id)+"/modify", nil, payload, &resp); err != nil {
		return nil, err
	}
	return object{"id": id, "ok": true}, nil
}

func (s *workspaceMCPServer) toolTrashThread(ctx context.Context, args map[string]any, trash bool) (any, error) {
	id := argString(args, "threadId", "id")
	if id == "" {
		return nil, errors.New("missing required parameter: threadId")
	}
	action := "/untrash"
	if trash {
		action = "/trash"
	}
	if err := s.apiDo(ctx, http.MethodPost, "/threads/"+url.PathEscape(id)+action, nil, nil, nil); err != nil {
		return nil, err
	}
	return object{"id": id, "trashed": trash}, nil
}

func (s *workspaceMCPServer) toolTrashMessage(ctx context.Context, args map[string]any, trash bool) (any, error) {
	id := argString(args, "messageId", "id")
	if id == "" {
		return nil, errors.New("missing required parameter: messageId")
	}
	action := "/untrash"
	if trash {
		action = "/trash"
	}
	if err := s.apiDo(ctx, http.MethodPost, "/messages/"+url.PathEscape(id)+action, nil, nil, nil); err != nil {
		return nil, err
	}
	return object{"id": id, "trashed": trash}, nil
}

func (s *workspaceMCPServer) toolMarkSpam(ctx context.Context, args map[string]any) (any, error) {
	threadID := argString(args, "threadId")
	msgID := argString(args, "messageId")
	if threadID == "" && msgID == "" {
		return nil, errors.New("missing required parameter: threadId or messageId")
	}
	spam := true
	if v, ok := args["spam"].(bool); ok {
		spam = v
	}
	payload := object{"addLabelIds": []string{"SPAM"}, "removeLabelIds": []string{"INBOX"}}
	if !spam {
		payload = object{"removeLabelIds": []string{"SPAM"}, "addLabelIds": []string{"INBOX"}}
	}
	if threadID != "" {
		if err := s.apiDo(ctx, http.MethodPost, "/threads/"+url.PathEscape(threadID)+"/modify", nil, payload, nil); err != nil {
			return nil, err
		}
		return object{"threadId": threadID, "spam": spam}, nil
	}
	if err := s.apiDo(ctx, http.MethodPost, "/messages/"+url.PathEscape(msgID)+"/modify", nil, payload, nil); err != nil {
		return nil, err
	}
	return object{"messageId": msgID, "spam": spam}, nil
}

func (s *workspaceMCPServer) toolSendMessage(ctx context.Context, args map[string]any) (any, error) {
	if draftID := argString(args, "draftId"); draftID != "" {
		var resp struct {
			ID       string `json:"id"`
			ThreadID string `json:"threadId"`
		}
		if err := s.apiDo(ctx, http.MethodPost, "/drafts/send", nil, object{"id": draftID}, &resp); err != nil {
			return nil, err
		}
		return object{"id": resp.ID, "threadId": resp.ThreadID, "sent": true}, nil
	}
	if len(argStringSlice(args, "to")) == 0 && argString(args, "replyToMessageId") == "" {
		return nil, errors.New("missing required parameter: to (or draftId / replyToMessageId)")
	}
	msg, err := s.buildMessagePayload(ctx, args, nil)
	if err != nil {
		return nil, err
	}
	var resp struct {
		ID       string `json:"id"`
		ThreadID string `json:"threadId"`
	}
	if err := s.apiDo(ctx, http.MethodPost, "/messages/send", nil, msg, &resp); err != nil {
		return nil, err
	}
	return object{"id": resp.ID, "threadId": resp.ThreadID, "sent": true}, nil
}

func parseEmailAddresses(raw string) []*mail.Address {
	if strings.TrimSpace(raw) == "" {
		return nil
	}
	list, err := mail.ParseAddressList(raw)
	if err != nil {
		if single, err2 := mail.ParseAddress(raw); err2 == nil {
			return []*mail.Address{single}
		}
		return nil
	}
	return list
}

func (s *workspaceMCPServer) toolReply(ctx context.Context, args map[string]any) (any, error) {
	msgID := argString(args, "messageId", "replyToMessageId")
	if msgID == "" {
		return nil, errors.New("missing required parameter: messageId")
	}
	merged := make(map[string]any, len(args)+2)
	for k, v := range args {
		merged[k] = v
	}
	merged["replyToMessageId"] = msgID

	if argBool(args, "replyAll") {
		var orig gmailRawMessage
		metaQ := url.Values{
			"format":          {"metadata"},
			"metadataHeaders": {"From", "Reply-To", "To", "Cc"},
		}
		if err := s.apiDo(ctx, http.MethodGet, "/messages/"+url.PathEscape(msgID), metaQ, nil, &orig); err != nil {
			return nil, err
		}
		var profile struct {
			EmailAddress string `json:"emailAddress"`
		}
		_ = s.apiDo(ctx, http.MethodGet, "/profile", nil, nil, &profile)
		selfEmail := strings.ToLower(strings.TrimSpace(profile.EmailAddress))

		primary := headerValue(orig.Payload.Headers, "Reply-To")
		if primary == "" {
			primary = headerValue(orig.Payload.Headers, "From")
		}
		seen := map[string]bool{}
		if selfEmail != "" {
			seen[selfEmail] = true
		}
		var toList []string
		for _, a := range parseEmailAddresses(primary) {
			low := strings.ToLower(a.Address)
			if !seen[low] {
				seen[low] = true
				toList = append(toList, a.String())
			}
		}
		if len(toList) == 0 && primary != "" {
			toList = []string{cleanHeaderVal(primary)}
		}
		ccList := append([]string{}, argStringSlice(args, "cc")...)
		for _, a := range parseEmailAddresses(strings.Join(ccList, ", ")) {
			seen[strings.ToLower(a.Address)] = true
		}
		for _, hdr := range []string{"To", "Cc"} {
			for _, a := range parseEmailAddresses(headerValue(orig.Payload.Headers, hdr)) {
				low := strings.ToLower(a.Address)
				if !seen[low] {
					seen[low] = true
					ccList = append(ccList, a.String())
				}
			}
		}
		if len(toList) > 0 {
			merged["to"] = toList
		}
		if len(ccList) > 0 {
			merged["cc"] = ccList
		}
	}

	return s.toolSendMessage(ctx, merged)
}

func (s *workspaceMCPServer) toolForward(ctx context.Context, args map[string]any) (any, error) {
	msgID := argString(args, "messageId")
	to := argStringSlice(args, "to")
	if msgID == "" || len(to) == 0 {
		return nil, errors.New("missing required parameters: messageId, to")
	}
	var orig gmailRawMessage
	if err := s.apiDo(ctx, http.MethodGet, "/messages/"+url.PathEscape(msgID), url.Values{"format": {"full"}}, nil, &orig); err != nil {
		return nil, err
	}
	origFrom := headerValue(orig.Payload.Headers, "From")
	origDate := headerValue(orig.Payload.Headers, "Date")
	origSubj := headerValue(orig.Payload.Headers, "Subject")
	origTo := headerValue(orig.Payload.Headers, "To")

	subj := origSubj
	if !strings.HasPrefix(strings.ToLower(strings.TrimSpace(subj)), "fwd:") {
		subj = "Fwd: " + subj
	}

	origPlain, origHTML, _ := extractBodyAndAttachments(orig.Payload)
	if strings.TrimSpace(origPlain) == "" && origHTML != "" {
		origPlain = stripHTMLToText(origHTML)
	}
	introPlain, _ := args["body"].(string)
	introHTML, _ := args["htmlBody"].(string)

	fwdHeader := fmt.Sprintf("---------- Forwarded message ---------\nFrom: %s\nDate: %s\nSubject: %s\nTo: %s\n\n", origFrom, origDate, origSubj, origTo)
	fullPlain := fwdHeader + origPlain
	if strings.TrimSpace(introPlain) != "" {
		fullPlain = introPlain + "\n\n" + fullPlain
	}

	fullHTML := ""
	if introHTML != "" || origHTML != "" {
		hdrHTML := fmt.Sprintf("<div class=\"gmail_quote\"><p>---------- Forwarded message ---------<br>From: %s<br>Date: %s<br>Subject: %s<br>To: %s</p>",
			html.EscapeString(origFrom), html.EscapeString(origDate), html.EscapeString(origSubj), html.EscapeString(origTo))
		bodySection := origHTML
		if bodySection == "" {
			bodySection = "<pre>" + html.EscapeString(origPlain) + "</pre>"
		}
		prefixHTML := introHTML
		if prefixHTML == "" && strings.TrimSpace(introPlain) != "" {
			prefixHTML = "<p>" + strings.ReplaceAll(html.EscapeString(introPlain), "\n", "<br>") + "</p>"
		}
		fullHTML = prefixHTML + hdrHTML + bodySection + "</div>"
	}

	includeAtts := true
	if v, ok := args["includeAttachments"].(bool); ok {
		includeAtts = v
	}
	var origAtts []mimeAttachment
	if includeAtts {
		for _, part := range collectAttachmentParts(orig.Payload) {
			var rawData []byte
			if part.Body.Data != "" {
				rawData, _ = decodeBase64URLBytes(part.Body.Data)
			} else if part.Body.AttachmentID != "" {
				var attResp struct {
					Data string `json:"data"`
				}
				if err := s.apiDo(ctx, http.MethodGet, "/messages/"+url.PathEscape(msgID)+"/attachments/"+url.PathEscape(part.Body.AttachmentID), nil, nil, &attResp); err != nil {
					return nil, fmt.Errorf("failed to fetch original attachment %q: %w", part.Filename, err)
				}
				rawData, _ = decodeBase64URLBytes(attResp.Data)
			}
			if len(rawData) > 0 {
				origAtts = append(origAtts, mimeAttachment{
					Filename: part.Filename,
					MimeType: part.MimeType,
					Data:     rawData,
				})
			}
		}
	}

	fwdArgs := map[string]any{
		"to":               to,
		"cc":               argStringSlice(args, "cc"),
		"bcc":              argStringSlice(args, "bcc"),
		"subject":          subj,
		"body":             fullPlain,
		"attachments":      argStringSlice(args, "attachments"),
		"includeSignature": argBool(args, "includeSignature"),
	}
	if fullHTML != "" {
		fwdArgs["htmlBody"] = fullHTML
	}
	msg, err := s.buildMessagePayload(ctx, fwdArgs, origAtts)
	if err != nil {
		return nil, err
	}
	var resp struct {
		ID       string `json:"id"`
		ThreadID string `json:"threadId"`
	}
	if err := s.apiDo(ctx, http.MethodPost, "/messages/send", nil, msg, &resp); err != nil {
		return nil, err
	}
	return object{"id": resp.ID, "threadId": resp.ThreadID, "forwarded": true, "attachmentsIncluded": len(origAtts)}, nil
}

func (s *workspaceMCPServer) toolListFilters(ctx context.Context) (any, error) {
	var resp struct {
		Filter []object `json:"filter"`
	}
	if err := s.apiDo(ctx, http.MethodGet, "/settings/filters", nil, nil, &resp); err != nil {
		return nil, err
	}
	if resp.Filter == nil {
		resp.Filter = []object{}
	}
	return object{"filters": resp.Filter}, nil
}

func (s *workspaceMCPServer) toolCreateFilter(ctx context.Context, args map[string]any) (any, error) {
	criteria := object{}
	for _, field := range []string{"from", "to", "subject", "query", "negatedQuery"} {
		if v := argString(args, field); v != "" {
			criteria[field] = v
		}
	}
	if v, ok := args["hasAttachment"].(bool); ok && v {
		criteria["hasAttachment"] = true
	}
	if len(criteria) == 0 {
		return nil, errors.New("provide at least one filter criteria (from, to, subject, query, negatedQuery, hasAttachment)")
	}
	action := object{}
	if add := argStringSlice(args, "addLabelIds"); len(add) > 0 {
		action["addLabelIds"] = add
	}
	if rem := argStringSlice(args, "removeLabelIds"); len(rem) > 0 {
		action["removeLabelIds"] = rem
	}
	if fwd := argString(args, "forward"); fwd != "" {
		action["forward"] = fwd
	}
	if len(action) == 0 {
		return nil, errors.New("provide at least one filter action (addLabelIds, removeLabelIds, forward)")
	}
	var resp object
	if err := s.apiDo(ctx, http.MethodPost, "/settings/filters", nil, object{"criteria": criteria, "action": action}, &resp); err != nil {
		return nil, err
	}
	return resp, nil
}

func (s *workspaceMCPServer) toolDeleteFilter(ctx context.Context, args map[string]any) (any, error) {
	id := argString(args, "filterId", "id")
	if id == "" {
		return nil, errors.New("missing required parameter: filterId")
	}
	if err := s.apiDo(ctx, http.MethodDelete, "/settings/filters/"+url.PathEscape(id), nil, nil, nil); err != nil {
		return nil, err
	}
	return object{"id": id, "deleted": true}, nil
}
