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
	clearCachedXhhTokenIDIf("")
	defer func() {
		loginXHHBase = prev
		clearCachedXhhTokenIDIf("")
	}()

	ctx := context.Background()

	// 1. SMS send triggers captcha, then succeeds with ticket/randstr
	res1, err := sendLoginSMS(ctx, "86", "13800138000", "", "", "", "", "")
	if err != nil || !res1.CaptchaRequired || res1.ChallengeMode != "captcha" || res1.AppID != "2061805035" {
		t.Fatalf("expected captcha challenge, got %+v err=%v", res1, err)
	}
	res2, err := sendLoginSMS(ctx, "+86", "13800138000", "t01", "@abc", "", "", "")
	if err != nil || !res2.Sent || res2.RemainTime != 45 {
		t.Fatalf("expected sms sent, got %+v err=%v", res2, err)
	}

	// 2. SMS login returns merged cookie, UID, nickname & https avatar
	smsRes, err := loginWithSMS(ctx, "+86", "13800138000", "123456", "", "", "", "", "")
	if err != nil || !smsRes.LoggedIn || smsRes.UserID != "10086" || smsRes.Nickname != "SmsUser" || smsRes.Avatar != "https://img.example.org/u1.png" {
		t.Fatalf("unexpected sms login: %+v err=%v", smsRes, err)
	}
	if !strings.Contains(smsRes.Cookie, "user_heybox_id=10086") || !strings.Contains(smsRes.Cookie, "pkey=pkey_sms") {
		t.Fatalf("unexpected sms cookie: %s", smsRes.Cookie)
	}

	// 3. Password login
	pwdRes, err := loginWithPassword(ctx, "+86", "13800138000", "secret123", "", "", "", "", "")
	if err != nil || !pwdRes.LoggedIn || pwdRes.UserID != "20086" || pwdRes.Nickname != "PwdUser" || pwdRes.Avatar != "https://img.example.org/u2.png" {
		t.Fatalf("unexpected pwd login: %+v err=%v", pwdRes, err)
	}

	// 4. QR fetch + poll
	qr, err := fetchLoginQR(ctx, "", "")
	if err != nil || qr.QR != "qr_token_abc" || !strings.HasSuffix(qr.URL, "qr_token_abc") {
		t.Fatalf("unexpected qr: %+v err=%v", qr, err)
	}
	waitRes, err := pollLoginQR(ctx, "qr_wait", "", "")
	if err != nil || waitRes.State != "wait" {
		t.Fatalf("unexpected qr wait: %+v err=%v", waitRes, err)
	}
	okRes, err := pollLoginQR(ctx, qr.QR, "", "")
	if err != nil || okRes.State != "ok" || okRes.UserID != "30086" || okRes.Nickname != "QRUser" || !strings.Contains(okRes.Cookie, "pkey=pkey_qr") {
		t.Fatalf("unexpected qr ok: %+v err=%v", okRes, err)
	}
}

