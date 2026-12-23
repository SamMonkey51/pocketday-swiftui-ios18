package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestHeyboxSnapshotParsing(t *testing.T) {
	result := map[string]any{
		"view": map[string]any{
			"channels_v2": []any{
				map[string]any{"channel_id": "10", "channel_name": "综合分组", "channel_type": json.Number("3")},
				map[string]any{"channel_id": "100", "channel_name": "公告", "channel_type": json.Number("1"), "parent_id": "10"},
				map[string]any{"channel_id": "101", "channel_name": "闲聊", "channel_type": json.Number("2"), "parent_id": "10"},
				map[string]any{"channel_id": "200", "channel_name": "开黑房", "channel_type": json.Number("0"), "parent_id": "10", "audio_count": json.Number("2")},
				map[string]any{"channel_id": "201", "channel_name": "舞台房", "channel_type": json.Number("4"), "parent_id": "10"},
			},
		},
	}

	groups := channelGroupOptions(result)
	if len(groups) != 1 || groups[0].GroupID != "10" || groups[0].Name != "综合分组" {
		t.Fatalf("unexpected groups: %+v", groups)
	}
	voice := audioChannelOptions(result)
	if len(voice) != 2 || voice[0].ChannelID != "200" || voice[1].ChannelID != "201" || voice[0].GroupID != "10" {
		t.Fatalf("unexpected voice channels: %+v", voice)
	}
	texts := textChannelOptions(result)
	if len(texts) != 2 || texts[0].ChannelID != "100" || texts[0].ChannelType != 1 || texts[1].ChannelID != "101" || texts[1].ChannelType != 2 {
		t.Fatalf("unexpected text channels: %+v", texts)
	}
}

func TestHeyboxChatMessageNormalizationAndHTTP(t *testing.T) {
	var sentPayload map[string]any
	var deletedPayload map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/chatroom/v2/channel_msg/list":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status": "ok",
				"result": map[string]any{
					"msgs": []any{
						// Newest first (server order)
						map[string]any{
							"msg_id":       "2002",
							"im_seq":       "2002",
							"channel_type": 1,
							"msg_type":     4,
							"msg":          "看看这个 ![pic](https://chat.max-c.com/pic/demo.png)",
							"send_time":    1700000020,
							"sender_info":  map[string]any{"user_id": "99", "nickname": "Alice"},
							"addition":     `{"img_files_info":[{"url":"https://chat.max-c.com/pic/demo.png","width":1280,"height":720}]}`,
							"reply_msg":    `{"im_seq":"2001","msg":"hello","sender_info":{"nickname":"Bob"}}`,
						},
						map[string]any{
							"msg_id":       "2001",
							"im_seq":       "2001",
							"channel_type": 1,
							"msg_type":     7,
							"msg":          "https://chat.max-c.com/stickers/cat.gif",
							"send_time":    1700000010,
							"sender_info":  map[string]any{"user_id": "88", "nickname": "Bob"},
						},
					},
				},
			})
		case "/chatroom/v2/channel_msg/send":
			_ = json.NewDecoder(r.Body).Decode(&sentPayload)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status": "ok",
				"result": map[string]any{"msg_id": "2003", "im_seq": "2003"},
			})
		case "/chatroom/v2/channel_msg/delete":
			_ = json.NewDecoder(r.Body).Decode(&deletedPayload)
			_ = json.NewEncoder(w).Encode(map[string]any{"status": "ok"})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	orig := heyboxBaseHTTP
	heyboxBaseHTTP = srv.URL
	defer func() { heyboxBaseHTTP = orig }()

	cookie := "user_heybox_id=99; x_xhh_tokenid=tok123"
	res, err := fetchHeyboxChatMessages(context.Background(), cookie, "12345", "67890", "", 40)
	if err != nil {
		t.Fatalf("fetchHeyboxChatMessages error: %v", err)
	}
	if len(res.Messages) != 2 {
		t.Fatalf("expected 2 messages, got %d", len(res.Messages))
	}
	// Chronological order: 2001 then 2002
	if res.Messages[0].MessageID != "2001" || !res.Messages[0].IsSticker || len(res.Messages[0].Images) != 1 || res.Messages[0].Msg != "" {
		t.Fatalf("unexpected sticker msg: %+v", res.Messages[0])
	}
	if res.Messages[1].MessageID != "2002" || res.Messages[1].Msg != "看看这个" || len(res.Messages[1].Images) != 1 ||
		res.Messages[1].Images[0].Width != 1280 || res.Messages[1].ReplyNickname != "Bob" || res.Messages[1].ReplyMsg != "hello" {
		t.Fatalf("unexpected text+image msg: %+v", res.Messages[1])
	}

	sendRes, err := sendHeyboxChatMessage(context.Background(), cookie, "12345", "67890", 1, "你好", "2002")
	if err != nil || sendRes.MessageID != "2003" {
		t.Fatalf("send failed: res=%+v err=%v", sendRes, err)
	}
	if sentPayload["x_xhh_tokenid"] != "tok123" || sentPayload["reply_id"] != "2002" {
		t.Fatalf("unexpected sent payload: %+v", sentPayload)
	}

	if err := revokeHeyboxChatMessage(context.Background(), cookie, "12345", "67890", "2003"); err != nil {
		t.Fatalf("revoke failed: %v", err)
	}
	if deletedPayload["msg_id"] != "2003" {
		t.Fatalf("unexpected delete payload: %+v", deletedPayload)
	}
}

