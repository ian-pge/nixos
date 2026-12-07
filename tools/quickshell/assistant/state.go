package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
)

// One conversation per agent. Its ACP session holds the model context; the
// messages here are what the panel displays, independently of compaction.
type conversationState struct {
	Messages  []chatMessage `json:"messages"`
	Draft     string        `json:"draft"`
	SessionID string        `json:"sessionID"`
	Thinking  string        `json:"thinking,omitempty"`
}

// One private file holds every conversation, its draft and the selection.
type diskState struct {
	Version       int                           `json:"version"`
	Selected      string                        `json:"selected"`
	Conversations map[string]*conversationState `json:"conversations"`
}

func loadState(dir string) (*diskState, error) {
	s := &diskState{Version: 2}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	if err := os.Chmod(dir, 0700); err != nil {
		return nil, err
	}
	data, err := os.ReadFile(filepath.Join(dir, "state.json"))
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	if err == nil {
		if err = json.Unmarshal(data, s); err != nil {
			return nil, errors.New("state.json is invalid; preserve this file before recovering the conversations")
		}
		if s.Version != 2 {
			return nil, errors.New("unsupported state version")
		}
	}
	conversations := make(map[string]*conversationState, len(conversationKeys))
	for _, key := range conversationKeys {
		c := s.Conversations[key]
		if c == nil {
			c = &conversationState{}
		}
		if c.Messages == nil {
			c.Messages = []chatMessage{}
		}
		conversations[key] = c
	}
	s.Conversations = conversations
	if _, ok := specs[s.Selected]; !ok {
		s.Selected = conversationKeys[0]
	}
	return s, nil
}

// Write atomically: a crash leaves either the previous or the new state.
// CreateTemp's 0600 mode keeps the conversations private.
func (b *backend) persistLocked() error {
	data, err := json.Marshal(b.state)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(b.stateDir, ".state-*")
	if err != nil {
		return err
	}
	name := f.Name()
	defer os.Remove(name)
	if _, err = f.Write(data); err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(name, filepath.Join(b.stateDir, "state.json"))
}