func TestHeyboxLoginUserPkeyAndFallbackValidation(t *testing.T) {
	folderValid := true
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/account/qr_state/":
			switch r.URL.Query().Get("qr") {
			case "qr_set_cookie_user_pkey":
				w.Header().Add("Set-Cookie", "user_pkey=upkey_cookie_123; Path=/")
				w.Header().Add("Set-Cookie", "user_heybox_id=50001; Path=/")
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status": "ok",
					"result": map[string]any{
						"error": "ok",
						"account_detail": map[string]any{
							"userid":   "50001",
							"username": "QrCookieUser",
						},
					},
				})
			case "qr_json_user_pkey":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status": "ok",
					"result": map[string]any{
						"error":     "ok",
						"user_pkey": "upkey_json_456",
						"account_detail": map[string]any{
							"userid":   "50002",
							"username": "QrJsonUser",
						},
					},
				})
			case "qr_unknown_cookie":
				w.Header().Add("Set-Cookie", "custom_session=sess_xyz; Path=/")
				w.Header().Add("Set-Cookie", "user_heybox_id=50003; Path=/")
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status": "ok",
					"result": map[string]any{
						"error": "ok",
						"account_detail": map[string]any{
							"userid":   "50003",
							"username": "FallbackUser",
						},
					},
				})
			case "qr_identity_only":
				w.Header().Add("Set-Cookie", "user_heybox_id=50004; Path=/")
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status": "ok",
					"result": map[string]any{
						"error": "ok",
						"account_detail": map[string]any{
							"userid":   "50004",
							"username": "NoCredUser",
						},
					},
				})
			}
		case "/chatroom/v2/folder/folders":
			if folderValid && strings.Contains(r.Header.Get("Cookie"), "custom_session=sess_xyz") {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status": "ok",
					"result": map[string]any{"folders": []any{}},
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"status": "failed"})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	prevLogin := loginXHHBase
	prevChat := profileChatBase
	loginXHHBase = srv.URL
	profileChatBase = srv.URL
	clearCachedXhhTokenIDIf("")
	defer func() {
		loginXHHBase = prevLogin
		profileChatBase = prevChat
		clearCachedXhhTokenIDIf("")
	}()

	ctx := context.Background()

	// 1. Set-Cookie user_pkey accepted
	r1, err := pollLoginQR(ctx, "qr_set_cookie_user_pkey", "", "")
	if err != nil || r1.State != "ok" || !strings.Contains(r1.Cookie, "user_pkey=upkey_cookie_123") {
		t.Fatalf("expected user_pkey cookie accepted, got %+v err=%v", r1, err)
	}

	// 2. JSON user_pkey merged and accepted
	r2, err := pollLoginQR(ctx, "qr_json_user_pkey", "", "")
	if err != nil || r2.State != "ok" || !strings.Contains(r2.Cookie, "user_pkey=upkey_json_456") {
		t.Fatalf("expected json user_pkey accepted, got %+v err=%v", r2, err)
	}

	// 3. Unknown session cookie validated via /chatroom/v2/folder/folders
	r3, err := pollLoginQR(ctx, "qr_unknown_cookie", "", "")
	if err != nil || r3.State != "ok" || !strings.Contains(r3.Cookie, "custom_session=sess_xyz") {
		t.Fatalf("expected fallback-validated cookie accepted, got %+v err=%v", r3, err)
	}

	// 4. Identity-only cookie (user_heybox_id alone) rejected even when folder endpoint is ok
	if _, err := pollLoginQR(ctx, "qr_identity_only", "", ""); err == nil {
		t.Fatalf("expected identity-only cookie to be rejected")
	}

	// 5. Unknown cookie rejected when folder validation fails
	folderValid = false
	if _, err := pollLoginQR(ctx, "qr_unknown_cookie", "", ""); err == nil {
		t.Fatalf("expected invalid unknown cookie to be rejected")
	}
}

