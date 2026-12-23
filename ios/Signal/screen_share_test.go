package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
)

func TestHeyboxScreenShareAnnouncementLifecycle(t *testing.T) {
	if !validShareQuality(720, 30) || !validShareQuality(1080, 60) || !validShareQuality(2160, 15) {
		t.Fatal("valid qualities rejected")
	}
	if validShareQuality(361, 30) || validShareQuality(1080, 24) || validShareQuality(720, 120) {
		t.Fatal("invalid qualities accepted")
	}

	type callRecord struct {
		path string
		body map[string]any
	}
	var mu sync.Mutex
	var calls []callRecord

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var parsed map[string]any
		_ = json.Unmarshal(raw, &parsed)
		mu.Lock()
		calls = append(calls, callRecord{path: r.URL.Path, body: parsed})
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/chatroom/v2/screen_share/start" {
			_, _ = w.Write([]byte(`{"status":"ok","result":{"session_id":"ss-ios-1"}}`))
			return
		}
		_, _ = w.Write([]byte(`{"status":"ok","result":{}}`))
	}))
	defer srv.Close()

	prevBase := heyboxBaseHTTP
	heyboxBaseHTTP = srv.URL
	defer func() { heyboxBaseHTTP = prevBase }()

	sess := &voiceSession{
		id:            "sess-1",
		channelID:     "200",
		userID:        "42",
		channelSocket: &channelSocket{roomID: "100", wsID: "ws-99"},
	}
	sess.active.Store(true)
	mobileSessions.Store(sess.id, sess)
	defer mobileSessions.Delete(sess.id)

	cookie := "user_heybox_id=42; pkey=test"

	if _, err := mobileCall(mobileRequest{
		Action: "screen_share_start", Session: sess.id, Cookie: cookie, Resolution: 721, FrameRate: 30,
	}); err == nil {
		t.Fatal("expected invalid quality error")
	}

	if _, err := mobileCall(mobileRequest{
		Action: "screen_share_start", Session: sess.id, Cookie: "user_heybox_id=99", Resolution: 720, FrameRate: 30,
	}); err == nil {
		t.Fatal("expected cookie mismatch error")
	}

	if _, err := mobileCall(mobileRequest{
		Action: "screen_share_start", Session: sess.id, Cookie: cookie, Resolution: 1080, FrameRate: 60,
	}); err != nil {
		t.Fatalf("start failed: %v", err)
	}

	if _, err := mobileCall(mobileRequest{
		Action: "screen_share_start", Session: sess.id, Cookie: cookie, Resolution: 720, FrameRate: 30,
	}); err != nil {
		t.Fatalf("update failed: %v", err)
	}

	if _, err := mobileCall(mobileRequest{
		Action: "screen_share_end", Session: sess.id,
	}); err != nil {
		t.Fatalf("end failed: %v", err)
	}

	mu.Lock()
	if len(calls) != 3 {
		mu.Unlock()
		t.Fatalf("expected 3 upstream calls, got %d", len(calls))
	}
	if calls[0].path != "/chatroom/v2/screen_share/start" || calls[0].body["role"] != "emcee" {
		mu.Unlock()
		t.Fatalf("unexpected start call: %+v", calls[0])
	}
	if calls[1].path != "/chatroom/v2/screen_share/update" || calls[1].body["session_id"] != "ss-ios-1" {
		mu.Unlock()
		t.Fatalf("unexpected update call: %+v", calls[1])
	}
	roles, ok := calls[2].body["role"].([]any)
	if calls[2].path != "/chatroom/v2/screen_share/end" || !ok || len(roles) != 1 || roles[0] != "emcee" || calls[2].body["session_id"] != "ss-ios-1" {
		mu.Unlock()
		t.Fatalf("unexpected end call: %+v", calls[2])
	}
	mu.Unlock()

	sess.channelExited.Store(true)
	if err := sess.startOrUpdateScreenShare(context.Background(), cookie, 720, 30); err == nil {
		t.Fatal("expected error when channelExited is true")
	}

	// Verify close() still calls /screen_share/end even after WebSocket marked session inactive.
	sess2 := &voiceSession{
		id:            "sess-2",
		channelID:     "200",
		userID:        "42",
		channelSocket: &channelSocket{roomID: "100", wsID: "ws-99"},
	}
	sess2.active.Store(true)
	if err := sess2.startOrUpdateScreenShare(context.Background(), cookie, 720, 30); err != nil {
		t.Fatalf("sess2 start failed: %v", err)
	}
	// Simulate maintain() marking session inactive on WebSocket disconnect.
	sess2.active.Store(false)
	sess2.close()
	mu.Lock()
	callCount := len(calls)
	lastPath := calls[callCount-1].path
	mu.Unlock()
	if callCount != 5 || lastPath != "/chatroom/v2/screen_share/end" {
		t.Fatalf("expected /end cleanup on close after ws loss, got count=%d last=%s", callCount, lastPath)
	}
}

