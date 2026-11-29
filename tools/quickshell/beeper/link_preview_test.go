package main

import (
	"net/netip"
	"net/url"
	"strings"
	"testing"
)

func TestLinkPosterReadsPublicImage(t *testing.T) {
	page := `<head><meta content="https://cdn.example/pic?a=1&amp;b=2" property="og:image">
	<meta property="og:title" content="A clip"><meta property="og:type" content="video.other"></head>`
	got := readLinkPoster(strings.NewReader(page), false)
	if got.Image != "https://cdn.example/pic?a=1&b=2" || got.Title != "A clip" || !got.Video {
		t.Fatalf("unexpected Open Graph preview: %+v", got)
	}
	tiktok := `<script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">{"__DEFAULT_SCOPE__":{"webapp.video-detail":{"itemInfo":{"itemStruct":{"desc":"TikTok title","video":{"cover":"https://cdn.example/cover"}}}}}}</script>`
	got = readLinkPoster(strings.NewReader(tiktok), true)
	if got.Image != "https://cdn.example/cover" || got.Title != "TikTok title" || !got.Video {
		t.Fatalf("unexpected TikTok preview: %+v", got)
	}
}

func TestLinkPosterReadsArticleMetadata(t *testing.T) {
	page := `<head><title>HTML title</title><meta name="description" content="Default">
	<meta property="og:title" content="Publisher title"><meta property="og:description" content="A &amp; B">
	<meta name="twitter:image" content="/images/cover.png"></head>`
	got := readLinkPoster(strings.NewReader(page), false)
	if got.Image != "/images/cover.png" || got.Title != "Publisher title" || got.Summary != "A & B" || got.Video {
		t.Fatalf("unexpected article preview: %+v", got)
	}
	textOnly := readLinkPoster(strings.NewReader("<title>Text only</title></head>"), false)
	if textOnly.Title != "Text only" || textOnly.Image != "" {
		t.Fatalf("unexpected text preview: %+v", textOnly)
	}
}

func TestLinkPosterPublicTargets(t *testing.T) {
	for _, raw := range []string{"file:///tmp/doc", "https://www.tiktok.com@localhost/test", "https://tiktok.com:123/test"} {
		u, err := url.Parse(raw)
		if err != nil || previewPageAllowed(u) {
			t.Fatalf("unexpected preview target %s", raw)
		}
	}
	for _, ip := range []string{"::1", "127.0.0.1", "192.168.1.1", "169.254.169.254", "::ffff:10.0.0.1", "100.64.0.1", "fd00::1"} {
		if publicPreviewAddress(netip.MustParseAddr(ip)) {
			t.Errorf("not public: %s", ip)
		}
	}
}
