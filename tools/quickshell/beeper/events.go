package main

import (
	"context"
	"encoding/json"
	"fmt"
	"html"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"

	beeper "github.com/beeper/desktop-api-go/v6"
	"github.com/godbus/dbus/v5"
	"github.com/gorilla/websocket"
)

type event struct {
	Type    string   `json:"type"`
	Seq     int64    `json:"seq"`
	ChatID  string   `json:"chatID"`
	IDs     []string `json:"ids"`
	Entries []object `json:"entries"`
}

func textField(m object, key string) string { v, _ := m[key].(string); return v }
func boolField(m object, key string) bool   { v, _ := m[key].(bool); return v }
func mapField(m object, key string) object  { v, _ := m[key].(map[string]any); return v }
func dateField(m object, key string) time.Time {
	value := textField(m, key)
	if value == "" {
		return time.Time{}
	}
	t, _ := time.Parse(time.RFC3339Nano, value)
	return t
}
func (b *backend) runStream(ctx context.Context, c *beeper.Client, token string) {
	backoff := time.Second
	first := true
	lastConnected := time.Now()
	for ctx.Err() == nil {
		var accounts json.RawMessage
		probeCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
		err := c.Get(probeCtx, "v1/accounts", nil, &accounts)
		cancel()
		if err == nil {
			u, _ := url.Parse(b.baseURL)
			if u.Scheme == "https" {
				u.Scheme = "wss"
			} else {
				u.Scheme = "ws"
			}
			u.Path = strings.TrimRight(u.Path, "/") + "/v1/ws"
			conn, response, dialErr := (&websocket.Dialer{HandshakeTimeout: 10 * time.Second}).DialContext(ctx, u.String(), http.Header{"Authorization": []string{"Bearer " + token}})
			err = dialErr
			if dialErr != nil && response != nil {
				if response.Body != nil {
					response.Body.Close()
				}
				if response.StatusCode == http.StatusUnauthorized || response.StatusCode == http.StatusForbidden {
					err = fail("unauthorized", "Beeper rejected access with the saved token.")
				}
			}
			if err == nil {
				connectedAt := time.Now()
				conn.SetReadLimit(8 * 1024 * 1024)
				_ = conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
				err = conn.WriteJSON(object{"type": "subscriptions.set", "requestID": "quickshell", "chatIDs": []string{"*"}})
				if err == nil {
					if syncErr := b.resync(ctx, c, !first, lastConnected); syncErr != nil {
						b.emit("warning", object{"message": "Synchronization failed. Updates will be retried."})
					} else {
						lastConnected = connectedAt
					}
					if ctx.Err() == nil {
						b.statusForContext(ctx, "connected", "Connected to Beeper")
					}
					first = false
					backoff = time.Second
					b.resumePending(ctx)
					err = b.consume(ctx, conn, connectedAt)
				}
				conn.Close()
			}
		}
		if ctx.Err() != nil {
			return
		}
		if err != nil && safeError(err).Code == "unauthorized" {
			b.statusForContext(ctx, "invalid-token", "Beeper rejected the saved token. Check the approved connection in Beeper.")
		} else {
			b.statusForContext(ctx, "offline", "Beeper is unavailable. Reconnecting automatically with your saved token…")
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff):
		}
		if backoff < 30*time.Second {
			backoff *= 2
			if backoff > 30*time.Second {
				backoff = 30 * time.Second
			}
		}
	}
}
func (b *backend) consume(ctx context.Context, conn *websocket.Conn, since time.Time) error {
	stop := make(chan struct{})
	defer close(stop)
	_ = conn.SetReadDeadline(time.Now().Add(75 * time.Second))
	conn.SetPongHandler(func(string) error { return conn.SetReadDeadline(time.Now().Add(75 * time.Second)) })
	go func() {
		ticker := time.NewTicker(30 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				conn.Close()
				return
			case <-stop:
				return
			case <-ticker.C:
				if err := conn.WriteControl(websocket.PingMessage, nil, time.Now().Add(5*time.Second)); err != nil {
					conn.Close()
					return
				}
			}
		}
	}()
	var seq int64
	for {
		var e event
		if err := conn.ReadJSON(&e); err != nil {
			return err
		}
		if e.Type == "error" {
			return fmt.Errorf("subscription rejected")
		}
		if e.Seq > 0 {
			if seq > 0 && e.Seq != seq+1 {
				if c, err := b.api(); err == nil {
					_ = b.resync(ctx, c, true, since)
				}
			}
			seq = e.Seq
		}
		switch e.Type {
		case "chat.upserted", "chat.deleted":
			if e.Type == "chat.deleted" {
				ids := e.IDs
				if len(ids) == 0 && e.ChatID != "" {
					ids = []string{e.ChatID}
				}
				b.emit("chatsDeleted", object{"ids": ids})
			}
			b.emit("chatsChanged", object{})
		case "message.upserted", "message.deleted":
			if e.Type == "message.deleted" {
				b.emit("messagesDeleted", object{"chatID": e.ChatID, "ids": e.IDs})
			}
			b.emit("messagesChanged", object{"chatID": e.ChatID})
			b.emit("chatsChanged", object{})
			if e.Type == "message.upserted" {
				b.considerMessages(ctx, e.ChatID, since, e.Entries...)
				if len(e.IDs) == 0 {
					continue
				}
				hydrated := make(map[string]bool, len(e.Entries))
				for _, m := range e.Entries {
					hydrated[textField(m, "id")] = true
				}
				for _, id := range e.IDs {
					if hydrated[id] {
						continue
					}
					hydrated[id] = true
					fetchCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
					m, err := b.getObject(fetchCtx, messagePath(e.ChatID, id))
					cancel()
					if err == nil {
						b.considerMessages(ctx, e.ChatID, since, m)
					}
				}
			}
		}
	}
}