func TestHeyboxScreenShareAmbiguousVsConfirmedFailure(t *testing.T) {
	var mu sync.Mutex
	var mode string
	var paths []string

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		paths = append(paths, r.URL.Path)
		curMode := mode
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/chatroom/v2/screen_share/start" {
			switch curMode {
			case "500":
				w.WriteHeader(http.StatusInternalServerError)
				_, _ = w.Write([]byte(`{"status":"error","msg":"upstream hiccup"}`))
				return
			case "rejected":
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write([]byte(`{"status":"failed","msg":"not permitted"}`))
				return
			}
		}
		_, _ = w.Write([]byte(`{"status":"ok","result":{}}`))
	}))
	defer srv.Close()

	prevBase := heyboxBaseHTTP
	heyboxBaseHTTP = srv.URL
	defer func() { heyboxBaseHTTP = prevBase }()

	cookie := "user_heybox_id=42; pkey=test"

	// 1. Ambiguous 5xx failure must retain optimistic report so close() still attempts /end cleanup.
	mu.Lock()
	mode = "500"
	paths = nil
	mu.Unlock()
	s1 := &voiceSession{id: "s-500", channelID: "200", userID: "42", channelSocket: &channelSocket{roomID: "100", wsID: "ws-1"}}
	s1.active.Store(true)
	if err := s1.startOrUpdateScreenShare(context.Background(), cookie, 480, 15); err == nil {
		t.Fatal("expected 500 start error")
	}
	s1.close()
	mu.Lock()
	got500 := append([]string(nil), paths...)
	mu.Unlock()
	if len(got500) != 2 || got500[0] != "/chatroom/v2/screen_share/start" || got500[1] != "/chatroom/v2/screen_share/end" {
		t.Fatalf("expected /start then /end after ambiguous 500, got %v", got500)
	}
	if err := s1.startOrUpdateScreenShare(context.Background(), cookie, 480, 15); err == nil {
		t.Fatal("expected start after close() to be rejected")
	}

	// 2. Confirmed business rejection must clear optimistic report so close() does NOT send a stray /end.
	mu.Lock()
	mode = "rejected"
	paths = nil
	mu.Unlock()
	s2 := &voiceSession{id: "s-rej", channelID: "200", userID: "42", channelSocket: &channelSocket{roomID: "100", wsID: "ws-2"}}
	s2.active.Store(true)
	if err := s2.startOrUpdateScreenShare(context.Background(), cookie, 480, 15); err == nil {
		t.Fatal("expected business rejection error")
	}
	s2.close()
	mu.Lock()
	gotRej := append([]string(nil), paths...)
	mu.Unlock()
	if len(gotRej) != 1 || gotRej[0] != "/chatroom/v2/screen_share/start" {
		t.Fatalf("expected only /start after confirmed rejection, got %v", gotRej)
	}
}
