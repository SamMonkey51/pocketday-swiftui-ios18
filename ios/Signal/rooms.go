package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
)

// fetchAccountRooms follows the web client's folder/folders endpoint. These are
// the rooms shown under the signed-in account's folders, not public discovery.
func fetchAccountRooms(ctx context.Context, cookie string) ([]roomOption, error) {
	userID := cookieValue(cookie, "user_heybox_id")
	if userID == "" {
		return nil, errors.New("Cookie 中缺少 user_heybox_id")
	}
	const path = "/chatroom/v2/folder/folders"
	query := commonQuery(userID)
	query.Set("_notip", "true")
	signQuery(path, query)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, profileChatBase+path+"?"+query.Encode(), nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json, text/plain, */*")
	req.Header.Set("Cookie", cookie)
	req.Header.Set("Referer", profileChatBase+"/app/")
	req.Header.Set("User-Agent", userAgent)
	resp, err := accountHTTP.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("房间列表 HTTP %d", resp.StatusCode)
	}
	var envelope map[string]any
	decoder := json.NewDecoder(io.LimitReader(resp.Body, 4<<20))
	decoder.UseNumber()
	if err := decoder.Decode(&envelope); err != nil {
		return nil, err
	}
	if stringValue(envelope, "status") != "ok" {
		return nil, errors.New("获取账号房间列表失败")
	}
	return parseAccountRooms(envelope), nil
}

func parseAccountRooms(envelope map[string]any) []roomOption {
	folders, _ := mapValue(envelope, "result")["folders"].([]any)
	seen := make(map[string]bool)
	rooms := make([]roomOption, 0)
	for _, rawFolder := range folders {
		folder, _ := rawFolder.(map[string]any)
		items, _ := folder["rooms"].([]any)
		for _, rawRoom := range items {
			room, _ := rawRoom.(map[string]any)
			id := stringValue(room, "room_id")
			if !validRoomID(id) || seen[id] {
				continue
			}
			seen[id] = true
			name := stringValue(room, "room_name")
			if name == "" {
				name = "房间 " + id
			}
			option := roomOption{Avatar: avatarURL(room, "room_avatar", "room_icon", "icon", "avatar", "avatar_url"), RoomID: id, Name: name, Members: parseMemberOptions(room["members"])}
			if room["audio_count"] != nil || len(option.Members) > 0 {
				count := max(intValue(room, "audio_count"), len(option.Members))
				option.Count = &count
			}
			rooms = append(rooms, option)
		}
	}
	return rooms
}