// Each caller decodes only the fields it needs from the catalog.
func scanChats[T any](ctx context.Context, client *beeper.Client, visit func(T)) error {
	seenCursors := map[string]bool{}
	cursor := ""
	for {
		var page struct {
			Items        []T    `json:"items"`
			HasMore      bool   `json:"hasMore"`
			OldestCursor string `json:"oldestCursor"`
		}
		path := "v1/chats" + pageQuery(parameters{Cursor: cursor, Direction: "before"})
		if err := client.Get(ctx, path, nil, &page); err != nil {
			return err
		}
		for _, row := range page.Items {
			visit(row)
		}
		if !page.HasMore {
			return nil
		}
		cursor = page.OldestCursor
		if cursor == "" || seenCursors[cursor] {
			return fail("pagination", "Could not finish counting unread conversations.")
		}
		seenCursors[cursor] = true
	}
}

func (b *backend) resync(ctx context.Context, c *beeper.Client, summary bool, since time.Time) error {
	type chat struct {
		ID            string `json:"id"`
		UnreadCount   int    `json:"unreadCount"`
		IsMuted       bool   `json:"isMuted"`
		IsLowPriority bool   `json:"isLowPriority"`
		Snooze        object `json:"snooze"`
		Preview       struct {
			ID        string `json:"id"`
			Timestamp string `json:"timestamp"`
			IsSender  bool   `json:"isSender"`
			IsDeleted bool   `json:"isDeleted"`
		} `json:"preview"`
	}

	// Keep only the IDs and potential summary counts until the scan succeeds.
	// A failed page must not suppress arrivals on the next reconnect.
	previews := map[string]int{}
	err := scanChats(ctx, c, func(row chat) {
		m := row.Preview
		if m.ID == "" {
			return
		}
		key := row.ID + "\x00" + m.ID
		if _, exists := previews[key]; exists {
			return
		}
		previews[key] = 0
		if !summary || row.UnreadCount <= 0 || m.IsSender || m.IsDeleted || row.IsMuted || row.IsLowPriority {
			return
		}
		stamp, _ := time.Parse(time.RFC3339Nano, m.Timestamp)
		if stamp.After(since) && !dateField(row.Snooze, "snoozeUntil").After(time.Now()) {
			previews[key] = row.UnreadCount
		}
	})
	if err != nil {
		return err
	}

	chats, messages := 0, 0
	b.mu.Lock()
	now := time.Now()
	for key, count := range previews {
		if _, seen := b.state.Seen[key]; !seen && count > 0 {
			chats++
			messages += count
		}
		b.state.Seen[key] = now.Unix()
	}
	b.state.LastSync = now
	err = b.persistLocked()
	b.mu.Unlock()
	if err != nil {
		return err
	}
	if summary && chats > 0 && b.notifications != nil {
		b.notifications.send("Messages received while disconnected", fmt.Sprintf("%d unread message(s) in %d conversation(s)", messages, chats), "", "", object{}, true)
	}
	b.emit("chatsChanged", object{})
	b.mu.Lock()
	chatID := b.view.ChatID
	b.mu.Unlock()
	if chatID != "" {
		b.emit("messagesChanged", object{"chatID": chatID})
	}
	return nil
}
func muted(chat object) bool {
	if boolField(chat, "isMuted") || boolField(chat, "isLowPriority") {
		return true
	}
	return dateField(mapField(chat, "snooze"), "snoozeUntil").After(time.Now())
}

