package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/yuin/goldmark/ast"
	"github.com/yuin/goldmark/text"
	"github.com/yuin/goldmark/util"
)

// Images pasted into the chat are copied into stateDir/attachments. A sent
// message keeps their paths, so the history still shows them after a restart,
// and the ACP prompt carries their bytes.

const (
	maxImageBytes    = 20 << 20
	maxMessageImages = 8
)

var imageExtensions = map[string]string{
	"image/png":  ".png",
	"image/jpeg": ".jpg",
	"image/gif":  ".gif",
	"image/webp": ".webp",
}

func imageMimeType(path string) string {
	switch strings.ToLower(filepath.Ext(path)) {
	case ".png":
		return "image/png"
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".gif":
		return "image/gif"
	case ".webp":
		return "image/webp"
	}
	return ""
}

func (b *backend) attachmentsDir() string { return filepath.Join(b.stateDir, "attachments") }

func fileURL(path string) string { return (&url.URL{Scheme: "file", Path: path}).String() }

// wlPaste reads the Wayland clipboard; tests replace it.
func wlPaste(ctx context.Context, args ...string) ([]byte, error) {
	return exec.CommandContext(ctx, "wl-paste", args...).Output()
}

// pasteImage saves the image on the clipboard as a new attachment.
func (b *backend) pasteImage(ctx context.Context) (any, error) {
	read := b.readClipboard
	if read == nil {
		read = wlPaste
	}
	types, err := read(ctx, "--list-types")
	if err != nil {
		return nil, fail("clipboard_empty", "The clipboard is empty.")
	}
	offered := strings.Split(string(types), "\n")
	mime := ""
	for _, candidate := range []string{"image/png", "image/jpeg", "image/webp", "image/gif"} {
		if slices.Contains(offered, candidate) {
			mime = candidate
			break
		}
	}
	if mime == "" {
		return nil, fail("clipboard_empty", "The clipboard does not contain an image.")
	}
	data, err := read(ctx, "--no-newline", "--type", mime)
	if err != nil || len(data) == 0 {
		return nil, fail("clipboard_empty", "Could not read the image on the clipboard.")
	}
	if len(data) > maxImageBytes {
		return nil, fail("too_large", "The image is larger than 20 MB.")
	}
	dir := b.attachmentsDir()
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, fail("storage", "Could not save the image.")
	}
	f, err := os.CreateTemp(dir, "image-*"+imageExtensions[mime])
	if err != nil {
		return nil, fail("storage", "Could not save the image.")
	}
	_, err = f.Write(data)
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		os.Remove(f.Name())
		return nil, fail("storage", "Could not save the image.")
	}
	return object{"path": f.Name(), "url": fileURL(f.Name()), "mimeType": mime}, nil
}

// promptImages checks that every path is a pasted attachment and returns
// the ACP image blocks for them.
func (b *backend) promptImages(paths []string) ([]object, error) {
	if len(paths) > maxMessageImages {
		return nil, fail("invalid_params", "Attach at most 8 images to a message.")
	}
	blocks := make([]object, 0, len(paths))
	for _, path := range paths {
		mime := imageMimeType(path)
		clean := filepath.Clean(path)
		if mime == "" || clean != path || filepath.Dir(clean) != b.attachmentsDir() {
			return nil, fail("invalid_params", "Only pasted images can be attached.")
		}
		data, err := os.ReadFile(clean)
		if err != nil {
			return nil, fail("invalid_params", "An attached image is no longer available.")
		}
		if len(data) > maxImageBytes {
			return nil, fail("too_large", "An attached image is larger than 20 MB.")
		}
		blocks = append(blocks, object{"type": "image", "mimeType": mime, "data": base64.StdEncoding.EncodeToString(data)})
	}
	return blocks, nil
}

// removeAttachments deletes the images of cleared messages, and at startup
// the pasted images older than a day that no message kept.
func (b *backend) removeAttachments(messages []chatMessage) {
	for _, m := range messages {
		for _, path := range m.Images {
			if filepath.Dir(filepath.Clean(path)) == b.attachmentsDir() {
				os.Remove(path)
			}
		}
	}
}

func (b *backend) pruneAttachmentsLocked() {
	kept := map[string]bool{}
	for _, c := range b.state.Conversations {
		for _, m := range c.Messages {
			for _, path := range m.Images {
				kept[path] = true
			}
		}
	}
	entries, _ := os.ReadDir(b.attachmentsDir())
	for _, entry := range entries {
		path := filepath.Join(b.attachmentsDir(), entry.Name())
		info, err := entry.Info()
		if err == nil && !kept[path] && time.Since(info.ModTime()) > 24*time.Hour {
			os.Remove(path)
		}
	}
}

// imageSource turns a Markdown image or link destination into a URL the chat
// may load: http(s) images, and local image files given as file:// URLs,
// absolute paths or ~/ paths. Anything else returns "".
func imageSource(dest string) string {
	dest = strings.TrimSpace(dest)
	if strings.HasPrefix(dest, "~/") {
		if home, err := os.UserHomeDir(); err == nil {
			dest = filepath.Join(home, dest[2:])
		}
	}
	if strings.HasPrefix(dest, "/") {
		if imageMimeType(dest) == "" {
			return ""
		}
		return fileURL(filepath.Clean(dest))
	}
	u, err := url.Parse(dest)
	if err != nil {
		return ""
	}
	switch strings.ToLower(u.Scheme) {
	case "http", "https":
		if u.Host == "" {
			return ""
		}
		return u.String()
	case "file":
		if u.Host != "" && u.Host != "localhost" || !strings.HasPrefix(u.Path, "/") || imageMimeType(u.Path) == "" {
			return ""
		}
		return fileURL(filepath.Clean(u.Path))
	}
	return ""
}

// markdownImages lists the images a reply shows: Markdown images, and links
// to local image files ("[capture](file:///…png)").
func markdownImages(source string) []string {
	src := []byte(source)
	doc := localMarkdown.Parser().Parse(text.NewReader(src))
	var images []string
	_ = ast.Walk(doc, func(node ast.Node, entering bool) (ast.WalkStatus, error) {
		if !entering {
			return ast.WalkContinue, nil
		}
		switch n := node.(type) {
		case *ast.Image:
			if u := imageSource(string(n.Destination)); u != "" && !slices.Contains(images, u) {
				images = append(images, u)
			}
		case *ast.Link:
			if u := imageSource(string(n.Destination)); strings.HasPrefix(u, "file://") && !slices.Contains(images, u) {
				images = append(images, u)
			}
		}
		return ast.WalkContinue, nil
	})
	return images
}

// Shown in place of an image: nothing when the chat displays it below the
// text, else its escaped alt text. No <img> tag is ever emitted.
func renderMarkdownImage(w util.BufWriter, source []byte, node ast.Node, entering bool) (ast.WalkStatus, error) {
	if entering {
		if image, ok := node.(*ast.Image); !ok || imageSource(string(image.Destination)) == "" {
			_, _ = w.Write(util.EscapeHTML(bytes.TrimSpace(markdownLiteralSource(source, node))))
		}
	}
	return ast.WalkSkipChildren, nil
}
