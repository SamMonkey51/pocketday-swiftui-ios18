package main

import (
	"bytes"
	"compress/zlib"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func encryptTestOopzSettings(t *testing.T, plain string) string {
	t.Helper()
	key, err := decodeBase64Flexible(oopzSettingsAesKeyB64)
	if err != nil {
		t.Fatal(err)
	}
	iv, err := decodeBase64Flexible(oopzSettingsAesIvB64)
	if err != nil {
		t.Fatal(err)
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatal(err)
	}
	pad := aes.BlockSize - (len(plain) % aes.BlockSize)
	padded := make([]byte, len(plain)+pad)
	copy(padded, plain)
	for i := len(plain); i < len(padded); i++ {
		padded[i] = byte(pad)
	}
	out := make([]byte, len(padded))
	cipher.NewCBCEncrypter(block, iv).CryptBlocks(out, padded)
	return base64.StdEncoding.EncodeToString(out)
}

func TestOopzSignAndCrypto(t *testing.T) {
	// Test sign_v0..v4 all succeed and produce non-empty signatures.
	for method := 0; method <= 4; method++ {
		sig, err := oopzSignRequest(method, "/trs/subscribe/v1/list", "", "req-1", "sig-token-1234567890", defaultOopzAppVersion, "1700000000000", "u100")
		if err != nil || sig == "" {
			t.Fatalf("sign method %d failed: sig=%q err=%v", method, sig, err)
		}
	}
	if m, ok := parseOopzCheckMethod("X002XYZ"); !ok || m != 2 {
		t.Fatalf("parseOopzCheckMethod failed: got %d %v", m, ok)
	}

	// Test password OAEP encryption
	enc, err := encryptOopzPassword("my-secret-pass")
	if err != nil || len(enc) < 200 {
		t.Fatalf("encryptOopzPassword failed: len=%d err=%v", len(enc), err)
	}

	// Test AES settings roundtrip
	cipherB64 := encryptTestOopzSettings(t, `{"captchaAppid":"193162446","agoraAppId":"ag_app_999"}`)
	plain, err := decryptOopzSettingsAes(cipherB64)
	if err != nil || !strings.Contains(string(plain), "ag_app_999") {
		t.Fatalf("decryptOopzSettingsAes failed: plain=%q err=%v", string(plain), err)
	}
}

func TestOopzFlowEndToEnd(t *testing.T) {
	settingsCipher := encryptTestOopzSettings(t, `{"captchaAppid":"193162446","agoraAppId":"ag_app_test"}`)
	retried428 := false
	quitCalled := false

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/trs/subscribe/v1/list" && !retried428 {
			retried428 = true
			w.Header().Set("oopz-check", "A001BBB")
			w.WriteHeader(428)
			_, _ = w.Write([]byte(`{"code":"428","message":"switch sign"}`))
			return
		}
		switch r.URL.Path {
		case "/general/v3/settings":
			_, _ = w.Write([]byte(`{"code":"0","data":{"systemSettings":"` + settingsCipher + `"}}`))
		case "/client/v1/sms/v2/sendSmsCode":
			_, _ = w.Write([]byte(`{"code":"0","data":{}}`))
		case "/client/v1/login/v2/login":
			_, _ = w.Write([]byte(`{"code":"0","data":{"uid":"oopz-u1","signature":"sig-xyz","nickname":"OopzTester","avatar":"//cdn.oopz.cn/a.png","stealth":true}}`))
		case "/uni/login/v1/qr/create":
			_, _ = w.Write([]byte(`{"code":"0","data":{"code":"qr123","qrContent":"https://oopz.cn/qr/qr123","expire":180}}`))
		case "/uni/login/v1/qr/status":
			_, _ = w.Write([]byte(`{"code":"0","data":{"status":"CONFIRMED","uid":"oopz-u2","signature":"sig-qr","nickname":"QRUser"}}`))
		case "/trs/subscribe/v1/list":
			_, _ = w.Write([]byte(`{"code":"0","data":{"areas":[{"areaId":"area-1","code":"8888","name":"开黑域","avatar":"http://cdn.oopz.cn/area.png"}]}}`))
		case "/client/v1/area/v1/detail/v1/channels":
			_, _ = w.Write([]byte(`{"code":"0","data":{"channels":[{"channelId":"ch-v1","name":"语音频道1","type":"VOICE","hasPassword":true},{"channelId":"ch-t1","name":"文字","type":"TEXT"}]}}`))
		case "/area/v3/channel/membersByChannels":
			_, _ = w.Write([]byte(`{"code":"0","data":{"ch-v1":[{"userId":"oopz-u9","userCommonId":"90001","screenSharing":true}]}}`))
		case "/client/v1/person/v1/personInfos":
			_, _ = w.Write([]byte(`{"code":"0","data":{"persons":[{"uid":"oopz-u9","userCommonId":"90001","name":"主播小王","avatar":"//cdn.oopz.cn/u9.png"},{"uid":"oopz-u2","userCommonId":"90002","name":"QRUser","avatar":"https://cdn.oopz.cn/u2.png"}]}}`))
		case "/area/v2/channel/enter":
			_, _ = w.Write([]byte(`{"code":"0","data":{"roomId":"rtc-room-1","supplier":"AGORA","agoraSign":"007tok_main","userId":"oopz-u1","pid":"10001","expireSeconds":165600}}`))
		case "/client/v1/area/v1/member/v1/quitChannel":
			quitCalled = true
			_, _ = w.Write([]byte(`{"code":"0","data":{}}`))
		case "/screenSharing/v2/sign":
			wm := r.URL.Query().Get("windowMode")
			if wm != "MAIN" && wm != "PIP" {
				_, _ = w.Write([]byte(`{"code":"500","message":"服务异常"}`))
				return
			}
			_, _ = w.Write([]byte(`{"code":"0","data":{"sign":"007tok_watch_acct","signPid":"007tok_watch_wildcard","roomId":"rtc-screen-1"}}`))
		case "/area/v3/members":
			_, _ = w.Write([]byte(`{"code":"0","data":{"totalCount":2,"members":[{"uid":"oopz-u9","online":true,"playingState":{"name":"Valorant"}},{"uid":"oopz-u2","online":false,"musicState":{"songName":"晴天","artist":"周杰伦"}}]}}`))
		case "/im/session/v2/messageBefore":
			_, _ = w.Write([]byte(`{"code":"0","data":{"messages":[{"messageId":"m-1","person":"oopz-u9","content":"开黑啦","timestamp":1700000000000},{"messageId":"m-2","person":"oopz-u2","content":"来了","referenceMessageId":"m-1","timestamp":1700000005000}]}}`))
		case "/im/session/v2/sendGimMessage":
			if r.URL.RawQuery != "" {
				t.Errorf("sendGimMessage should not have query string, got %q", r.URL.RawQuery)
			}
			var reqBody map[string]any
			if err := json.NewDecoder(r.Body).Decode(&reqBody); err != nil {
				t.Errorf("failed to decode sendGimMessage body: %v", err)
			}
			msgObj, ok := reqBody["message"].(map[string]any)
			if !ok {
				t.Errorf("sendGimMessage body missing message wrapper: %+v", reqBody)
			} else {
				if msgObj["type"] != "TEXT" || msgObj["area"] != "area-1" || msgObj["channel"] != "ch-t1" {
					t.Errorf("unexpected sendGimMessage message fields: %+v", msgObj)
				}
				if tsStr, ok := msgObj["timestamp"].(string); !ok || len(tsStr) < 12 {
					t.Errorf("expected string timestamp in sendGimMessage, got %#v", msgObj["timestamp"])
				}
				cid, _ := msgObj["clientMessageId"].(string)
				if len(cid) == 0 || len(cid) > 18 {
					t.Errorf("expected compact numeric clientMessageId (<=18 digits), got %q", cid)
				}
				for i := 0; i < len(cid); i++ {
					if cid[i] < '0' || cid[i] > '9' {
						t.Errorf("expected all-digit clientMessageId, got %q", cid)
						break
					}
				}
			}
			_, _ = w.Write([]byte(`{"code":"0","data":{"messageId":"m-3","timestamp":1700000010000}}`))
		case "/im/session/v1/recallGim":
			_, _ = w.Write([]byte(`{"code":"0","data":{}}`))
		default:
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	prevBase := oopzGatewayBase
	oopzGatewayBase = srv.URL
	oopzSignMethod.Store(0)
	defer func() {
		oopzGatewayBase = prevBase
		oopzSignMethod.Store(0)
	}()

	ctx := context.Background()

	// 1. SMS send asks for captcha first, then sends with ticket/randstr
	s1, err := sendOopzSMS(ctx, "+86", "13800138000", "", "", "dev-1")
	if err != nil || !s1.CaptchaRequired || s1.AppID != "193162446" {
		t.Fatalf("expected captcha challenge: %+v err=%v", s1, err)
	}
	s2, err := sendOopzSMS(ctx, "+86", "13800138000", "tk123", "@r1", "dev-1")
	if err != nil || !s2.Sent {
		t.Fatalf("expected sms sent: %+v err=%v", s2, err)
	}

	// 2. Password login
	loginRes, err := loginOopzPassword(ctx, "+86", "13800138000", "pass1234", "dev-1")
	if err != nil || !loginRes.LoggedIn || loginRes.UID != "oopz-u1" || loginRes.Nickname != "OopzTester" || loginRes.Avatar != "https://cdn.oopz.cn/a.png" {
		t.Fatalf("password login failed: %+v err=%v", loginRes, err)
	}

	// 3. QR create + poll
	qr, err := createOopzQR(ctx, "dev-1")
	if err != nil || qr.Code != "qr123" {
		t.Fatalf("qr create failed: %+v err=%v", qr, err)
	}
	st, err := pollOopzQR(ctx, qr.Code, "dev-1")
	if err != nil || !st.Confirmed || st.UID != "oopz-u2" || st.Avatar != "https://cdn.oopz.cn/u2.png" {
		t.Fatalf("qr poll failed: %+v err=%v", st, err)
	}

	auth := oopzAuth{UID: loginRes.UID, Signature: loginRes.Signature, DeviceID: "dev-1"}

	// 4. Areas with 428 sign method auto-switch retry
	areas, err := fetchOopzAreas(ctx, auth)
	if err != nil || len(areas) != 1 || areas[0].AreaID != "area-1" || areas[0].Avatar != "https://cdn.oopz.cn/area.png" {
		t.Fatalf("areas failed: %+v err=%v", areas, err)
	}
	if oopzSignMethod.Load() != 1 {
		t.Fatalf("expected sign method switched to 1, got %d", oopzSignMethod.Load())
	}

	// 5. Channels + members + personInfos enrichment (filters out TEXT channel)
	channels, err := fetchOopzChannels(ctx, auth, "area-1")
	if err != nil || len(channels) != 1 || channels[0].ChannelID != "ch-v1" || !channels[0].HasPassword || len(channels[0].Members) != 1 {
		t.Fatalf("channels failed: %+v err=%v", channels, err)
	}
	m := channels[0].Members[0]
	if m.Nickname != "主播小王" || m.Avatar != "https://cdn.oopz.cn/u9.png" || !m.ScreenSharing || m.CommonID != "90001" {
		t.Fatalf("member enrichment failed: %+v", m)
	}

	// 6. Enter voice (rtcOnly = true -> fetches agoraAppId from settings + immediately calls quitChannel)
	enter, err := enterOopzVoiceChannel(ctx, auth, "area-1", "ch-v1", "", true)
	if err != nil || enter.Provider != "agora" || enter.AppID != "ag_app_test" || enter.Token != "007tok_main" || !enter.ChannelExited || !quitCalled {
		t.Fatalf("enter voice failed: %+v quitCalled=%v err=%v", enter, quitCalled, err)
	}

	// 7. Screen share RECEIVE sign
	ss, err := fetchOopzScreenShareSign(ctx, auth, "RECEIVE", "ch-v1", "oopz-u9")
	if err != nil || ss.SignPID != "007tok_watch_wildcard" || ss.RoomID != "rtc-screen-1" {
		t.Fatalf("screen share sign failed: %+v err=%v", ss, err)
	}

	// 8. Area snapshot (both voice and text channels preserved)
	snap, err := fetchOopzAreaSnapshot(ctx, auth, "area-1")
	if err != nil || len(snap.VoiceChannels) != 1 || len(snap.TextChannels) != 1 || snap.TextChannels[0].ChannelID != "ch-t1" {
		t.Fatalf("area snapshot failed: %+v err=%v", snap, err)
	}

	// 9. Area members (online + game/music activity + personInfos backfill)
	memRes, err := fetchOopzAreaMembers(ctx, auth, "area-1", 0, 99)
	if err != nil || len(memRes.Members) != 2 || memRes.Members[0].Nickname != "主播小王" ||
		memRes.Members[0].ActivityKind != "game" || memRes.Members[0].ActivityLabel != "Valorant" ||
		memRes.Members[1].ActivityKind != "music" || !strings.Contains(memRes.Members[1].ActivityLabel, "晴天") {
		t.Fatalf("area members failed: %+v err=%v", memRes, err)
	}

	// 10. Chat messages + reply resolution + send + recall
	chatRes, err := fetchOopzChatMessages(ctx, auth, "area-1", "ch-t1", "", 40)
	if err != nil || len(chatRes.Messages) != 2 || chatRes.Messages[0].Nickname != "主播小王" ||
		chatRes.Messages[1].ReplyID != "m-1" || chatRes.Messages[1].ReplyMsg != "开黑啦" {
		t.Fatalf("chat messages failed: %+v err=%v", chatRes, err)
	}
	sent, err := sendOopzChatMessage(ctx, auth, "area-1", "ch-t1", "我来了", "m-1")
	if err != nil || sent.MessageID != "m-3" {
		t.Fatalf("send chat failed: %+v err=%v", sent, err)
	}
	if err := recallOopzChatMessage(ctx, auth, "area-1", "ch-t1", "m-3", sent.TimestampMS); err != nil {
		t.Fatalf("recall chat failed: %v", err)
	}
}

func TestOopzAutoLoginAndPassiveSignatureRotation(t *testing.T) {
	mode := "ok"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/client/v1/login/v1/autoLogin":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			if body["loginType"] != "SIGNATURE" || body["auto"] != true {
				t.Errorf("unexpected autoLogin body: %+v", body)
			}
			// Simulate server also sending oopz-signature header; autoLogin must suppress double-rotation.
			w.Header().Set("oopz-signature", "sig-header-ignored")
			switch mode {
			case "ok":
				_, _ = w.Write([]byte(`{"code":"0","data":{"uid":"oopz-u1","signature":"sig-renewed-2027","signatureNearExpired":1800000000000,"nickname":"RenewedOopz"}}`))
			case "uid_mismatch":
				_, _ = w.Write([]byte(`{"code":"0","data":{"uid":"oopz-other","signature":"sig-bad"}}`))
			}
		case "/trs/subscribe/v1/list":
			w.Header().Set("oopz-signature", "sig-rotated-passive-99")
			_, _ = w.Write([]byte(`{"code":"0","data":{"areas":[{"areaId":"area-1","name":"开黑域"}]}}`))
		case "/client/v1/person/v1/personInfos":
			_, _ = w.Write([]byte(`{"code":"0","data":{"persons":[{"uid":"oopz-u1","userCommonId":"90001","name":"RenewedOopz","avatar":"https://cdn.oopz.cn/u1.png"}]}}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	prevBase := oopzGatewayBase
	oopzGatewayBase = srv.URL
	oopzSignMethod.Store(0)
	defer func() {
		oopzGatewayBase = prevBase
		oopzSignMethod.Store(0)
	}()

	// 1. autoLogin renews signature, converts ms->s signatureNearExpired, keeps Stealth nil when omitted, suppresses rotation sink
	data, rot, err := mobileCallWithMeta(mobileRequest{
		Action:    "oopz_auto_login",
		UID:       "oopz-u1",
		Signature: "sig-old-1",
		DeviceID:  "dev-1",
	})
	if err != nil {
		t.Fatalf("oopz_auto_login failed: %v", err)
	}
	if rot != nil {
		t.Fatalf("expected autoLogin to suppress passive rotation sink, got %+v", rot)
	}
	res, ok := data.(oopzLoginResult)
	if !ok || res.UID != "oopz-u1" || res.Signature != "sig-renewed-2027" || res.SignatureNearExpired != 1800000000 || res.Stealth != nil {
		t.Fatalf("unexpected autoLogin result: %+v", res)
	}

	// 2. Rejects mismatched UID on autoLogin
	mode = "uid_mismatch"
	if _, _, err := mobileCallWithMeta(mobileRequest{
		Action:    "oopz_auto_login",
		UID:       "oopz-u1",
		Signature: "sig-old-1",
		DeviceID:  "dev-1",
	}); err == nil {
		t.Fatalf("expected autoLogin UID mismatch error")
	}

	// 3. Normal Oopz request captures passive oopz-signature header rotation
	_, rot2, err := mobileCallWithMeta(mobileRequest{
		Action:    "oopz_areas",
		UID:       "oopz-u1",
		Signature: "sig-renewed-2027",
		DeviceID:  "dev-1",
	})
	if err != nil {
		t.Fatalf("oopz_areas failed: %v", err)
	}
	if rot2 == nil || rot2.UID != "oopz-u1" || rot2.OldSignature != "sig-renewed-2027" || rot2.NewSignature != "sig-rotated-passive-99" {
		t.Fatalf("expected passive rotation captured, got %+v", rot2)
	}
}

func buildTestAgora007Token(t *testing.T, channel, uid string, prependRTM bool) string {
	t.Helper()
	var buf bytes.Buffer
	writeU16 := func(v uint16) {
		var b [2]byte
		binary.LittleEndian.PutUint16(b[:], v)
		buf.Write(b[:])
	}
	writePackStr := func(s string) {
		writeU16(uint16(len(s)))
		buf.WriteString(s)
	}
	writePackStr("sig_placeholder_32bytes_12345678")
	writePackStr("app_id_test_1234567890abcdef1234")
	buf.Write(make([]byte, 12)) // issueTs + expire + salt
	if prependRTM {
		writeU16(2) // RTM + RTC
		writeU16(2) // serviceType RTM
		writeU16(1) // 1 priv
		buf.Write(make([]byte, 6))
		writePackStr("rtm_user")
	} else {
		writeU16(1) // RTC only
	}
	writeU16(1) // serviceType RTC
	writeU16(2) // 2 privs
	buf.Write(make([]byte, 12))
	writePackStr(channel)
	writePackStr(uid)

	var zbuf bytes.Buffer
	zw := zlib.NewWriter(&zbuf)
	_, _ = zw.Write(buf.Bytes())
	_ = zw.Close()
	return "007" + base64.StdEncoding.EncodeToString(zbuf.Bytes())
}

func TestOopzAgoraAccessToken2UIDAndJoinIdentity(t *testing.T) {
	hexUID := "719c4b759f8611efa4131e7fe7f1226f"
	numTok := buildTestAgora007Token(t, "01K8X9YMG03CT8H61JYM0XE61D_a", "80644274", false)
	if got := extractAgoraAccessToken2UID(numTok); got != "80644274" {
		t.Fatalf("expected 80644274, got %q", got)
	}

	j1, c1, p1 := resolveOopzRtcJoinIdentity("agora", numTok, hexUID, hexUID)
	if j1 != "80644274" || c1 != hexUID || p1 != "80644274" {
		t.Fatalf("unexpected AGORA_0 identity: join=%q canonical=%q pid=%q", j1, c1, p1)
	}

	hexTok := buildTestAgora007Token(t, "ch_hex", hexUID, true)
	j2, c2, _ := resolveOopzRtcJoinIdentity("agora", hexTok, hexUID, hexUID)
	if j2 != hexUID || c2 != hexUID {
		t.Fatalf("unexpected RTM+RTC hex identity: join=%q canonical=%q", j2, c2)
	}

	lzTok := buildTestAgora007Token(t, "ch_lz", "080644274", false)
	if got := extractAgoraAccessToken2UID(lzTok); got != "080644274" {
		t.Fatalf("expected leading-zero uid preserved, got %q", got)
	}

	wildTok := buildTestAgora007Token(t, "ch_wild", "", false)
	j3, _, p3 := resolveOopzRtcJoinIdentity("agora", wildTok, hexUID, "80644274")
	if j3 != hexUID || p3 != "80644274" {
		t.Fatalf("unexpected wildcard fallback: join=%q pid=%q", j3, p3)
	}

	j4, _, p4 := resolveOopzRtcJoinIdentity("trtc", numTok, hexUID, "80644274")
	if j4 != hexUID || p4 != "80644274" {
		t.Fatalf("expected TRTC not to override with Agora 007 UID: join=%q pid=%q", j4, p4)
	}

	if got := extractAgoraAccessToken2UID("007not_valid_base64!!!"); got != "" {
		t.Fatalf("expected malformed token to return empty, got %q", got)
	}
	if got := extractAgoraAccessToken2UID("007" + strings.Repeat("A", 13000)); got != "" {
		t.Fatalf("expected oversized token to return empty, got %q", got)
	}
}

func TestOopzEnterVoiceRejectsExpiredCredentialsAndCompensatesQuit(t *testing.T) {
	for _, tc := range []struct {
		name string
		body string
	}{
		{
			name: "explicit_expired_at",
			body: `{"code":"0","data":{"roomId":"r1","supplier":"AGORA","agoraAppId":"ag_1","agoraSign":"007tok","userId":"u1","expireAt":1000}}`,
		},
		{
			name: "explicit_zero_expire_seconds",
			body: `{"code":"0","data":{"roomId":"r1","supplier":"AGORA","agoraAppId":"ag_1","agoraSign":"007tok","userId":"u1","expireSeconds":0}}`,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			quitCalled := false
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				switch r.URL.Path {
				case "/area/v2/channel/enter":
					_, _ = w.Write([]byte(tc.body))
				case "/client/v1/area/v1/member/v1/quitChannel":
					quitCalled = true
					_, _ = w.Write([]byte(`{"code":"0","data":{}}`))
				default:
					http.NotFound(w, r)
				}
			}))
			defer srv.Close()

			prevBase := oopzGatewayBase
			oopzGatewayBase = srv.URL
			oopzSignMethod.Store(0)
			defer func() {
				oopzGatewayBase = prevBase
				oopzSignMethod.Store(0)
			}()

			auth := oopzAuth{UID: "u1", Signature: "sig-1", DeviceID: "dev-1"}
			if _, err := enterOopzVoiceChannel(context.Background(), auth, "area-1", "ch-1", "", false); err == nil {
				t.Fatalf("expected expired credentials error for %s", tc.name)
			}
			if !quitCalled {
				t.Fatalf("expected compensating quitChannel to be called for %s", tc.name)
			}
		})
	}
}
