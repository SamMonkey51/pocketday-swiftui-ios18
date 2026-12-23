package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

type heyboxChannelGroup struct {
	GroupID string `json:"group_id"`
	Name    string `json:"name"`
	Sort    int64  `json:"sort"`
}

type heyboxRoomSnapshot struct {
	RoomID        string               `json:"room_id"`
	Groups        []heyboxChannelGroup `json:"groups"`
	VoiceChannels []channelOption      `json:"voice_channels"`
	TextChannels  []channelOption      `json:"text_channels"`
}

type heyboxChatImage struct {
	URL    string `json:"url"`
	Width  int64  `json:"width,omitempty"`
	Height int64  `json:"height,omitempty"`
}

type heyboxChatMessage struct {
	MessageID     string            `json:"msg_id"`
	ImSeq         string            `json:"im_seq"`
	RoomID        string            `json:"room_id"`
	ChannelID     string            `json:"channel_id"`
	ChannelType   int               `json:"channel_type"`
	MsgType       int               `json:"msg_type"`
	UserID        string            `json:"user_id"`
	Nickname      string            `json:"nickname,omitempty"`
	Avatar        string            `json:"avatar,omitempty"`
	Msg           string            `json:"msg"`
	SendTimeMS    int64             `json:"send_time_ms"`
	IsRevoke      bool              `json:"is_revoke"`
	IsSticker     bool              `json:"is_sticker,omitempty"`
	ReplyID       string            `json:"reply_id,omitempty"`
	ReplyNickname string            `json:"reply_nickname,omitempty"`
	ReplyMsg      string            `json:"reply_msg,omitempty"`
	Images        []heyboxChatImage `json:"imgs,omitempty"`
	Emojis        map[string]string `json:"emojis,omitempty"`
	FileURL       string            `json:"file_url,omitempty"`
	FileName      string            `json:"file_name,omitempty"`
	FileSize      int64             `json:"file_size,omitempty"`
	FileSizeText  string            `json:"file_size_text,omitempty"`
}

type heyboxChatMessagesResult struct {
	RoomID    string              `json:"room_id"`
	ChannelID string              `json:"channel_id"`
	Messages  []heyboxChatMessage `json:"messages"`
}

type heyboxChatSendResult struct {
	MessageID    string `json:"msg_id"`
	ImSeq        string `json:"im_seq"`
	HeychatAckID string `json:"heychat_ack_id,omitempty"`
}

func normalizeParentID(ch map[string]any) string {
	for _, k := range []string{"parent_id", "group_id", "category_id"} {
		pid := idStringValue(ch, k)
		if pid != "" && pid != "0" {
			return pid
		}
	}
	return ""
}

func channelGroupOptions(result map[string]any) []heyboxChannelGroup {
	view := mapValue(result, "view")
	channels, _ := view["channels_v2"].([]any)
	groups := make([]heyboxChannelGroup, 0)
	seen := make(map[string]bool)
	for idx, raw := range channels {
		ch, _ := raw.(map[string]any)
		if ch == nil || intValue(ch, "channel_type") != 3 {
			continue
		}
		id := idStringValue(ch, "channel_id")
		if id == "" || seen[id] {
			continue
		}
		seen[id] = true
		name := stringValue(ch, "channel_name")
		if name == "" {
			name = stringValue(ch, "name")
		}
		if name == "" {
			name = "分组 " + id
		}
		groups = append(groups, heyboxChannelGroup{
			GroupID: id,
			Name:    name,
			Sort:    int64(idx),
		})
	}
	return groups
}

func textChannelOptions(result map[string]any) []channelOption {
	view := mapValue(result, "view")
	channels, _ := view["channels_v2"].([]any)
	options := make([]channelOption, 0)
	seen := make(map[string]bool)
	for _, raw := range channels {
		ch, _ := raw.(map[string]any)
		if ch == nil {
			continue
		}
		chType := intValue(ch, "channel_type")
		if chType != 1 && chType != 2 {
			continue
		}
		id := idStringValue(ch, "channel_id")
		if id == "" || seen[id] {
			continue
		}
		seen[id] = true
		name := stringValue(ch, "channel_name")
		if name == "" {
			name = stringValue(ch, "name")
		}
		if name == "" {
			name = "文字频道 " + id
		}
		options = append(options, channelOption{
			ChannelID:   id,
			Name:        name,
			ChannelType: chType,
			GroupID:     normalizeParentID(ch),
			Count:       0,
			Members:     []memberOption{},
		})
	}
	return options
}

