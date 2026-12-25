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
	Cookie       string   `json:"cookie"`
	Room         string   `json:"room"`
	Rooms        []string `json:"rooms"`
	Channel      string   `json:"channel"`
	ChannelType  int64    `json:"channel_type"`
	Session      string `json:"session"`
	RTCOnly      bool   `json:"rtc_only"`
	RequireEmpty bool   `json:"require_empty"`
	PhoneCode    string `json:"phone_code"`
	PhoneNum     string `json:"phone_num"`
	Code         string `json:"code"`
	Password     string `json:"password"`
	Ticket       string   `json:"ticket"`
	Randstr      string   `json:"randstr"`
	XhhTokenID   string   `json:"x_xhh_tokenid"`
	SmDeviceID   string   `json:"sm_device_id"`
	QR           string   `json:"qr"`
	UID          string   `json:"uid"`
	Signature    string   `json:"signature"`
	Token        string   `json:"token"`
	DeviceID     string   `json:"device_id"`
	Stealth      bool     `json:"stealth"`
	IsInvite     bool     `json:"is_invite"`
	Anchor       string   `json:"anchor"`
	OptType      string   `json:"opt_type"`
	UIDs         []string `json:"uids"`
	BeforeID     string   `json:"before_id"`
	Size         int64    `json:"size"`
	OffsetStart  int64    `json:"offset_start"`
	OffsetEnd    int64    `json:"offset_end"`
	Content      string   `json:"content"`
	MessageID    string   `json:"message_id"`
	ReferenceID  string   `json:"reference_id"`
	TimestampMS  int64    `json:"timestamp_ms"`
	Resolution   int64    `json:"resolution"`
	FrameRate    int64    `json:"frame_rate"`
}

func mobileCall(req mobileRequest) (any, error) {
	data, _, err := mobileCallWithMeta(req)
	return data, err
}

func mobileCallWithMeta(req mobileRequest) (any, *oopzSignatureRotation, error) {
	baseCtx, cancel := context.WithTimeout(context.Background(), 35*time.Second)
	defer cancel()
	sink := &oopzRotationSink{}
	ctx := withOopzRotationSink(baseCtx, sink)
	data, err := mobileCallCtx(ctx, req)
	sink.mu.Lock()
	rotated := sink.rotated
	sink.mu.Unlock()
	return data, rotated, err
}

func mobileCallCtx(ctx context.Context, req mobileRequest) (any, error) {
	switch req.Action {
	case "rooms":
		return fetchAccountRooms(ctx, req.Cookie)
	case "channels":
		return discoverRoom(ctx, req.Cookie, req.Room)
	case "heybox_room_snapshot":
		return discoverHeyboxRoomSnapshot(ctx, req.Cookie, req.Room)
	case "heybox_chat_messages":
		return fetchHeyboxChatMessages(ctx, req.Cookie, req.Room, req.Channel, req.BeforeID, req.Size)
	case "heybox_chat_send":
		return sendHeyboxChatMessage(ctx, req.Cookie, req.Room, req.Channel, req.ChannelType, req.Content, req.ReferenceID)
	case "heybox_chat_revoke":
		return true, revokeHeyboxChatMessage(ctx, req.Cookie, req.Room, req.Channel, req.MessageID)
	case "profile":
		rooms := append([]string(nil), req.Rooms...)
		if req.Room != "" {
			rooms = append(rooms, req.Room)
		}
		return fetchAccountProfile(ctx, req.Cookie, rooms)
	case "login_device_token":
		return resolveDeviceToken(ctx, req.SmDeviceID)
	case "login_sms_send":
		return sendLoginSMS(ctx, req.PhoneCode, req.PhoneNum, req.Ticket, req.Randstr, req.XhhTokenID, req.SmDeviceID, req.Cookie)
	case "login_sms":
		return loginWithSMS(ctx, req.PhoneCode, req.PhoneNum, req.Code, req.Ticket, req.Randstr, req.XhhTokenID, req.SmDeviceID, req.Cookie)
	case "login_password":
		return loginWithPassword(ctx, req.PhoneCode, req.PhoneNum, req.Password, req.Ticket, req.Randstr, req.XhhTokenID, req.SmDeviceID, req.Cookie)
	case "login_qr":
		return fetchLoginQR(ctx, req.XhhTokenID, req.Cookie)
	case "login_qr_poll":
		return pollLoginQR(ctx, req.QR, req.XhhTokenID, req.Cookie)
	case "login_renew":
		return renewHeyboxCookie(ctx, req.Cookie)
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
	case "screen_share_start":
		value, ok := mobileSessions.Load(req.Session)
		if !ok {
			return nil, errors.New("请先在共享频道保留房间信令")
		}
		return true, value.(*voiceSession).startOrUpdateScreenShare(ctx, req.Cookie, req.Resolution, req.FrameRate)
	case "screen_share_end":
		value, ok := mobileSessions.Load(req.Session)
		if !ok {
			return true, nil
		}
		return true, value.(*voiceSession).endScreenShare(ctx)
	case "oopz_sms_send":
		return sendOopzSMS(ctx, req.PhoneCode, req.PhoneNum, req.Ticket, req.Randstr, req.DeviceID)
	case "oopz_sms_login":
		return loginOopzSMS(ctx, req.PhoneCode, req.PhoneNum, req.Code, req.DeviceID)
	case "oopz_password_login":
		return loginOopzPassword(ctx, req.PhoneCode, req.PhoneNum, req.Password, req.DeviceID)
	case "oopz_auto_login":
		return autoLoginOopz(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID})
	case "oopz_qr_create":
		return createOopzQR(ctx, req.DeviceID)
	case "oopz_qr_poll":
		return pollOopzQR(ctx, req.QR, req.DeviceID)
	case "oopz_qr_cancel":
		return true, cancelOopzQR(ctx, req.QR, req.DeviceID)
	case "oopz_stealth":
		return true, setOopzStealth(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID}, req.Stealth)
	case "oopz_person_infos":
		return fetchOopzPersonInfos(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID}, req.UIDs)
	case "oopz_areas":
		return fetchOopzAreas(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID})
	case "oopz_area_find":
		return findOopzArea(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID}, req.Code, req.IsInvite)
	case "oopz_channels":
		return fetchOopzChannels(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID}, req.Room)
	case "oopz_area_snapshot":
		return fetchOopzAreaSnapshot(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID}, req.Room)
	case "oopz_members":
		return fetchOopzAreaMembers(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID}, req.Room, req.OffsetStart, req.OffsetEnd)
	case "oopz_chat_messages":
		return fetchOopzChatMessages(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID}, req.Room, req.Channel, req.BeforeID, req.Size)
	case "oopz_chat_send":
		return sendOopzChatMessage(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID}, req.Room, req.Channel, req.Content, req.ReferenceID)
	case "oopz_chat_recall":
		return true, recallOopzChatMessage(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID}, req.Room, req.Channel, req.MessageID, req.TimestampMS)
	case "oopz_enter":
		return enterOopzVoiceChannel(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID}, req.Room, req.Channel, req.Password, req.RTCOnly)
	case "oopz_quit":
		return true, quitOopzVoiceChannel(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID}, req.Room, req.Channel)
	case "oopz_screen_sign":
		return fetchOopzScreenShareSign(ctx, oopzAuth{UID: req.UID, Signature: req.Signature, DeviceID: req.DeviceID}, req.OptType, req.Channel, req.Anchor)
	case "oopz_token_uid":
		return map[string]string{"uid": extractAgoraAccessToken2UID(req.Token)}, nil
	default:
		return nil, errors.New("未知操作")
	}
}

func main() {}
