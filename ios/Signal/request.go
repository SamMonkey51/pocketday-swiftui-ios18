package main

import (
	"context"
	"errors"
	"sync"
	"time"
)

var mobileSessions sync.Map

type mobileRequest struct {
	Action       string `json:"action"`
	Cookie       string `json:"cookie"`
	Room         string `json:"room"`
	Channel      string `json:"channel"`
	Session      string `json:"session"`
	RTCOnly      bool   `json:"rtc_only"`
	RequireEmpty bool   `json:"require_empty"`
}

func mobileCall(req mobileRequest) (any, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 35*time.Second)
	defer cancel()
	switch req.Action {
	case "rooms":
		return fetchAccountRooms(ctx, req.Cookie)
	case "channels":
		return discoverRoom(ctx, req.Cookie, req.Room)
	case "acquire":
		if req.Cookie == "" || req.Room == "" || req.Channel == "" {
			return nil, errors.New("账号或频道信息缺失")
		}
		return acquireCredential(ctx, req.Cookie, req.Room, req.Channel, req.RequireEmpty)
	case "join":
		if req.Cookie == "" || req.Room == "" || req.Channel == "" {
			return nil, errors.New("账号或频道信息缺失")
		}
		session, credentials, err := joinVoice(ctx, req.Cookie, req.Room, req.Channel, req.RTCOnly)
		if err != nil {
			return nil, err
		}
		mobileSessions.Store(session.id, session)
		return credentials, nil
	case "changed":
		value, ok := mobileSessions.Load(req.Session)
		return ok && value.(*voiceSession).changed.Swap(false), nil
	case "status":
		value, ok := mobileSessions.Load(req.Session)
		return ok && value.(*voiceSession).active.Load(), nil
	case "leave":
		if value, ok := mobileSessions.LoadAndDelete(req.Session); ok {
			value.(*voiceSession).close()
		}
		return true, nil
	default:
		return nil, errors.New("未知操作")
	}
}

func main() {}
