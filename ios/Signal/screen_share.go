package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
)

type screenAnnouncement struct {
	cookie    string
	sessionID string
}

// screenRejectionError distinguishes a confirmed upstream refusal (safe to clear optimistic state)
// from ambiguous network/timeout/decode failures where the server may have accepted /start.
type screenRejectionError struct {
	msg string
}

func (e *screenRejectionError) Error() string { return e.msg }

func validShareQuality(resolution, fps int64) bool {
	switch resolution {
	case 360, 480, 720, 1080, 1440, 2160:
		return fps == 15 || fps == 30 || fps == 60
	default:
		return false
	}
}

var heyboxBaseHTTP = baseHTTP

func postSignedRoomJSON(ctx context.Context, cookie, roomID, path string, payload map[string]any) (map[string]any, error) {
	userID := cookieValue(cookie, "user_heybox_id")
	if userID == "" {
		return nil, errors.New("Cookie 中缺少 user_heybox_id")
	}
	q := commonQuery(userID)
	signQuery(path, q)
	body, err := json.Marshal(payload)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, heyboxBaseHTTP+path+"?"+q.Encode(), bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json, text/plain, */*")
	req.Header.Set("Content-Type", "application/json;charset=utf-8")
	req.Header.Set("Cookie", cookie)
	req.Header.Set("Referer", heyboxBaseHTTP+"/app/room/"+roomID)
	req.Header.Set("User-Agent", userAgent)
	resp, err := accountHTTP.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		if resp.StatusCode >= 400 && resp.StatusCode < 500 {
			return nil, &screenRejectionError{msg: fmt.Sprintf("HTTP %d", resp.StatusCode)}
		}
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	var env map[string]any
	dec := json.NewDecoder(io.LimitReader(resp.Body, 1<<20))
	dec.UseNumber()
	if err := dec.Decode(&env); err != nil {
		return nil, err
	}
	if stringValue(env, "status") != "ok" {
		msg := strings.TrimSpace(stringValue(env, "msg"))
		if msg == "" {
			msg = "服务端未接受请求"
		}
		return nil, &screenRejectionError{msg: msg}
	}
	res := mapValue(env, "result")
	if res == nil {
		res = map[string]any{}
	}
	return res, nil
}

func (s *voiceSession) ensureScreenSem() chan struct{} {
	s.screenOnce.Do(func() {
		s.screenSem = make(chan struct{}, 1)
	})
	return s.screenSem
}

func (s *voiceSession) lockScreen(ctx context.Context) error {
	sem := s.ensureScreenSem()
	select {
	case sem <- struct{}{}:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (s *voiceSession) unlockScreen() {
	<-s.ensureScreenSem()
}

func (s *voiceSession) screenAnnouncementPayload(role any) map[string]any {
	return map[string]any{
		"role":       role,
		"room_id":    s.roomID,
		"channel_id": s.channelID,
		"ws_id":      s.wsID,
	}
}

func (s *voiceSession) cancelScreenRequest() {
	s.cancelMu.Lock()
	cancel := s.screenCancel
	s.screenCancel = nil
	s.screenCancelSeq++
	s.cancelMu.Unlock()
	if cancel != nil {
		cancel()
	}
}

func (s *voiceSession) registerCancel(ctx context.Context, allowDuringClose bool) (context.Context, func(), error) {
	reqCtx, cancel := context.WithCancel(ctx)
	s.cancelMu.Lock()
	if !allowDuringClose && s.closing.Load() {
		s.cancelMu.Unlock()
		cancel()
		return nil, func() {}, context.Canceled
	}
	prev := s.screenCancel
	s.screenCancelSeq++
	seq := s.screenCancelSeq
	s.screenCancel = cancel
	s.cancelMu.Unlock()
	if prev != nil {
		prev()
	}
	return reqCtx, func() {
		cancel()
		s.cancelMu.Lock()
		if s.screenCancelSeq == seq {
			s.screenCancel = nil
		}
		s.cancelMu.Unlock()
	}, nil
}

func (s *voiceSession) startOrUpdateScreenShare(ctx context.Context, cookie string, resolution, frameRate int64) error {
	if !validShareQuality(resolution, frameRate) {
		return errors.New("屏幕共享画质无效")
	}
	trimmed := strings.TrimSpace(cookie)
	if trimmed == "" || (s.userID != "" && cookieValue(trimmed, "user_heybox_id") != s.userID) {
		return errors.New("共享需要当前频道账号的有效 Cookie")
	}

	reqCtx, cleanup, regErr := s.registerCancel(ctx, false)
	if regErr != nil {
		return regErr
	}
	defer cleanup()

	if err := s.lockScreen(reqCtx); err != nil {
		return err
	}
	defer s.unlockScreen()

	if s.closing.Load() || s.channelID == "" || s.channelExited.Load() || !s.active.Load() {
		return errors.New("请先在共享频道保留房间信令")
	}

	path := "/chatroom/v2/screen_share/start"
	payload := s.screenAnnouncementPayload("emcee")
	payload["resolution"] = resolution
	payload["frame_rate"] = frameRate
	payload["sub_user_id"] = int64(0)
	payload["main_color"] = ""
	if s.screenReport != nil {
		path = "/chatroom/v2/screen_share/update"
		payload["session_id"] = s.screenReport.sessionID
	}

	// Optimistically record cookie before network call so if transport/timeout/decode fails
	// ambiguously after server accepted, subsequent endScreenShare() still issues /screen_share/end.
	prevReport := s.screenReport
	if prevReport == nil {
		s.screenReport = &screenAnnouncement{cookie: trimmed}
	}

	res, err := postSignedRoomJSON(reqCtx, trimmed, s.roomID, path, payload)
	if err != nil {
		// Clear optimistic announcement only on confirmed upstream refusal (4xx or status != ok).
		var rej *screenRejectionError
		if prevReport == nil && errors.As(err, &rej) {
			s.screenReport = nil
		}
		return fmt.Errorf("黑盒共享上报失败：%w", err)
	}
	sid := stringValue(res, "session_id")
	if sid == "" && prevReport != nil {
		sid = prevReport.sessionID
	}
	s.screenReport = &screenAnnouncement{cookie: trimmed, sessionID: sid}
	return nil
}

func (s *voiceSession) endScreenShare(ctx context.Context) error {
	return s.endScreenShareInternal(ctx, false)
}

func (s *voiceSession) endScreenShareTerminal(ctx context.Context) error {
	return s.endScreenShareInternal(ctx, true)
}

func (s *voiceSession) endScreenShareInternal(ctx context.Context, allowDuringClose bool) error {
	reqCtx, cleanup, regErr := s.registerCancel(ctx, allowDuringClose)
	if regErr != nil {
		return regErr
	}
	defer cleanup()

	if err := s.lockScreen(reqCtx); err != nil {
		return err
	}
	defer s.unlockScreen()

	if s.screenReport == nil {
		return nil
	}
	// Heybox end endpoint requires single-element array ["emcee"] for role.
	payload := s.screenAnnouncementPayload([]string{"emcee"})
	if s.screenReport.sessionID != "" {
		payload["session_id"] = s.screenReport.sessionID
	}
	_, err := postSignedRoomJSON(reqCtx, s.screenReport.cookie, s.roomID, "/chatroom/v2/screen_share/end", payload)
	if err != nil {
		return fmt.Errorf("黑盒共享结束上报失败：%w", err)
	}
	s.screenReport = nil
	return nil
}