func discoverHeyboxRoomSnapshot(ctx context.Context, cookie, roomID string) (heyboxRoomSnapshot, error) {
	ws, voice, result, err := openRoomWithSnapshot(ctx, cookie, roomID)
	if err != nil {
		return heyboxRoomSnapshot{}, err
	}
	_ = ws.Close()
	return heyboxRoomSnapshot{
		RoomID:        roomID,
		Groups:        channelGroupOptions(result),
		VoiceChannels: voice,
		TextChannels:  textChannelOptions(result),
	}, nil
}

func getSignedRoomJSON(ctx context.Context, cookie, roomID, path string, extra map[string]string) (map[string]any, error) {
	userID := cookieValue(cookie, "user_heybox_id")
	if userID == "" {
		return nil, errors.New("Cookie 中缺少 user_heybox_id")
	}
	q := commonQuery(userID)
	for k, v := range extra {
		q.Set(k, v)
	}
	signQuery(path, q)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, heyboxBaseHTTP+path+"?"+q.Encode(), nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json, text/plain, */*")
	req.Header.Set("Cookie", cookie)
	req.Header.Set("Referer", heyboxBaseHTTP+"/app/room/"+roomID)
	req.Header.Set("User-Agent", userAgent)
	resp, err := accountHTTP.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	var env map[string]any
	dec := json.NewDecoder(io.LimitReader(resp.Body, 4<<20))
	dec.UseNumber()
	if err := dec.Decode(&env); err != nil {
		return nil, err
	}
	if stringValue(env, "status") != "ok" {
		msg := strings.TrimSpace(stringValue(env, "msg"))
		if msg == "" {
			msg = "获取频道消息失败"
		}
		return nil, errors.New(msg)
	}
	res := mapValue(env, "result")
	if res == nil {
		res = map[string]any{}
	}
	return res, nil
}

func parseJSONObjectField(v any) map[string]any {
	switch x := v.(type) {
	case map[string]any:
		return x
	case string:
		s := strings.TrimSpace(x)
		if s == "" || s == "{}" || !strings.HasPrefix(s, "{") {
			return nil
		}
		var out map[string]any
		dec := json.NewDecoder(strings.NewReader(s))
		dec.UseNumber()
		if err := dec.Decode(&out); err == nil && out != nil {
			return out
		}
	}
	return nil
}

func heyboxUnescapeEntities(raw string) string {
	if len(raw) > 4096 {
		return ""
	}
	s := strings.ReplaceAll(raw, "&#46;", ".")
	s = strings.ReplaceAll(s, "&amp;", "&")
	s = strings.ReplaceAll(s, "&AMP;", "&")
	return s
}

func heyboxIsApprovedImageHost(host string) bool {
	h := strings.ToLower(strings.TrimSpace(host))
	if h == "" {
		return false
	}
	for _, d := range []string{"max-c.com", "maxjia.com", "xiaoheihe.cn", "myqcloud.com", "qpic.cn", "gtimg.cn"} {
		if h == d || strings.HasSuffix(h, "."+d) {
			return true
		}
	}
	return false
}

func heyboxNormalizeChatImageURL(raw string) string {
	s := strings.TrimSpace(heyboxUnescapeEntities(raw))
	if s == "" || len(s) > 4096 {
		return ""
	}
	if strings.HasPrefix(s, "//") {
		s = "https:" + s
	}
	if strings.ContainsAny(s, "\\\r\n\t ") {
		return ""
	}
	u, err := url.Parse(s)
	if err != nil || u.Hostname() == "" || u.User != nil {
		return ""
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "http" {
		return ""
	}
	if !heyboxIsApprovedImageHost(u.Hostname()) {
		return ""
	}
	u.Scheme = "https"
	return u.String()
}

func heyboxHasDirectImageEvidence(rawURL string) bool {
	u, err := url.Parse(rawURL)
	if err != nil {
		return false
	}
	lp := strings.ToLower(u.Path)
	lq := strings.ToLower(u.RawQuery)
	for _, ext := range []string{".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".avif"} {
		if strings.HasSuffix(lp, ext) {
			return true
		}
	}
	for _, frag := range []string{"/pic/", "/stickers/", "/sticker/", "/emoticons/", "/emoji", "/cubeemoticons/", "/heygirlemoticons/", "/oa/", "/img/", "/image", "/cos/"} {
		if strings.Contains(lp, frag) {
			return true
		}
	}
	return strings.Contains(lq, "imagemogr2/") || strings.Contains(lq, "imageview2/")
}

func heyboxImageIdentity(rawURL string) string {
	if i := strings.IndexByte(rawURL, '#'); i >= 0 {
		rawURL = rawURL[:i]
	}
	if q := strings.IndexByte(rawURL, '?'); q >= 0 {
		qry := rawURL[q:]
		if strings.HasPrefix(qry, "?imageMogr2/") || strings.HasPrefix(qry, "?imageView2/") {
			return rawURL[:q]
		}
	}
	return rawURL
}

func upsertHeyboxChatImage(list *[]heyboxChatImage, rawURL string, w, h int64) {
	if rawURL == "" {
		return
	}
	if w < 0 {
		w = 0
	}
	if h < 0 {
		h = 0
	}
	base := heyboxImageIdentity(rawURL)
	for i := range *list {
		if (*list)[i].URL == rawURL || (base != "" && heyboxImageIdentity((*list)[i].URL) == base) {
			if (*list)[i].Width == 0 && w > 0 {
				(*list)[i].Width = w
			}
			if (*list)[i].Height == 0 && h > 0 {
				(*list)[i].Height = h
			}
			return
		}
	}
	if len(*list) >= 16 {
		return
	}
	*list = append(*list, heyboxChatImage{URL: rawURL, Width: w, Height: h})
}

func lookupHeyboxImageDims(known []heyboxChatImage, rawURL string) (int64, int64) {
	base := heyboxImageIdentity(rawURL)
	for _, item := range known {
		if item.URL == rawURL || (base != "" && heyboxImageIdentity(item.URL) == base) {
			return item.Width, item.Height
		}
	}
	return 0, 0
}

func extractHTMLAttr(tag, attr string) string {
	lt := strings.ToLower(tag)
	la := strings.ToLower(attr)
	pos := 0
	for {
		idx := strings.Index(lt[pos:], la)
		if idx < 0 {
			return ""
		}
		idx += pos
		if idx > 0 && strings.ContainsRune(" \t\r\n", rune(tag[idx-1])) {
			eq := idx + len(la)
			for eq < len(tag) && strings.ContainsRune(" \t\r\n", rune(tag[eq])) {
				eq++
			}
			if eq < len(tag) && tag[eq] == '=' {
				vs := eq + 1
				for vs < len(tag) && (tag[vs] == ' ' || tag[vs] == '\t') {
					vs++
				}
				if vs < len(tag) && (tag[vs] == '"' || tag[vs] == '\'') {
					quote := tag[vs]
					ve := strings.IndexByte(tag[vs+1:], quote)
					if ve >= 0 {
						return heyboxUnescapeEntities(tag[vs+1 : vs+1+ve])
					}
				}
				return ""
			}
		}
		pos = idx + len(la)
	}
}

func normalizeHeyboxEmojiKey(raw string) string {
	s := strings.TrimSpace(raw)
	if len(s) >= 2 && s[0] == '[' && s[len(s)-1] == ']' {
		s = strings.TrimSpace(s[1 : len(s)-1])
	}
	if s == "" || len(s) > 128 {
		return ""
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c < 0x20 || c == 0x7f || c == '[' || c == ']' {
			return ""
		}
	}
	return s
}

func resolveHeyboxEmojiURL(v any) string {
	if s, ok := v.(string); ok {
		return heyboxNormalizeChatImageURL(s)
	}
	obj, _ := v.(map[string]any)
	if obj == nil {
		return ""
	}
	for _, k := range []string{"url", "original_url", "img", "src"} {
		if u := heyboxNormalizeChatImageURL(stringValue(obj, k)); u != "" {
			return u
		}
	}
	p := strings.TrimSpace(stringValue(obj, "path"))
	if p == "" || len(p) > 512 {
		return ""
	}
	if strings.HasPrefix(p, "https://") || strings.HasPrefix(p, "http://") || strings.HasPrefix(p, "//") {
		return heyboxNormalizeChatImageURL(p)
	}
	p = strings.TrimLeft(p, "/")
	if p == "" || strings.Contains(p, "..") || strings.ContainsAny(p, "%\\?# \t\r\n") {
		return ""
	}
	ext := strings.TrimLeft(strings.TrimSpace(stringValue(obj, "ext")), ".")
	candidate := "https://chat.max-c.com/pic/" + p
	if ext != "" && len(ext) <= 10 {
		if !strings.HasSuffix(strings.ToLower(p), "."+strings.ToLower(ext)) {
			candidate += "." + ext
		}
	} else if !strings.Contains(p, ".") {
		candidate += ".png"
	}
	return heyboxNormalizeChatImageURL(candidate)
}

func extractHeyboxInlineMedia(text string, knownDims []heyboxChatImage, imgs *[]heyboxChatImage, emojis map[string]string) string {
	if text == "" {
		return ""
	}
	limit := len(text)
	if limit > 65536 {
		limit = 65536
	}
	var out strings.Builder
	out.Grow(len(text))
	anonSeq := 0
	for i := 0; i < limit; {
		// 1. Markdown image: ![alt](url)
		if text[i] == '!' && i+1 < limit && text[i+1] == '[' {
			br := strings.Index(text[i+2:limit], "](")
			if br >= 0 && br <= 512 {
				alt := text[i+2 : i+2+br]
				if !strings.ContainsAny(alt, "]\r\n") {
					urlStart := i + 2 + br + 2
					endIdx := -1
					depth := 0
					quoted := false
					maxEnd := urlStart + 2048
					if maxEnd > limit {
						maxEnd = limit
					}
					for j := urlStart; j < maxEnd; j++ {
						if text[j] == '\r' || text[j] == '\n' {
							break
						}
						if text[j] == '"' {
							quoted = !quoted
							continue
						}
						if quoted {
							continue
						}
						if text[j] == '(' {
							depth++
						} else if text[j] == ')' {
							if depth == 0 {
								endIdx = j
								break
							}
							depth--
						}
					}
					if endIdx >= 0 {
						inside := strings.TrimSpace(text[urlStart:endIdx])
						rawURL := inside
						if strings.HasPrefix(inside, "<") {
							if gt := strings.IndexByte(inside, '>'); gt > 1 {
								rawURL = inside[1:gt]
							}
						} else if ws := strings.IndexAny(inside, " \t\r\n"); ws >= 0 {
							rawURL = inside[:ws]
						}
						if strings.HasPrefix(strings.ToLower(rawURL), "data:image/") {
							i = endIdx + 1
							continue
						}
						if norm := heyboxNormalizeChatImageURL(rawURL); norm != "" {
							w, h := lookupHeyboxImageDims(knownDims, norm)
							upsertHeyboxChatImage(imgs, norm, w, h)
							i = endIdx + 1
							continue
						}
					}
				}
			}
		}

		// 2. HTML <img ...>
		if text[i] == '<' && i+4 < limit && strings.EqualFold(text[i+1:i+4], "img") &&
			strings.ContainsRune(" \t\r\n/>", rune(text[i+4])) {
			gt := strings.IndexByte(text[i+4:limit], '>')
			if gt >= 0 && gt+4 <= 2048 {
				tag := text[i : i+4+gt+1]
				normSrc := heyboxNormalizeChatImageURL(extractHTMLAttr(tag, "src"))
				if strings.Contains(strings.ToLower(tag), "data-emoji") {
					key := normalizeHeyboxEmojiKey(extractHTMLAttr(tag, "alt"))
					if key == "" {
						de := extractHTMLAttr(tag, "data-emoji")
						low := strings.ToLower(strings.TrimSpace(de))
						if low != "" && low != "1" && low != "true" {
							key = normalizeHeyboxEmojiKey(de)
						}
					}
					if key == "" && normSrc != "" {
						anonSeq++
						key = "emoji_" + strconv.Itoa(anonSeq)
					}
					if key != "" {
						if normSrc != "" && len(emojis) < 64 {
							if _, exists := emojis[key]; !exists {
								emojis[key] = normSrc
							}
						}
						out.WriteByte('[')
						out.WriteString(key)
						out.WriteByte(']')
					}
					i = i + 4 + gt + 1
					continue
				}
				if normSrc != "" {
					w, h := lookupHeyboxImageDims(knownDims, normSrc)
					upsertHeyboxChatImage(imgs, normSrc, w, h)
					i = i + 4 + gt + 1
					continue
				}
			}
		}

		// 3. HTML <span data-emoji="..."></span>
		if text[i] == '<' && i+5 < limit && strings.EqualFold(text[i+1:i+5], "span") &&
			strings.ContainsRune(" \t\r\n", rune(text[i+5])) {
			gt := strings.IndexByte(text[i+5:limit], '>')
			if gt >= 0 && gt+5 <= 2048 {
				tag := text[i : i+5+gt+1]
				if strings.Contains(strings.ToLower(tag), "data-emoji") {
					key := normalizeHeyboxEmojiKey(extractHTMLAttr(tag, "data-emoji"))
					next := i + 5 + gt + 1
					for next < limit && strings.ContainsRune(" \t\r\n", rune(text[next])) {
						next++
					}
					if key != "" && next+7 <= limit && strings.EqualFold(text[next:next+7], "</span>") {
						out.WriteByte('[')
						out.WriteString(key)
						out.WriteByte(']')
						i = next + 7
						continue
					}
				}
			}
		}

		out.WriteByte(text[i])
		i++
	}
	if limit < len(text) {
		out.WriteString(text[limit:])
	}
	return strings.TrimSpace(out.String())
}

func normalizeHeyboxChatMessage(raw map[string]any, fallbackRoomID, fallbackChannelID string) heyboxChatMessage {
	out := heyboxChatMessage{
		RoomID:    fallbackRoomID,
		ChannelID: fallbackChannelID,
	}
	if raw == nil {
		return out
	}

	msgID := idStringValue(raw, "msg_id")
	imSeq := idStringValue(raw, "im_seq")
	if imSeq == "" {
		imSeq = idStringValue(raw, "seq")
	}
	if imSeq == "" {
		imSeq = msgID
	}
	if msgID == "" {
		msgID = imSeq
	}
	out.MessageID = msgID
	out.ImSeq = imSeq
	if r := idStringValue(raw, "room_id"); r != "" {
		out.RoomID = r
	}
	if c := idStringValue(raw, "channel_id"); c != "" {
		out.ChannelID = c
	}
	out.ChannelType = intValue(raw, "channel_type")
	out.MsgType = intValue(raw, "msg_type")
	out.IsSticker = out.MsgType == 7

	for _, src := range []map[string]any{raw, mapValue(raw, "sender_info"), mapValue(raw, "user_info"), mapValue(raw, "user")} {
		if src == nil {
			continue
		}
		if out.UserID == "" {
			for _, k := range []string{"user_id", "userid", "sender_id"} {
				if v := idStringValue(src, k); v != "" {
					out.UserID = v
					break
				}
			}
		}
		if out.Nickname == "" {
			for _, k := range []string{"nickname", "room_nickname", "username"} {
				if v := stringValue(src, k); v != "" {
					out.Nickname = v
					break
				}
			}
		}
		if out.Avatar == "" {
			for _, k := range []string{"avatar", "avatar_url", "avatar_thumb"} {
				if v := heyboxNormalizeChatImageURL(stringValue(src, k)); v != "" {
					out.Avatar = v
					break
				}
			}
		}
	}

	out.SendTimeMS = oopzNormalizeTimestampMS(oopzFirstInt64(raw, 0, "send_time_ms", "send_time", "create_time", "timestamp"))
	out.IsRevoke = oopzFirstBool(raw, false, "is_revoke", "revoke", "revoked")

	if out.IsRevoke {
		return out
	}

	msgText := stringValue(raw, "msg")
	imgs := make([]heyboxChatImage, 0)
	additionFiles := make([]heyboxChatImage, 0)
	emojis := make(map[string]string)

	collectFiles := func(val any, dest *[]heyboxChatImage) {
		arr, _ := val.([]any)
		for _, item := range arr {
			m, _ := item.(map[string]any)
			if m == nil {
				continue
			}
			var u string
			for _, k := range []string{"original_url", "url", "img", "src"} {
				if cand := heyboxNormalizeChatImageURL(stringValue(m, k)); cand != "" {
					u = cand
					break
				}
			}
			if u != "" {
				w := oopzFirstInt64(m, 0, "width", "w")
				h := oopzFirstInt64(m, 0, "height", "h")
				upsertHeyboxChatImage(dest, u, w, h)
			}
		}
	}
	collectEmojis := func(val any) {
		obj := parseJSONObjectField(val)
		if obj == nil {
			return
		}
		for k, v := range obj {
			if len(emojis) >= 64 {
				break
			}
			key := normalizeHeyboxEmojiKey(k)
			if key == "" {
				continue
			}
			if u := resolveHeyboxEmojiURL(v); u != "" {
				emojis[key] = u
			}
		}
	}

	collectFiles(raw["imgs"], &imgs)
	collectEmojis(raw["emojis"])

	imgKeys := []string{"img", "interactive_img", "img_url", "image_url"}
	if out.MsgType == 7 {
		imgKeys = []string{"interactive_img", "img", "img_url", "image_url"}
	}
	var imgURL string
	for _, k := range imgKeys {
		if cand := heyboxNormalizeChatImageURL(stringValue(raw, k)); cand != "" {
			imgURL = cand
			break
		}
	}
	imgW := oopzFirstInt64(raw, 0, "img_width", "width")
	imgH := oopzFirstInt64(raw, 0, "img_height", "height")

	if imgInfo := parseJSONObjectField(raw["img_info"]); imgInfo != nil {
		if imgURL == "" {
			for _, k := range []string{"original_url", "url", "img", "src"} {
				if cand := heyboxNormalizeChatImageURL(stringValue(imgInfo, k)); cand != "" {
					imgURL = cand
					break
				}
			}
		}
		if imgW == 0 {
			imgW = oopzFirstInt64(imgInfo, 0, "width", "w")
		}
		if imgH == 0 {
			imgH = oopzFirstInt64(imgInfo, 0, "height", "h")
		}
	}

	addition := parseJSONObjectField(raw["addition"])
	if addition != nil {
		if imgURL == "" {
			for _, k := range imgKeys {
				if cand := heyboxNormalizeChatImageURL(stringValue(addition, k)); cand != "" {
					imgURL = cand
					break
				}
			}
		}
		if imgURL == "" && (out.MsgType == 2 || out.MsgType == 3 || out.MsgType == 7) {
			imgURL = heyboxNormalizeChatImageURL(stringValue(addition, "url"))
		}
		if eInfo := parseJSONObjectField(addition["emoji_img_info"]); eInfo != nil {
			var eu string
			for _, k := range []string{"original_url", "url", "img", "src"} {
				if cand := heyboxNormalizeChatImageURL(stringValue(eInfo, k)); cand != "" {
					eu = cand
					break
				}
			}
			ew := oopzFirstInt64(eInfo, 0, "width", "w")
			eh := oopzFirstInt64(eInfo, 0, "height", "h")
			if eu != "" {
				if imgURL == "" {
					imgURL = eu
					if imgW == 0 {
						imgW = ew
					}
					if imgH == 0 {
						imgH = eh
					}
				} else {
					upsertHeyboxChatImage(&additionFiles, eu, ew, eh)
				}
			}
		}
		collectEmojis(addition["emoji_info"])
		collectFiles(addition["img_files_info"], &additionFiles)
	}

	if (out.MsgType == 7 || out.MsgType == 3 || out.MsgType == 2) && msgText != "" {
		if direct := heyboxNormalizeChatImageURL(msgText); direct != "" && heyboxHasDirectImageEvidence(direct) {
			if imgURL == "" {
				imgURL = direct
			} else {
				upsertHeyboxChatImage(&imgs, imgURL, imgW, imgH)
				upsertHeyboxChatImage(&imgs, direct, 0, 0)
			}
			msgText = ""
		}
	}

	if imgURL != "" {
		if imgW == 0 || imgH == 0 {
			lw, lh := lookupHeyboxImageDims(additionFiles, imgURL)
			if imgW == 0 {
				imgW = lw
			}
			if imgH == 0 {
				imgH = lh
			}
		}
		upsertHeyboxChatImage(&imgs, imgURL, imgW, imgH)
	}
	for _, af := range additionFiles {
		upsertHeyboxChatImage(&imgs, af.URL, af.Width, af.Height)
	}

	if out.MsgType != 9 && msgText != "" &&
		(strings.Contains(msgText, "![") || strings.Contains(strings.ToLower(msgText), "<img") || strings.Contains(strings.ToLower(msgText), "data-emoji")) {
		msgText = extractHeyboxInlineMedia(msgText, additionFiles, &imgs, emojis)
	}

	if out.MsgType == 9 {
		if fObj := parseJSONObjectField(msgText); fObj != nil {
			out.FileURL = oopzSanitizeURL(stringValue(fObj, "url"))
			out.FileName = oopzFirstString(fObj, "name", "file_name")
			if szStr := stringValue(fObj, "size"); szStr != "" {
				if n, err := strconv.ParseInt(szStr, 10, 64); err == nil {
					out.FileSize = n
				} else {
					out.FileSizeText = szStr
				}
			}
			if out.FileSize == 0 {
				out.FileSize = oopzFirstInt64(fObj, 0, "file_size", "size")
			}
			if out.FileURL != "" || out.FileName != "" {
				msgText = ""
			}
		}
		if out.FileURL == "" {
			if fInfo := parseJSONObjectField(raw["file_info"]); fInfo != nil {
				out.FileURL = oopzSanitizeURL(stringValue(fInfo, "url"))
				if out.FileName == "" {
					out.FileName = oopzFirstString(fInfo, "name", "file_name")
				}
				if out.FileSize == 0 {
					out.FileSize = oopzFirstInt64(fInfo, 0, "file_size", "size")
				}
			}
		}
	}

	// Reply info extraction
	out.ReplyID = idStringValue(raw, "reply_seq")
	if out.ReplyID == "" {
		out.ReplyID = idStringValue(raw, "reply_id")
	}
	out.ReplyNickname = stringValue(raw, "reply_nickname")
	extractReply := func(obj map[string]any) {
		if obj == nil {
			return
		}
		if out.ReplyID == "" {
			for _, k := range []string{"im_seq", "msg_id", "seq"} {
				if v := idStringValue(obj, k); v != "" {
					out.ReplyID = v
					break
				}
			}
		}
		if out.ReplyNickname == "" {
			for _, src := range []map[string]any{obj, mapValue(obj, "sender_info"), mapValue(obj, "user_info"), mapValue(obj, "user")} {
				if src == nil {
					continue
				}
				for _, k := range []string{"nickname", "room_nickname", "username"} {
					if v := stringValue(src, k); v != "" {
						out.ReplyNickname = v
						break
					}
				}
				if out.ReplyNickname != "" {
					break
				}
			}
		}
		if out.ReplyMsg == "" {
			rm := stringValue(obj, "msg")
			mt := intValue(obj, "msg_type")
			if mt == 7 && (rm == "" || heyboxNormalizeChatImageURL(rm) != "") {
				out.ReplyMsg = "[表情]"
			} else if mt == 3 && (rm == "" || heyboxNormalizeChatImageURL(rm) != "") {
				out.ReplyMsg = "[图片]"
			} else if rm == "" && mt == 9 {
				out.ReplyMsg = "[文件]"
			} else {
				out.ReplyMsg = rm
			}
		}
	}

	if rawReply, ok := raw["reply_msg"]; ok && rawReply != nil {
		if s, isStr := rawReply.(string); isStr {
			if obj := parseJSONObjectField(s); obj != nil {
				extractReply(obj)
			} else {
				out.ReplyMsg = s
			}
		} else if obj := parseJSONObjectField(rawReply); obj != nil {
			extractReply(obj)
		}
	} else if obj := parseJSONObjectField(raw["reply_info"]); obj != nil {
		extractReply(obj)
	} else if addition != nil {
		if obj := parseJSONObjectField(addition["reply_msg"]); obj != nil {
			extractReply(obj)
		}
	}

	out.Msg = msgText
	if len(imgs) > 0 {
		out.Images = imgs
	}
	if len(emojis) > 0 {
		out.Emojis = emojis
	}
	return out
}

func fetchHeyboxChatMessages(ctx context.Context, cookie, roomID, channelID, beforeSeq string, limit int64) (heyboxChatMessagesResult, error) {
	if !validRoomID(roomID) || !validRoomID(channelID) {
		return heyboxChatMessagesResult{}, errors.New("房间 ID 或频道 ID 无效")
	}
	if limit <= 0 {
		limit = 40
	}
	if limit > 100 {
		limit = 100
	}
	res, err := getSignedRoomJSON(ctx, cookie, roomID, "/chatroom/v2/channel_msg/list", map[string]string{
		"room_id":    roomID,
		"channel_id": channelID,
		"seq":        strings.TrimSpace(beforeSeq),
		"limit":      strconv.FormatInt(limit, 10),
	})
	if err != nil {
		return heyboxChatMessagesResult{}, err
	}

	var rawList []any
	for _, k := range []string{"msgs", "messages", "list"} {
		if arr, ok := res[k].([]any); ok {
			rawList = arr
			break
		}
	}
	msgs := make([]heyboxChatMessage, 0, len(rawList))
	seen := make(map[string]int, len(rawList))
	for _, item := range rawList {
		if obj, ok := item.(map[string]any); ok {
			m := normalizeHeyboxChatMessage(obj, roomID, channelID)
			dedupKey := m.MessageID
			if dedupKey == "" {
				dedupKey = m.ImSeq
			}
			if dedupKey != "" {
				if idx, exists := seen[dedupKey]; exists {
					msgs[idx] = m
					continue
				}
				seen[dedupKey] = len(msgs)
			}
			msgs = append(msgs, m)
		}
	}
	// Reverse newest-first -> chronological oldest -> newest.
	for i, j := 0, len(msgs)-1; i < j; i, j = i+1, j-1 {
		msgs[i], msgs[j] = msgs[j], msgs[i]
	}
	return heyboxChatMessagesResult{
		RoomID:    roomID,
		ChannelID: channelID,
		Messages:  msgs,
	}, nil
}

func sendHeyboxChatMessage(ctx context.Context, cookie, roomID, channelID string, channelType int64, content, replyID string) (heyboxChatSendResult, error) {
	if !validRoomID(roomID) || !validRoomID(channelID) {
		return heyboxChatSendResult{}, errors.New("房间 ID 或频道 ID 无效")
	}
	text := strings.TrimSpace(content)
	if text == "" {
		return heyboxChatSendResult{}, errors.New("消息内容不能为空")
	}
	if len(text) > 8000 {
		return heyboxChatSendResult{}, errors.New("消息内容过长")
	}
	if channelType <= 0 {
		channelType = 1
	}
	ackID := fmt.Sprintf("%d%06d", time.Now().UnixMilli(), randomUint32()%1000000)
	payload := map[string]any{
		"room_id":        roomID,
		"channel_id":     channelID,
		"channel_type":   channelType,
		"msg_type":       4,
		"msg":            text,
		"heychat_ack_id": ackID,
		"reply_id":       strings.TrimSpace(replyID),
		"addition":       "{}",
	}
	if tokenID := cookieValue(cookie, "x_xhh_tokenid"); tokenID != "" {
		payload["x_xhh_tokenid"] = tokenID
	}
	res, err := postSignedRoomJSON(ctx, cookie, roomID, "/chatroom/v2/channel_msg/send", payload)
	if err != nil {
		return heyboxChatSendResult{}, err
	}
	msgID := idStringValue(res, "msg_id")
	imSeq := idStringValue(res, "im_seq")
	if msgID == "" {
		msgID = imSeq
	}
	if imSeq == "" {
		imSeq = msgID
	}
	return heyboxChatSendResult{
		MessageID:    msgID,
		ImSeq:        imSeq,
		HeychatAckID: ackID,
	}, nil
}

func revokeHeyboxChatMessage(ctx context.Context, cookie, roomID, channelID, msgID string) error {
	if !validRoomID(roomID) || !validRoomID(channelID) {
		return errors.New("房间 ID 或频道 ID 无效")
	}
	mid := strings.TrimSpace(msgID)
	if mid == "" || len(mid) > 128 {
		return errors.New("消息 ID 无效")
	}
	payload := map[string]any{
		"msg_id":     mid,
		"room_id":    roomID,
		"channel_id": channelID,
		"to_user_id": "",
	}
	_, err := postSignedRoomJSON(ctx, cookie, roomID, "/chatroom/v2/channel_msg/delete", payload)
	return err
}