func TestOopzChatMarkdownStripAndDedupAndEmptyGroup(t *testing.T) {
	// 1. Oopz inline markdown stripping + ThumbImage/RawImage dedup
	rawMsg := map[string]any{
		"messageId": "m1",
		"person":    "u1",
		"content":   "看图 ![image](/cos/pic1.png)",
		"timestamp": json.Number("1700000000000"),
		"attachments": []any{
			map[string]any{
				"attachmentType": "ThumbImage",
				"fileKey":        "/cos/pic1.png",
				"url":            "https://cdn.oopz.cn/cos/pic1_thumb.png?sign=aaa",
				"width":          json.Number("200"),
				"height":         json.Number("150"),
			},
			map[string]any{
				"attachmentType": "RawImage",
				"fileKey":        "/cos/pic1.png",
				"url":            "https://cdn.oopz.cn/cos/pic1.png?sign=bbb",
				"width":          json.Number("1920"),
				"height":         json.Number("1080"),
			},
		},
	}
	parsed := parseOopzChatMessage("area1", "ch1", rawMsg)
	if parsed.Msg != "看图" {
		t.Fatalf("expected stripped msg '看图', got %q", parsed.Msg)
	}
	if len(parsed.Images) != 1 || parsed.Images[0].Width != 1920 {
		t.Fatalf("expected single RawImage (1920w), got %+v", parsed.Images)
	}

	// 2. Empty group in Oopz area snapshot must NOT become a fake voice channel
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/client/v1/area/v1/detail/v1/channels":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code": "200",
				"data": map[string]any{
					"groups": []any{
						map[string]any{"id": "g_empty", "name": "空分组", "channels": []any{}},
						map[string]any{
							"id":   "g_main",
							"name": "主分组",
							"channels": []any{
								map[string]any{"channelId": "c_txt", "name": "文字区", "type": "TEXT"},
								map[string]any{"channelId": "c_gim", "name": "公告区", "type": "GIM"},
								map[string]any{"channelId": "c_voice", "name": "语音房", "type": "VOICE"},
							},
						},
					},
				},
			})
		case "/area/v3/channel/membersByChannels":
			_ = json.NewEncoder(w).Encode(map[string]any{"code": "200", "data": []any{}})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	orig := oopzGatewayBase
	oopzGatewayBase = srv.URL
	defer func() { oopzGatewayBase = orig }()

	snap, err := fetchOopzAreaSnapshot(context.Background(), oopzAuth{UID: "u1", Signature: "sig"}, "area1")
	if err != nil {
		t.Fatalf("fetchOopzAreaSnapshot failed: %v", err)
	}
	if len(snap.Groups) != 2 {
		t.Fatalf("expected 2 groups, got %+v", snap.Groups)
	}
	if len(snap.VoiceChannels) != 1 || snap.VoiceChannels[0].ChannelID != "c_voice" {
		t.Fatalf("empty group leaked into voice channels: %+v", snap.VoiceChannels)
	}
	if len(snap.TextChannels) != 2 {
		t.Fatalf("expected 2 text channels, got %+v", snap.TextChannels)
	}
}