// Low Priority silences ordinary messages, but Beeper still allows mentions
// and replies to our own messages. Use API identities, never display names.
func (b *backend) priorityAttention(ctx context.Context, chatID string, chat, message object) bool {
	if dateField(mapField(chat, "snooze"), "snoozeUntil").After(time.Now()) {
		return false
	}
	mentions, _ := message["mentions"].([]any)
	selfIDs := map[string]bool{}
	participants, _ := mapField(chat, "participants")["items"].([]any)
	for _, item := range participants {
		person, _ := item.(map[string]any)
		if boolField(person, "isSelf") && textField(person, "id") != "" {
			selfIDs[textField(person, "id")] = true
		}
	}
	for _, value := range mentions {
		id, _ := value.(string)
		if id == "@room" || selfIDs[id] {
			return true
		}
	}
	if len(mentions) > 0 && len(selfIDs) == 0 && textField(chat, "accountID") != "" {
		if account, err := b.getObject(ctx, "v1/accounts/"+url.PathEscape(textField(chat, "accountID"))); err == nil {
			self := textField(mapField(account, "user"), "id")
			for _, id := range mentions {
				if self != "" && id == self {
					return true
				}
			}
		}
	}
	if linked := textField(message, "linkedMessageID"); linked != "" {
		replyTo, err := b.getObject(ctx, messagePath(chatID, linked))
		return err == nil && boolField(replyTo, "isSender")
	}
	return false
}
func notificationCandidate(m object, since time.Time) bool {
	if textField(m, "id") == "" || boolField(m, "isSender") || boolField(m, "isDeleted") || boolField(m, "isHidden") || !dateField(m, "editedTimestamp").IsZero() {
		return false
	}
	if v, ok := m["isUnread"].(bool); ok && !v {
		return false
	}
	if !dateField(m, "timestamp").After(since) {
		return false
	}
	switch textField(m, "type") {
	case "REACTION", "NOTICE":
		return false
	}
	return true
}
func (b *backend) considerMessages(ctx context.Context, chatID string, since time.Time, messages ...object) {
	if len(messages) == 0 {
		return
	}
	// A WebSocket batch belongs to one chat. Commit all IDs atomically before
	// any sound, including arrivals in the focused conversation.
	var arrivals []object
	b.mu.Lock()
	now := time.Now().Unix()
	changed := false
	for _, m := range messages {
		id := textField(m, "id")
		if id == "" {
			continue
		}
		key := chatID + "\x00" + id
		last, seen := b.state.Seen[key]
		if last != now {
			b.state.Seen[key] = now
			changed = true
		}
		if !seen && b.notifications != nil && notificationCandidate(m, since) {
			arrivals = append(arrivals, m)
		}
	}
	var err error
	if changed {
		err = b.persistLocked()
	}
	b.mu.Unlock()
	if err != nil || len(arrivals) == 0 {
		return
	}

	fetchCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	chat, err := b.getObject(fetchCtx, chatPath(chatID))
	cancel()
	if err != nil {
		return
	}
	for _, m := range arrivals {
		b.notifyMessage(ctx, chatID, chat, m)
	}
}

