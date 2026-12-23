package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type roomOption struct {
	Avatar  string         `json:"avatar,omitempty"`
	Count   *int           `json:"count,omitempty"`
	Members []memberOption `json:"members"`
	RoomID  string         `json:"room_id"`
	Name    string         `json:"name"`
}

type channelOption struct {
	ChannelID   string         `json:"channel_id"`
	Name        string         `json:"name"`
	ChannelType int            `json:"channel_type,omitempty"`
	GroupID     string         `json:"group_id,omitempty"`
	Count       int            `json:"count"`
	Members     []memberOption `json:"members"`
}

type memberOption struct {
	Avatar   string `json:"avatar,omitempty"`
	Sharing  bool   `json:"sharing"`
	UserID   string `json:"user_id"`
	Nickname string `json:"nickname"`
}

type channelSocket struct {
	*webSocket
	roomID, wsID string
}

type voiceSession struct {
	changed       atomic.Bool
	channelExited atomic.Bool
	id, channelID string
	userID        string
	*channelSocket
	active          atomic.Bool
	closing         atomic.Bool
	screenOnce      sync.Once
	screenSem       chan struct{}
	screenReport    *screenAnnouncement
	cancelMu        sync.Mutex
	screenCancel    context.CancelFunc
	screenCancelSeq uint64
}

type credentials struct {
	Session string `json:"session_id"`
	Channel string `json:"channel_id"`
	User    string `json:"user_id"`
	App     string `json:"app_id"`
	Token   string `json:"token"`
}

func discoverRoom(ctx context.Context, cookie, roomID string) ([]channelOption, error) {
	ws, channels, err := openRoom(ctx, cookie, roomID)
	if err != nil {
		return nil, err
	}
	defer ws.Close()
	return channels, nil
}

func joinVoice(ctx context.Context, cookie, roomID, channelID string, rtcOnly bool) (*voiceSession, credentials, error) {
	ws, channels, err := openRoom(ctx, cookie, roomID)
	if err != nil {
		return nil, credentials{}, err
	}
	return joinChannel(ctx, ws, channels, channelID, cookieValue(cookie, "user_heybox_id"), rtcOnly)
}

func acquireCredential(ctx context.Context, cookie, roomID, channelID string, requireEmpty bool) (credentials, error) {
	ws, channels, err := openRoom(ctx, cookie, roomID)
	if err != nil {
		return credentials{}, err
	}
	return acquireChannel(ctx, ws, channels, channelID, cookieValue(cookie, "user_heybox_id"), requireEmpty)
}

func findChannel(channels []channelOption, channelID string) (channelOption, bool) {
	for _, channel := range channels {
		if channel.ChannelID == channelID {
			return channel, true
		}
	}
	return channelOption{}, false
}

func writeExitChannel(ws *channelSocket, channelID string) error {
	return ws.WriteJSON(map[string]any{
		"id":     2,
		"method": "chatroom/channel/exit_channel",
		"params": map[string]string{"room_id": ws.roomID, "channel_id": channelID, "ws_id": ws.wsID},
	})
}

func acquireChannel(ctx context.Context, ws *channelSocket, channels []channelOption, channelID, userID string, requireEmpty bool) (credentials, error) {
	defer ws.Close()
	stop := context.AfterFunc(ctx, func() { ws.Close() })
	defer stop()
	target, ok := findChannel(channels, channelID)
	if !ok {
		return credentials{}, errors.New("房间没有此语音频道")
	}
	if requireEmpty && (target.Count > 0 || len(target.Members) > 0) {
		return credentials{}, errors.New("频道当前有人，已取消预取凭据")
	}
	params := map[string]any{"room_id": ws.roomID, "channel_id": channelID, "ws_id": ws.wsID, "use_audio": 1}
	if err := ws.WriteJSON(map[string]any{"id": 1, "method": "chatroom/channel/enter_channel", "params": params}); err != nil {
		return credentials{}, err
	}
	rpc, err := waitRPC(ws.webSocket, 1, 15*time.Second)
	if err != nil {
		return credentials{}, err
	}
	if stringValue(rpc, "status") != "ok" {
		return credentials{}, errors.New("服务器拒绝进入语音频道")
	}
	result := mapValue(rpc, "result")
	c := credentials{Channel: channelID, User: userID, App: stringValue(result, "app_id"), Token: stringValue(result, "token")}
	if stringValue(result, "api_type") != "volc" || c.App == "" || c.Token == "" {
		return credentials{}, errors.New("频道未返回可用的火山 RTC 凭据")
	}
	if err := writeExitChannel(ws, channelID); err != nil {
		return credentials{}, fmt.Errorf("发送频道退出信令失败: %w", err)
	}
	// Require server acknowledgement of exit_channel before reporting stealth prefetch success.
	exitAck, err := waitRPC(ws.webSocket, 2, 3*time.Second)
	if err != nil {
		return credentials{}, fmt.Errorf("等待频道退出信令确认失败: %w", err)
	}
	if stringValue(exitAck, "status") != "ok" {
		return credentials{}, errors.New("服务器拒绝频道退出信令，已中止预取以保护隐身")
	}
	if !stop() {
		return credentials{}, ctx.Err()
	}
	return c, nil
}

