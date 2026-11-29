package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"syscall"
	"time"

	"golang.org/x/net/html"
)

// Pages and their images share an unauthenticated client. Check the actual
// socket address on every connection, including after redirects or DNS changes.
func publicPreviewAddress(ip netip.Addr) bool {
	ip = ip.Unmap()
	if !ip.IsGlobalUnicast() || ip.IsPrivate() {
		return false
	}
	if ip.Is4() {
		return ip.As4()[0] != 0 && ip.As4()[0] < 224 &&
			!netip.MustParsePrefix("100.64.0.0/10").Contains(ip) &&
			!netip.MustParsePrefix("198.18.0.0/15").Contains(ip)
	}
	return netip.MustParsePrefix("2000::/3").Contains(ip) &&
		!netip.MustParsePrefix("2001::/32").Contains(ip) && !netip.MustParsePrefix("2002::/16").Contains(ip)
}

var previewDialer = net.Dialer{Control: func(network, address string, _ syscall.RawConn) error {
	target, err := netip.ParseAddrPort(address)
	if err != nil || !publicPreviewAddress(target.Addr()) {
		return errors.New("preview address is not public")
	}
	return nil
}}

func previewPageAllowed(u *url.URL) bool {
	return u.Hostname() != "" && u.User == nil && ((u.Scheme == "https" && (u.Port() == "" || u.Port() == "443")) ||
		(u.Scheme == "http" && (u.Port() == "" || u.Port() == "80")))
}

var previewClient = http.Client{
	Transport: &http.Transport{DialContext: previewDialer.DialContext, IdleConnTimeout: 30 * time.Second, MaxResponseHeaderBytes: 128 << 10},
	CheckRedirect: func(next *http.Request, via []*http.Request) error {
		if len(via) >= 5 || !previewPageAllowed(next.URL) {
			return http.ErrUseLastResponse
		}
		return nil
	},
}

type linkPoster struct {
	Image   string `json:"img"`
	Title   string `json:"title"`
	Summary string `json:"summary,omitempty"`
	Video   bool   `json:"video"`
}

func publicLinkPoster(ctx context.Context, page string) (linkPoster, error) {
	ctx, cancel := context.WithTimeout(ctx, 9*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, page, nil)
	if err != nil || !previewPageAllowed(req.URL) {
		return linkPoster{}, fail("invalid_params", "Unsupported preview page.")
	}
	resp, err := previewClient.Do(req)
	if err != nil {
		return linkPoster{}, err
	}
	defer resp.Body.Close()
	contentType, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	if resp.StatusCode != http.StatusOK || (contentType != "text/html" && contentType != "application/xhtml+xml") {
		return linkPoster{}, nil
	}
	hostname := resp.Request.URL.Hostname()
	tiktok := hostname == "tiktok.com" || strings.HasSuffix(hostname, ".tiktok.com")
	poster := readLinkPoster(io.LimitReader(resp.Body, 2<<20), tiktok)
	if poster.Image != "" {
		image, err := resp.Request.URL.Parse(poster.Image)
		poster.Image = ""
		if err == nil && previewPageAllowed(image) {
			poster.Image = fetchPreviewImage(ctx, image)
		}
	}
	return poster, nil
}

// Hand Qt the image bytes so image redirects follow the same public-network
// rules as the page. An unavailable or oversized image leaves a text preview.
func fetchPreviewImage(ctx context.Context, u *url.URL) string {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
	if err != nil {
		return ""
	}
	resp, err := previewClient.Do(req)
	if err != nil {
		return ""
	}
	defer resp.Body.Close()
	const limit = 2 << 20
	if resp.StatusCode != http.StatusOK || resp.ContentLength > limit {
		return ""
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil || len(b) > limit {
		return ""
	}
	mimeType := http.DetectContentType(b)
	switch mimeType {
	case "image/jpeg", "image/png", "image/webp", "image/gif":
		return "data:" + mimeType + ";base64," + base64.StdEncoding.EncodeToString(b)
	}
	return ""
}

func readLinkPoster(r io.Reader, tiktok bool) linkPoster {
	var poster, fallback linkPoster
	finish := func() linkPoster {
		if poster.Title == "" {
			poster.Title = fallback.Title
		}
		if poster.Summary == "" {
			poster.Summary = fallback.Summary
		}
		if poster.Image == "" {
			poster.Image = fallback.Image
		}
		return poster
	}
	z := html.NewTokenizer(r)
	for {
		switch z.Next() {
		case html.ErrorToken:
			return finish()
		case html.EndTagToken:
			name, _ := z.TagName()
			if string(name) == "head" && (!tiktok || poster.Image != "") {
				return finish()
			}
		case html.StartTagToken, html.SelfClosingTagToken:
			t := z.Token()
			if t.Data == "body" && !tiktok {
				return finish()
			}
			if t.Data == "title" && fallback.Title == "" && z.Next() == html.TextToken {
				fallback.Title = strings.TrimSpace(string(z.Text()))
			}
			if t.Data == "script" && tiktok && htmlAttribute(t, "id") == "__UNIVERSAL_DATA_FOR_REHYDRATION__" && z.Next() == html.TextToken {
				var data struct {
					Scope struct {
						Detail struct {
							ItemInfo struct {
								Item struct {
									Desc  string
									Video struct{ Cover string }
								} `json:"itemStruct"`
							}
						} `json:"webapp.video-detail"`
					} `json:"__DEFAULT_SCOPE__"`
				}
				if json.Unmarshal(z.Text(), &data) == nil {
					item := data.Scope.Detail.ItemInfo.Item
					if item.Video.Cover != "" {
						return linkPoster{Image: item.Video.Cover, Title: item.Desc, Video: true}
					}
				}
			}
			if t.Data != "meta" {
				continue
			}
			content := htmlAttribute(t, "content")
			switch htmlAttribute(t, "name") {
			case "description", "twitter:description":
				if fallback.Summary == "" {
					fallback.Summary = content
				}
			case "twitter:title":
				fallback.Title = content
			case "twitter:image":
				if fallback.Image == "" {
					fallback.Image = content
				}
			}
			switch htmlAttribute(t, "property") {
			case "og:image", "og:image:url", "og:image:secure_url":
				if poster.Image == "" {
					poster.Image = content
				}
			case "og:description":
				poster.Summary = content
			case "og:title":
				poster.Title = content
			case "og:type":
				poster.Video = strings.HasPrefix(content, "video") || poster.Video
			case "og:video", "og:video:url":
				poster.Video = true
			}
		}
	}
}

func htmlAttribute(t html.Token, key string) string {
	for _, attr := range t.Attr {
		if attr.Key == key {
			return attr.Val
		}
	}
	return ""
}
