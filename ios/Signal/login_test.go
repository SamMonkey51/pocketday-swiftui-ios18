package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestLoginSMSPasswordAndQR(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/account/get_login_code/":
			if r.URL.Query().Get("ticket") == "" {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status": "show_captcha",
					"result": map[string]any{"appid": "2061805035"},
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status": "ok",
				"msg":    "验证码已发送",
				"result": map[string]any{"remain_time": 45},
			})
		case "/account/login_code/":
			if r.URL.Query().Get("code") != "123456" {
				_ = json.NewEncoder(w).Encode(map[string]any{"status": "failed", "msg": "验证码错误"})
				return
			}
			w.Header().Add("Set-Cookie", "x_xhh_tokenid=tok_sms; Path=/")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status": "ok",
				"result": map[string]any{
					"pkey": "pkey_sms",
					"account_detail": map[string]any{
						"userid":   "10086",
						"username": "SmsUser",
						"avartar":  "//img.example.org/u1.png",
					},
				},
			})
		case "/account/login/":
			w.Header().Add("Set-Cookie", "pkey=pkey_pwd; Path=/")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status": "ok",
				"result": map[string]any{
					"account_detail": map[string]any{
						"userid":   "20086",
						"username": "PwdUser",
						"avatar":   "https://img.example.org/u2.png",
					},
				},
			})
		case "/account/heychat/get_qr/":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status": "ok",
				"result": map[string]any{"qr": "qr_token_abc", "expire": 120},
			})
		case "/account/qr_state/":
			if r.URL.Query().Get("qr") == "qr_wait" {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status": "ok",
					"result": map[string]any{"error": "wait"},
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status": "ok",
				"result": map[string]any{
					"error": "ok",
					"pkey":  "pkey_qr",
					"account_detail": map[string]any{
						"userid":   "30086",
						"username": "QRUser",
						"avartar":  "https://img.example.org/u3.png",
					},
				},
			})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	prev := loginXHHBase
	loginXHHBase = srv.URL
	defer func() { loginXHHBase = prev }()

	ctx := context.Background()

	// 1. SMS send triggers captcha, then succeeds with ticket/randstr
	res1, err := sendLoginSMS(ctx, "86", "13800138000", "", "")
	if err != nil || !res1.CaptchaRequired || res1.AppID != "2061805035" {
		t.Fatalf("expected captcha challenge, got %+v err=%v", res1, err)
	}
	res2, err := sendLoginSMS(ctx, "+86", "13800138000", "t01", "@abc")
	if err != nil || !res2.Sent || res2.RemainTime != 45 {
		t.Fatalf("expected sms sent, got %+v err=%v", res2, err)
	}

	// 2. SMS login returns merged cookie, UID, nickname & https avatar
	smsRes, err := loginWithSMS(ctx, "+86", "13800138000", "123456", "", "")
	if err != nil || !smsRes.LoggedIn || smsRes.UserID != "10086" || smsRes.Nickname != "SmsUser" || smsRes.Avatar != "https://img.example.org/u1.png" {
		t.Fatalf("unexpected sms login: %+v err=%v", smsRes, err)
	}
	if !strings.Contains(smsRes.Cookie, "user_heybox_id=10086") || !strings.Contains(smsRes.Cookie, "pkey=pkey_sms") {
		t.Fatalf("unexpected sms cookie: %s", smsRes.Cookie)
	}

	// 3. Password login
	pwdRes, err := loginWithPassword(ctx, "+86", "13800138000", "secret123", "", "")
	if err != nil || !pwdRes.LoggedIn || pwdRes.UserID != "20086" || pwdRes.Nickname != "PwdUser" || pwdRes.Avatar != "https://img.example.org/u2.png" {
		t.Fatalf("unexpected pwd login: %+v err=%v", pwdRes, err)
	}

	// 4. QR fetch + poll
	qr, err := fetchLoginQR(ctx)
	if err != nil || qr.QR != "qr_token_abc" || !strings.HasSuffix(qr.URL, "qr_token_abc") {
		t.Fatalf("unexpected qr: %+v err=%v", qr, err)
	}
	waitRes, err := pollLoginQR(ctx, "qr_wait")
	if err != nil || waitRes.State != "wait" {
		t.Fatalf("unexpected qr wait: %+v err=%v", waitRes, err)
	}
	okRes, err := pollLoginQR(ctx, qr.QR)
	if err != nil || okRes.State != "ok" || okRes.UserID != "30086" || okRes.Nickname != "QRUser" || !strings.Contains(okRes.Cookie, "pkey=pkey_qr") {
		t.Fatalf("unexpected qr ok: %+v err=%v", okRes, err)
	}
}

func TestFetchAccountProfile(t *testing.T) {
	directOK := true
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/bbs/app/profile/user/profile":
			if !directOK {
				_, _ = w.Write([]byte(`{"status":"failed"}`))
				return
			}
			_, _ = w.Write([]byte(`{"status":"ok","result":{"account_detail":{"userid":4242,"username":"DirectName","avartar":"//cdn.max-c.com/direct.png"}}}`))
		case "/chatroom/v2/room/users":
			_, _ = w.Write([]byte(`{"status":"ok","result":{"room_info":{"user_info":[{"user_id":9999,"nickname":"Other","avatar":"https://cdn.max-c.com/o.png"},{"user_id":4242,"nickname":"RoomMemberName","avatar":"http://cdn.max-c.com/room.png"}]}}}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	prevLogin := loginXHHBase
	prevChat := profileChatBase
	loginXHHBase = srv.URL
	profileChatBase = srv.URL
	defer func() {
		loginXHHBase = prevLogin
		profileChatBase = prevChat
	}()

	ctx := context.Background()
	cookie := "user_heybox_id=4242; pkey=abc"

	// 1. Direct profile API succeeds even without rooms
	prof, err := fetchAccountProfile(ctx, cookie, nil)
	if err != nil || prof.UserID != "4242" || prof.Nickname != "DirectName" || prof.Avatar != "https://cdn.max-c.com/direct.png" {
		t.Fatalf("direct profile failed: %+v err=%v", prof, err)
	}

	// 2. Falls back to /chatroom/v2/room/users when direct API fails
	directOK = false
	prof2, err := fetchAccountProfile(ctx, cookie, []string{"123456"})
	if err != nil || prof2.UserID != "4242" || prof2.Nickname != "RoomMemberName" || prof2.Avatar != "https://cdn.max-c.com/room.png" {
		t.Fatalf("room users fallback failed: %+v err=%v", prof2, err)
	}
}