func joinChannel(ctx context.Context, ws *channelSocket, channels []channelOption, channelID, userID string, rtcOnly bool) (*voiceSession, credentials, error) {
	roomID := ws.roomID
	joined := false
	defer func() {
		if !joined {
			ws.Close()
		}
	}()
	stop := context.AfterFunc(ctx, func() { ws.Close() })
	defer stop()
	if _, ok := findChannel(channels, channelID); !ok {
		return nil, credentials{}, errors.New("房间没有此语音频道")
	}
	params := map[string]any{"room_id": roomID, "channel_id": channelID, "ws_id": ws.wsID, "use_audio": 1}
	if err := ws.WriteJSON(map[string]any{"id": 1, "method": "chatroom/channel/enter_channel", "params": params}); err != nil {
		return nil, credentials{}, err
	}
	rpc, err := waitRPC(ws.webSocket, 1, 15*time.Second)
	if err != nil {
		return nil, credentials{}, err
	}
	if stringValue(rpc, "status") != "ok" {
		return nil, credentials{}, errors.New("服务器拒绝进入语音频道")
	}
	result := mapValue(rpc, "result")
	c := credentials{Session: randomHex(18), Channel: channelID, User: userID, App: stringValue(result, "app_id"), Token: stringValue(result, "token")}
	if stringValue(result, "api_type") != "volc" || c.App == "" || c.Token == "" {
		return nil, credentials{}, errors.New("频道未返回可用的火山 RTC 凭据")
	}
	if rtcOnly {
		if err := writeExitChannel(ws, channelID); err != nil {
			return nil, credentials{}, fmt.Errorf("发送频道退出信令失败: %w", err)
		}
		exitAck, err := waitRPC(ws.webSocket, 2, 3*time.Second)
		if err != nil {
			_ = writeExitChannel(ws, channelID)
			return nil, credentials{}, fmt.Errorf("频道退出信令未被服务端确认，已中止以保护隐身: %w", err)
		}
		if stringValue(exitAck, "status") != "ok" {
			return nil, credentials{}, errors.New("服务器拒绝频道退出信令，已中止以保护隐身")
		}
	}
	if !stop() {
		if !rtcOnly {
			_ = writeExitChannel(ws, channelID)
		}
		return nil, credentials{}, ctx.Err()
	}
	sess := &voiceSession{id: c.Session, channelID: channelID, userID: userID, channelSocket: ws}
	if rtcOnly {
		sess.channelExited.Store(true)
	}
	sess.active.Store(true)
	joined = true
	go sess.maintain()
	return sess, c, nil
}

// Preserve the platform channel membership for the lifetime of the media session.
func (s *voiceSession) maintain() {
	defer s.active.Store(false)
	defer s.Close()
	done := make(chan struct{})
	defer close(done)
	go func() {
		ticker := time.NewTicker(25 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-done:
				return
			case <-ticker.C:
				if err := s.writeFrame(1, []byte("PING")); err != nil {
					s.Close()
					return
				}
			}
		}
	}()
	for {
		frame, err := s.readText(80 * time.Second)
		if err != nil {
			return
		}
		if string(frame) != "PING" {
			var event map[string]json.RawMessage
			if json.Unmarshal(frame, &event) == nil && event != nil && (event["id"] == nil || event["method"] != nil) {
				s.changed.Store(true)
			}
			continue
		}
		if err := s.writeFrame(1, []byte("PONG")); err != nil {
			return
		}
	}
}

func (s *voiceSession) close() {
	s.closing.Store(true)
	wasActive := s.active.Swap(false)
	// Cancel any in-flight screen-share HTTP request immediately so teardown stays bounded.
	s.cancelScreenRequest()
	// Always attempt idempotent HTTP /screen_share/end cleanup even if the WebSocket already dropped.
	endCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	_ = s.endScreenShareTerminal(endCtx)
	cancel()
	if wasActive && !s.channelExited.Swap(true) && s.channelSocket != nil && s.channelSocket.webSocket != nil {
		_ = writeExitChannel(s.channelSocket, s.channelID)
	}
	if s.channelSocket != nil && s.channelSocket.webSocket != nil {
		_ = s.Close()
	}
}

func openRoom(ctx context.Context, cookie, roomID string) (*channelSocket, []channelOption, error) {
	ws, channels, _, err := openRoomWithSnapshot(ctx, cookie, roomID)
	return ws, channels, err
}