func TestHeyboxDeviceTokenFlowAndSanitization(t *testing.T) {
	const validToken = "B_valid_exchanged_xhh_token_1234567890"
	callbackCalls := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/rc/box_data/callback":
			callbackCalls++
			_ = r.ParseForm()
			boxData := r.FormValue("box_data")
			if boxData != "D_encrypted_box_data_payload_1234" && !strings.HasPrefix(boxData, "D_large_box_") {
				_ = json.NewEncoder(w).Encode(map[string]any{"status": "failed", "msg": "bad box_data"})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status": "ok",
				"result": map[string]any{"heybox_token": validToken},
			})
		case "/account/get_login_code/":
			_ = r.ParseForm()
			tok := r.FormValue("x_xhh_tokenid")
			if tok != validToken || !strings.Contains(r.Header.Get("Cookie"), "x_xhh_tokenid="+validToken) {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status": "failed",
					"msg":    "缺少必要参数[x_xhh_tokenid]",
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status": "ok",
				"result": map[string]any{"remain_time": 60},
			})
		case "/account/login/":
			_ = r.ParseForm()
			tok := r.FormValue("x_xhh_tokenid")
			if tok != validToken || !strings.Contains(r.Header.Get("Cookie"), "x_xhh_tokenid="+validToken) {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status": "failed",
					"msg":    "缺少必要参数[x_xhh_tokenid]",
				})
				return
			}
			w.Header().Add("Set-Cookie", "user_pkey=upkey_pwd_999; Path=/")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status": "ok",
				"result": map[string]any{
					"account_detail": map[string]any{
						"userid":   "60001",
						"username": "TokenPwdUser",
					},
				},
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	prev := loginXHHBase
	loginXHHBase = srv.URL
	clearCachedXhhTokenIDIf("")
	defer func() {
		loginXHHBase = prev
		clearCachedXhhTokenIDIf("")
	}()

	ctx := context.Background()

	// 1. Missing x_xhh_tokenid triggers device challenge (not hard error)
	sms1, err := sendLoginSMS(ctx, "+86", "13800138000", "", "", "", "", "")
	if err != nil || !sms1.CaptchaRequired || sms1.ChallengeMode != "device" {
		t.Fatalf("expected device challenge, got %+v err=%v", sms1, err)
	}

	// 2. Exchange D-prefixed sm_device_id -> caches x_xhh_tokenid
	devRes, err := resolveDeviceToken(ctx, "D_encrypted_box_data_payload_1234")
	if err != nil || devRes.TokenID != validToken || callbackCalls != 1 {
		t.Fatalf("unexpected device token exchange: %+v calls=%d err=%v", devRes, callbackCalls, err)
	}

	// 3. Subsequent SMS send automatically reuses cached x_xhh_tokenid
	sms2, err := sendLoginSMS(ctx, "+86", "13800138000", "", "", "", "", "")
	if err != nil || !sms2.Sent || sms2.RemainTime != 60 {
		t.Fatalf("expected sms sent with cached token, got %+v err=%v", sms2, err)
	}

	// 4. Password login reuses cached x_xhh_tokenid and merges it into returned cookie alongside user_pkey
	pwdRes, err := loginWithPassword(ctx, "+86", "13800138000", "secret123", "", "", "", "", "")
	if err != nil || !pwdRes.LoggedIn {
		t.Fatalf("expected password login success, got %+v err=%v", pwdRes, err)
	}
	if !strings.Contains(pwdRes.Cookie, "user_pkey=upkey_pwd_999") || !strings.Contains(pwdRes.Cookie, "x_xhh_tokenid="+validToken) {
		t.Fatalf("expected merged user_pkey and x_xhh_tokenid in cookie, got %s", pwdRes.Cookie)
	}

	// 5. Stale cached token gets cleared when server reports missing x_xhh_tokenid
	setCachedXhhTokenID("stale_bad_token_123456")
	smsStale, err := sendLoginSMS(ctx, "+86", "13800138000", "", "", "", "", "")
	if err != nil || !smsStale.CaptchaRequired || smsStale.ChallengeMode != "device" {
		t.Fatalf("expected device challenge on stale token, got %+v err=%v", smsStale, err)
	}
	if got := getCachedXhhTokenID(); got != "" {
		t.Fatalf("expected stale token to be cleared, still cached %q", got)
	}

	// 6. B-prefixed 89-char sm_device_id accepted directly without callback
	b89 := "B" + strings.Repeat("a", 88)
	bRes, err := resolveDeviceToken(ctx, b89)
	if err != nil || bRes.TokenID != b89 || callbackCalls != 1 {
		t.Fatalf("expected B89 direct acceptance, got %+v calls=%d err=%v", bRes, callbackCalls, err)
	}

	// 6b. Large (>2048 bytes) D-prefixed smEncryptedData payload accepted and exchanged
	largeD := "D_large_box_" + strings.Repeat("AbCdEf0123+/=", 400)
	largeRes, err := resolveDeviceToken(ctx, largeD)
	if err != nil || largeRes.TokenID != validToken || callbackCalls != 2 {
		t.Fatalf("expected large D-prefixed box_data exchange, got %+v calls=%d err=%v", largeRes, callbackCalls, err)
	}

	// 7. safeUpstreamLoginMsg rules
	if got := safeUpstreamLoginMsg("缺少必要参数[x_xhh_tokenid]", "fallback"); got != "缺少设备安全标识，请完成浏览器安全验证后重试" {
		t.Fatalf("unexpected x_xhh_tokenid message: %q", got)
	}
	if got := safeUpstreamLoginMsg("x_xhh_tokenid=secret12345", "fallback"); got != "fallback" {
		t.Fatalf("expected secret leak masked, got %q", got)
	}
	if got := safeUpstreamLoginMsg("手机号 13800138000 过于频繁", "fallback"); got != "fallback" {
		t.Fatalf("expected 5+ digit run masked, got %q", got)
	}
	if got := safeUpstreamLoginMsg("验证码错误", "fallback"); got != "验证码错误" {
		t.Fatalf("expected safe chinese error preserved, got %q", got)
	}
}

