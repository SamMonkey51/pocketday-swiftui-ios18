package main

import (
	"bufio"
	"context"
	"encoding/json"
	"net"
	"testing"
	"time"
)

// Exercise the user's channel entry/exit through framed socket messages. A
// healthy session must retain its signaling socket until the user leaves.
func TestChannelSession(t *testing.T) {
	for _, tc := range []struct {
		name       string
		status     string
		disconnect bool
	}{{"leave", "ok", false}, {"network loss", "ok", true}, {"access denied", "denied", false}} {
		t.Run(tc.name, func(t *testing.T) {
			local, remote := net.Pipe()
			defer local.Close()
			defer remote.Close()
			client := &channelSocket{webSocket: &webSocket{conn: local, r: bufio.NewReader(local)}, roomID: "12", wsID: "sid"}
			server := &webSocket{conn: remote, r: bufio.NewReader(remote)}
			serverDone := make(chan error, 1)
			go func() {
				payload, err := server.readText(time.Second)
				if err != nil {
					serverDone <- err
					return
				}
				var request struct {
					Method string
					Params map[string]any
				}
				err = json.Unmarshal(payload, &request)
				if err != nil {
					serverDone <- err
					return
				}
				if request.Method != "chatroom/channel/enter_channel" || request.Params["room_id"] != "12" || request.Params["channel_id"] != "34" {
					t.Errorf("unexpected join %s", payload)
				}
				err = server.WriteJSON(map[string]any{"id": 1, "status": tc.status, "result": map[string]string{"app_id": "app", "token": "test", "api_type": "volc"}})
				if err != nil || tc.status != "ok" {
					serverDone <- err
					return
				}
				if tc.disconnect {
					remote.Close()
					serverDone <- nil
					return
				}
				if err = server.WriteJSON(map[string]any{"method": "room_changed"}); err != nil {
					serverDone <- err
					return
				}
				payload, err = server.readText(time.Second)
				if err == nil {
					err = json.Unmarshal(payload, &request)
					if request.Method != "chatroom/channel/exit_channel" {
						t.Errorf("unexpected leave %s", payload)
					}
				}
				serverDone <- err
			}()
			session, cred, err := joinChannel(context.Background(), client, []channelOption{{ChannelID: "34"}}, "34", "56", false)
			if tc.status != "ok" {
				if err == nil || session != nil || cred.Token != "" {
					t.Fatal("denied session returned credentials")
				}
			} else {
				if err != nil {
					t.Fatal(err)
				}
				if cred.Channel != "34" || cred.User != "56" || cred.Token != "test" || cred.Session != session.id {
					t.Fatal("invalid credentials")
				}
				if tc.disconnect {
					deadline := time.Now().Add(time.Second)
					for session.active.Load() && time.Now().Before(deadline) {
						time.Sleep(time.Millisecond)
					}
					if session.active.Load() {
						t.Fatal("lost signaling still active")
					}
				} else {
					if !session.active.Load() {
						t.Fatal("session ended before exit")
					}
					mobileSessions.Store(session.id, session)
					deadline := time.Now().Add(time.Second)
					for !session.changed.Load() && time.Now().Before(deadline) {
						time.Sleep(time.Millisecond)
					}
					for _, expected := range []bool{true, false} {
						changed, err := mobileCall(mobileRequest{Action: "changed", Session: session.id})
						if err != nil || changed != expected {
							t.Errorf("notification pending = %v, want %v", changed, expected)
						}
					}
					defer mobileSessions.Delete(session.id)
					for _, req := range []mobileRequest{{Action: "status", Session: session.id}, {Action: "leave", Session: session.id}} {
						v, e := mobileCall(req)
						if e != nil || v != true {
							t.Fatalf("%s returned %v %v", req.Action, v, e)
						}
					}
					v, _ := mobileCall(mobileRequest{Action: "status", Session: session.id})
					if v != false {
						t.Fatal("left session still active")
					}
				}
			}
			if err := <-serverDone; err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestChannelMemberIDsKeepPrecision(t *testing.T) {
	const id = "9123456789012345678"
	snap := map[string]any{"view": map[string]any{"channels_v2": []any{
		map[string]any{"channel_type": json.Number("0"), "channel_id": json.Number(id), "members": []any{
			map[string]any{"user_id": json.Number(id), "user_info": map[string]any{"nickname": "听众"}},
		}},
		map[string]any{"channel_type": json.Number("1"), "channel_id": "text"},
	}}}
	channels := audioChannelOptions(snap)
	if len(channels) != 1 || channels[0].ChannelID != id || channels[0].Count != 1 || channels[0].Members[0] != (memberOption{UserID: id, Nickname: "听众"}) {
		t.Fatalf("unexpected channels %v", channels)
	}
}

func TestRoomPresenceAndSharing(t *testing.T) {
	member := map[string]any{"user_id": "42", "screen_share_info": map[string]any{"audience_count": 0}}
	rooms := parseAccountRooms(map[string]any{"result": map[string]any{"folders": []any{
		map[string]any{"rooms": []any{
			map[string]any{"room_id": "1", "members": []any{member}},
			map[string]any{"room_id": "2", "audio_count": json.Number("0")},
			map[string]any{"room_id": "3"},
		}},
	}}})
	if len(rooms) != 3 || rooms[0].Count == nil || *rooms[0].Count != 1 || rooms[1].Count == nil || *rooms[1].Count != 0 || rooms[2].Count != nil {
		t.Fatalf("invalid occupancy: %+v", rooms)
	}
	channels := audioChannelOptions(map[string]any{"view": map[string]any{
		"members":     []any{map[string]any{"user_id": "42", "nickname": "Alex", "avatar": "//cdn.example.org/p.png"}},
		"channels_v2": []any{map[string]any{"channel_id": "8", "audio_count": json.Number("2"), "members": []any{member}}},
	}})
	if len(channels) != 1 || channels[0].Count != 2 || len(channels[0].Members) != 1 || channels[0].Members[0] != (memberOption{UserID: "42", Nickname: "Alex", Avatar: "https://cdn.example.org/p.png", Sharing: true}) {
		t.Fatalf("missing publisher: %+v", channels)
	}
}

func TestNestedAvatarFallback(t *testing.T) {
	members := parseMemberOptions([]any{map[string]any{
		"avatar":    "file:///private/test",
		"user_info": map[string]any{"user_id": "88", "avatar_url": "http://example.org/avatar?q=1"},
	}})
	if len(members) != 1 || members[0].Avatar != "https://example.org/avatar?q=1" {
		t.Fatal(members)
	}
}

func TestRTCOnlyImmediateExitAndNoDuplicateExit(t *testing.T) {
	local, remote := net.Pipe()
	defer local.Close()
	defer remote.Close()
	client := &channelSocket{webSocket: &webSocket{conn: local, r: bufio.NewReader(local)}, roomID: "12", wsID: "sid"}
	server := &webSocket{conn: remote, r: bufio.NewReader(remote)}
	serverDone := make(chan error, 1)
	go func() {
		payload, err := server.readText(time.Second)
		if err != nil {
			serverDone <- err
			return
		}
		var req struct {
			Method string
			Params map[string]any
		}
		if err := json.Unmarshal(payload, &req); err != nil || req.Method != "chatroom/channel/enter_channel" {
			t.Errorf("unexpected enter %s %v", payload, err)
		}
		if err := server.WriteJSON(map[string]any{"id": 1, "status": "ok", "result": map[string]string{"app_id": "app", "token": "tok", "api_type": "volc"}}); err != nil {
			serverDone <- err
			return
		}
		payload, err = server.readText(time.Second)
		if err != nil {
			serverDone <- err
			return
		}
		if err := json.Unmarshal(payload, &req); err != nil || req.Method != "chatroom/channel/exit_channel" {
			t.Errorf("expected immediate exit_channel, got %s %v", payload, err)
		}
		if err := server.WriteJSON(map[string]any{"id": 2, "status": "ok"}); err != nil {
			serverDone <- err
			return
		}
		// After session.close(), socket should close without sending a second exit_channel.
		extra, err := server.readText(time.Second)
		if err == nil {
			t.Errorf("unexpected second message after rtc_only close: %s", extra)
		}
		serverDone <- nil
	}()
	session, cred, err := joinChannel(context.Background(), client, []channelOption{{ChannelID: "34"}}, "34", "56", true)
	if err != nil {
		t.Fatal(err)
	}
	if !session.channelExited.Load() || cred.Token != "tok" || cred.Session != session.id {
		t.Fatalf("unexpected rtc_only result: exited=%v cred=%+v", session.channelExited.Load(), cred)
	}
	session.close()
	if err := <-serverDone; err != nil {
		t.Fatal(err)
	}
}

func TestRTCOnlyFailsWhenExitAckRejectedOrClosed(t *testing.T) {
	for _, tc := range []struct {
		name   string
		reject bool
	}{
		{"exit_rejected", true},
		{"exit_closed_without_ack", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			local, remote := net.Pipe()
			defer local.Close()
			defer remote.Close()
			client := &channelSocket{webSocket: &webSocket{conn: local, r: bufio.NewReader(local)}, roomID: "12", wsID: "sid"}
			server := &webSocket{conn: remote, r: bufio.NewReader(remote)}
			go func() {
				_, _ = server.readText(time.Second)
				_ = server.WriteJSON(map[string]any{"id": 1, "status": "ok", "result": map[string]string{"app_id": "app", "token": "tok", "api_type": "volc"}})
				_, _ = server.readText(time.Second)
				if tc.reject {
					_ = server.WriteJSON(map[string]any{"id": 2, "status": "failed", "msg": "denied"})
				} else {
					_ = remote.Close()
				}
			}()
			session, cred, err := joinChannel(context.Background(), client, []channelOption{{ChannelID: "34"}}, "34", "56", true)
			if err == nil || session != nil || cred.Token != "" {
				t.Fatalf("expected rtc_only failure when exit ack fails, got session=%v cred=%+v err=%v", session, cred, err)
			}
		})
	}
}

func TestAcquireChannelEmptyAndOccupiedGuard(t *testing.T) {
	t.Run("empty", func(t *testing.T) {
		local, remote := net.Pipe()
		defer local.Close()
		defer remote.Close()
		client := &channelSocket{webSocket: &webSocket{conn: local, r: bufio.NewReader(local)}, roomID: "12", wsID: "sid"}
		server := &webSocket{conn: remote, r: bufio.NewReader(remote)}
		serverDone := make(chan error, 1)
		go func() {
			var req struct{ Method string }
			p, err := server.readText(time.Second)
			if err != nil || json.Unmarshal(p, &req) != nil || req.Method != "chatroom/channel/enter_channel" {
				t.Errorf("unexpected enter %s %v", p, err)
			}
			if err := server.WriteJSON(map[string]any{"id": 1, "status": "ok", "result": map[string]string{"app_id": "app", "token": "fresh", "api_type": "volc"}}); err != nil {
				serverDone <- err
				return
			}
			p, err = server.readText(time.Second)
			if err != nil || json.Unmarshal(p, &req) != nil || req.Method != "chatroom/channel/exit_channel" {
				t.Errorf("unexpected exit %s %v", p, err)
			}
			_ = server.WriteJSON(map[string]any{"id": 2, "status": "ok"})
			serverDone <- nil
		}()
		cred, err := acquireChannel(context.Background(), client, []channelOption{{ChannelID: "34", Count: 0}}, "34", "56", true)
		if err != nil {
			t.Fatal(err)
		}
		if cred.Session != "" || cred.Token != "fresh" || cred.App != "app" {
			t.Fatalf("unexpected acquire cred: %+v", cred)
		}
		if err := <-serverDone; err != nil {
			t.Fatal(err)
		}
	})

	t.Run("occupied_refused", func(t *testing.T) {
		local, remote := net.Pipe()
		defer local.Close()
		defer remote.Close()
		client := &channelSocket{webSocket: &webSocket{conn: local, r: bufio.NewReader(local)}, roomID: "12", wsID: "sid"}
		server := &webSocket{conn: remote, r: bufio.NewReader(remote)}
		readDone := make(chan []byte, 1)
		go func() {
			p, err := server.readText(time.Second)
			if err == nil {
				readDone <- p
			} else {
				readDone <- nil
			}
		}()
		_, err := acquireChannel(context.Background(), client, []channelOption{{ChannelID: "34", Count: 1}}, "34", "56", true)
		if err == nil {
			t.Fatal("expected refusal when channel is occupied")
		}
		if got := <-readDone; got != nil {
			t.Fatalf("must not send any signaling when occupied, got %s", got)
		}
	})
}