func (b *backend) notifyMessage(ctx context.Context, chatID string, chat, m object) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	id := textField(m, "id")
	if muted(chat) && (!boolField(chat, "isLowPriority") || !b.priorityAttention(ctx, chatID, chat, m)) {
		return
	}
	name := textField(m, "senderName")
	title := textField(chat, "title")
	if name != "" && name != title {
		title = name + " · " + title
	}
	if title == "" {
		title = "New message"
	}
	body := plainText(textField(m, "text"))
	if body == "" {
		switch textField(m, "type") {
		case "IMAGE":
			body = "Image"
		case "VOICE":
			body = "Voice message"
		case "VIDEO":
			body = "Video"
		case "STICKER":
			body = "Sticker"
		default:
			body = "Attachment"
		}
	}
	if r := []rune(body); len(r) > 240 {
		body = string(r[:240]) + "…"
	}
	image := b.notificationImage(ctx, notificationAvatar(chat, m))
	b.notifications.send(title, body, image, textField(chat, "network"), object{"chatID": chatID, "messageID": id}, false)
}

// The person who wrote the message, as in the messenger: their participant
// photo, else the conversation photo, else a private chat's other person.
// A direct chat often has no photo of its own, only its participant's.
func notificationAvatar(chat, message object) string {
	people, _ := mapField(chat, "participants")["items"].([]any)
	photo := func(match func(object) bool) string {
		for _, item := range people {
			person, _ := item.(map[string]any)
			if person != nil && match(person) && textField(person, "imgURL") != "" {
				return textField(person, "imgURL")
			}
		}
		return ""
	}
	if sender := textField(message, "senderID"); sender != "" {
		if source := photo(func(person object) bool { return textField(person, "id") == sender }); source != "" {
			return source
		}
	}
	if source := textField(chat, "imgURL"); source != "" {
		return source
	}
	if textField(chat, "type") == "single" {
		return photo(func(person object) bool { return !boolField(person, "isSelf") })
	}
	return ""
}

// The image-path hint takes a local file URI. Other avatar URLs go through
// the public assets endpoint, like audio waveforms; an avatar that cannot be
// fetched quickly leaves the notification without an image, never late.
func (b *backend) notificationImage(ctx context.Context, source string) string {
	if source == "" {
		return ""
	}
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	path, err := b.localMediaPath(ctx, source)
	if err != nil {
		return ""
	}
	if info, err := os.Stat(path); err != nil || !info.Mode().IsRegular() {
		return ""
	}
	return fileURL(path)
}
func (b *backend) resumePending(ctx context.Context) {
	b.mu.Lock()
	pending := make(map[string]string, len(b.state.Pending))
	for id, chat := range b.state.Pending {
		pending[id] = chat
	}
	b.mu.Unlock()
	for id, chat := range pending {
		go b.resolvePending(ctx, chat, id)
	}
}
func (b *backend) resolvePending(ctx context.Context, chat, id string) {
	b.mu.Lock()
	if b.pendingActive == nil {
		b.pendingActive = map[string]bool{}
	}
	if b.pendingActive[id] {
		b.mu.Unlock()
		return
	}
	b.pendingActive[id] = true
	b.mu.Unlock()
	defer func() { b.mu.Lock(); delete(b.pendingActive, id); b.mu.Unlock() }()
	for attempt := 0; attempt < 30; attempt++ {
		select {
		case <-ctx.Done():
			return
		case <-time.After(2 * time.Second):
		}
		cctx, cancel := context.WithTimeout(ctx, 10*time.Second)
		m, err := b.getObject(cctx, messagePath(chat, id))
		cancel()
		if err != nil {
			continue
		}
		status := textField(mapField(m, "sendStatus"), "status")
		b.emit("messagesChanged", object{"chatID": chat})
		if status == "PENDING" {
			continue
		}
		if status == "FAIL_RETRIABLE" || status == "FAIL_PERMANENT" {
			b.emit("sendFailed", object{"chatID": chat, "pendingMessageID": id, "message": textField(mapField(m, "sendStatus"), "message")})
		}
		if status == "SUCCESS" || strings.HasPrefix(status, "FAIL_") || (textField(m, "id") != "" && textField(m, "id") != id) {
			b.mu.Lock()
			delete(b.state.Pending, id)
			_ = b.persistLocked()
			b.mu.Unlock()
			addPlainText(m)
			b.emit("pendingResolved", object{"chatID": chat, "pendingMessageID": id, "message": m})
			return
		}
	}
}