func TestRenewHeyboxCookie(t *testing.T) {
	mode := "ok"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/account/gen_token_for_web_login/":
			if !strings.Contains(r.Header.Get("Cookie"), "user_pkey=old_pkey") {
				_ = json.NewEncoder(w).Encode(map[string]any{"status": "failed", "msg": "未登录"})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"status": "ok",
				"result": map[string]any{"token": "web_login_tok_abc123"},
			})
		case "/account/web_login_with_token/":
			if r.URL.Query().Get("token") != "web_login_tok_abc123" {
				_ = json.NewEncoder(w).Encode(map[string]any{"status": "failed", "msg": "bad token"})
				return
			}
			// Must NOT forward old auth pkey cookie during redemption, only optional x_xhh_tokenid.
			if strings.Contains(r.Header.Get("Cookie"), "user_pkey=old_pkey") {
				t.Errorf("redeem request unexpectedly leaked old user_pkey cookie")
			}
			switch mode {
			case "ok":
				w.Header().Add("Set-Cookie", "user_pkey=fresh_pkey_30d; Max-Age=2592000; Path=/")
				w.Header().Add("Set-Cookie", "user_heybox_id=77701; Max-Age=2592000; Path=/")
				w.Header().Add("Set-Cookie", "stale_key=gone; Max-Age=0; Path=/")
				_ = json.NewEncoder(w).Encode(map[string]any{
					"status": "ok",
					"result": map[string]any{
						"account_detail": map[string]any{
							"userid":   "77701",
							"username": "RenewedUser",
							"avartar":  "//cdn.max-c.com/renewed.png",
						},
					},
				})
			case "no_auth_cookie":
				w.Header().Add("Set-Cookie", "user_heybox_id=77701; Path=/")
				_ = json.NewEncoder(w).Encode(map[string]any{"status": "ok", "result": map[string]any{}})
			case "uid_mismatch":
				w.Header().Add("Set-Cookie", "user_pkey=fresh_pkey; Path=/")
				w.Header().Add("Set-Cookie", "user_heybox_id=99999; Path=/")
				_ = json.NewEncoder(w).Encode(map[string]any{"status": "ok", "result": map[string]any{}})
			case "delete_uid":
				w.Header().Add("Set-Cookie", "user_pkey=fresh_pkey; Path=/")
				w.Header().Add("Set-Cookie", "user_heybox_id=deleted; Max-Age=0; Path=/")
				_ = json.NewEncoder(w).Encode(map[string]any{"status": "ok", "result": map[string]any{}})
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	prev := loginXHHBase
	loginXHHBase = srv.URL
	defer func() { loginXHHBase = prev }()

	ctx := context.Background()
	origCookie := "user_heybox_id=77701; user_pkey=old_pkey; stale_key=keep_until_deleted; x_xhh_tokenid=B_device_tok_keep_123456"

	// 1. Happy path: refreshes user_pkey, deletes Max-Age=0 key, preserves x_xhh_tokenid
	res, err := renewHeyboxCookie(ctx, origCookie)
	if err != nil {
		t.Fatalf("renewHeyboxCookie failed: %v", err)
	}
	if res.UserID != "77701" || res.Nickname != "RenewedUser" || res.Avatar != "https://cdn.max-c.com/renewed.png" {
		t.Fatalf("unexpected renew profile: %+v", res)
	}
	if !strings.Contains(res.Cookie, "user_pkey=fresh_pkey_30d") ||
		!strings.Contains(res.Cookie, "x_xhh_tokenid=B_device_tok_keep_123456") ||
		strings.Contains(res.Cookie, "stale_key=") {
		t.Fatalf("unexpected merged cookie: %s", res.Cookie)
	}

	// 2. Rejects missing fresh auth cookie
	mode = "no_auth_cookie"
	if _, err := renewHeyboxCookie(ctx, origCookie); err == nil {
		t.Fatalf("expected error when no fresh auth cookie issued")
	}

	// 3. Rejects mismatched UID
	mode = "uid_mismatch"
	if _, err := renewHeyboxCookie(ctx, origCookie); err == nil {
		t.Fatalf("expected error on UID mismatch")
	}

	// 4. Rejects explicit user_heybox_id deletion
	mode = "delete_uid"
	if _, err := renewHeyboxCookie(ctx, origCookie); err == nil {
		t.Fatalf("expected error on user_heybox_id deletion")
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