func openRoomWithSnapshot(ctx context.Context, cookie, roomID string) (*channelSocket, []channelOption, map[string]any, error) {
	if !validRoomID(roomID) {
		return nil, nil, nil, errors.New("invalid room ID")
	}
	userID := cookieValue(cookie, "user_heybox_id")
	if userID == "" {
		return nil, nil, nil, errors.New("Cookie 中缺少 user_heybox_id")
	}
	wsID, err := fetchWSID(ctx, cookie, userID, roomID)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("获取 ws_id 失败: %w", err)
	}
	ws, err := dialWebSocket(ctx, signedWebSocketURL(wsID), cookie)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("连接信令失败: %w", err)
	}
	stopOnCancel := context.AfterFunc(ctx, func() { _ = ws.Close() })
	defer stopOnCancel()
	if err := ws.WriteJSON(map[string]any{"id": 0, "method": "chatroom/channel/enter_channel", "params": map[string]any{"room_id": roomID, "ws_id": wsID}}); err != nil {
		_ = ws.Close()
		return nil, nil, nil, err
	}
	rpc, err := waitRPC(ws, 0, 15*time.Second)
	if err != nil {
		_ = ws.Close()
		return nil, nil, nil, err
	}
	if stringValue(rpc, "status") != "ok" {
		_ = ws.Close()
		return nil, nil, nil, errors.New("检测房间失败: " + stringValue(rpc, "msg"))
	}
	result := mapValue(rpc, "result")
	return &channelSocket{webSocket: ws, roomID: roomID, wsID: wsID}, audioChannelOptions(result), result, nil
}

func validRoomID(roomID string) bool {
	if len(roomID) < 1 || len(roomID) > 64 {
		return false
	}
	for _, ch := range roomID {
		if ch < '0' || ch > '9' {
			return false
		}
	}
	return true
}

func avatarURL(profile map[string]any, keys ...string) string {
	for _, key := range keys {
		raw := strings.TrimSpace(stringValue(profile, key))
		if strings.HasPrefix(raw, "//") {
			raw = "https:" + raw
		}
		u, err := url.Parse(raw)
		if err == nil && u.Hostname() != "" && u.User == nil && (u.Scheme == "https" || u.Scheme == "http") {
			u.Scheme = "https"
			return u.String()
		}
	}
	return ""
}

func parseMemberOptions(value any) []memberOption {
	raw, _ := value.([]any)
	members := make([]memberOption, 0, len(raw))
	for _, entry := range raw {
		member, _ := entry.(map[string]any)
		item := memberOption{Sharing: len(mapValue(member, "screen_share_info")) > 0}
		for _, profile := range []map[string]any{member, mapValue(member, "user_info"), mapValue(member, "user")} {
			if item.UserID == "" {
				item.UserID = idStringValue(profile, "user_id")
			}
			if item.UserID == "" {
				item.UserID = idStringValue(profile, "userid")
			}
			if item.Nickname == "" {
				item.Nickname = stringValue(profile, "nickname")
			}
			if item.Avatar == "" {
				item.Avatar = avatarURL(profile, "avatar", "avatar_url", "avatar_thumb")
			}
		}
		if item.UserID != "" {
			members = append(members, item)
		}
	}
	return members
}

func audioChannelOptions(result map[string]any) []channelOption {
	view := mapValue(result, "view")
	channels, _ := view["channels_v2"].([]any)
	profiles := make(map[string]memberOption)
	for _, member := range parseMemberOptions(view["members"]) {
		profiles[member.UserID] = member
	}
	options := make([]channelOption, 0)
	for _, raw := range channels {
		channel, _ := raw.(map[string]any)
		chType := intValue(channel, "channel_type")
		if chType != 0 && chType != 4 {
			continue
		}
		id := idStringValue(channel, "channel_id")
		if id == "" {
			continue
		}
		name := stringValue(channel, "channel_name")
		if name == "" {
			name = stringValue(channel, "name")
		}
		if name == "" {
			name = "语音频道 " + id
		}
		members := parseMemberOptions(channel["members"])
		for i, member := range members {
			if member.Avatar == "" {
				members[i].Avatar = profiles[member.UserID].Avatar
			}
			if member.Nickname == "" {
				members[i].Nickname = profiles[member.UserID].Nickname
			}
		}
		count := intValue(channel, "audio_count")
		if count < len(members) {
			count = len(members)
		}
		options = append(options, channelOption{
			ChannelID:   id,
			Name:        name,
			ChannelType: chType,
			GroupID:     normalizeParentID(channel),
			Count:       count,
			Members:     members,
		})
	}
	return options
}

func safeSessionError(err error) string {
	msg := signedURLPattern.ReplaceAllString(err.Error(), "[连接地址已隐藏]")
	if len(msg) > 300 {
		msg = msg[:300]
	}
	return msg
}

var signedURLPattern = regexp.MustCompile(`(?i)\b(?:https?|wss?)://[^\s"'<>]+`)