type notificationSink interface {
	send(title, body, image, network string, target object, silent bool)
	close()
}
type notifier struct {
	conn    *dbus.Conn
	mu      sync.Mutex
	targets map[uint32]object
	emit    func(string, any)
}

func newNotifier(ctx context.Context, emit func(string, any)) (*notifier, error) {
	c, err := dbus.ConnectSessionBus()
	if err != nil {
		return nil, err
	}
	n := &notifier{conn: c, targets: map[uint32]object{}, emit: emit}
	if err = c.AddMatchSignal(dbus.WithMatchInterface("org.freedesktop.Notifications"), dbus.WithMatchSender("org.freedesktop.Notifications")); err != nil {
		c.Close()
		return nil, err
	}
	signals := make(chan *dbus.Signal, 32)
	c.Signal(signals)
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case s, ok := <-signals:
				if !ok {
					return
				}
				if s == nil || len(s.Body) < 1 {
					continue
				}
				id, ok := s.Body[0].(uint32)
				if !ok {
					continue
				}
				n.mu.Lock()
				target := n.targets[id]
				if strings.HasSuffix(s.Name, "NotificationClosed") {
					delete(n.targets, id)
				}
				n.mu.Unlock()
				if strings.HasSuffix(s.Name, "ActionInvoked") && len(s.Body) > 1 && s.Body[1] == "default" && target != nil {
					emit("openChat", target)
				}
			}
		}
	}()
	return n, nil
}
func (n *notifier) close() { _ = n.conn.Close() }
func (n *notifier) send(title, body, image, network string, target object, silent bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	hints := map[string]dbus.Variant{"desktop-entry": dbus.MakeVariant("quickshell-beeper"), "category": dbus.MakeVariant("im.received"), "suppress-sound": dbus.MakeVariant(silent)}
	// The sender's photo is the notification image, not the application icon.
	if image != "" {
		hints["image-path"] = dbus.MakeVariant(image)
	}
	// Beeper's network name, e.g. "Instagram", so the shell can badge the photo
	// as the messenger does. Freedesktop reserves x-vendor- hints for this.
	if network != "" {
		hints["x-quickshell-beeper-network"] = dbus.MakeVariant(network)
	}
	var id uint32
	server := n.conn.Object("org.freedesktop.Notifications", "/org/freedesktop/Notifications")
	var capabilities []string
	if server.CallWithContext(ctx, "org.freedesktop.Notifications.GetCapabilities", 0).Store(&capabilities) == nil {
		for _, capability := range capabilities {
			if capability == "body-markup" {
				body = html.EscapeString(body)
				break
			}
		}
	}
	// Quickshell advertises plain text: entities would otherwise be visible in
	// ordinary messages such as "L'atelier & le café".
	err := server.CallWithContext(ctx, "org.freedesktop.Notifications.Notify", 0, "Messages", uint32(0), "", title, body, []string{"default", "Open"}, hints, int32(-1)).Store(&id)
	if err != nil {
		n.emit("warning", object{"message": "Could not display the notification."})
		return
	}
	n.mu.Lock()
	n.targets[id] = target
	n.mu.Unlock()
}
