package main

import (
	"context"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	defaultLoginXHHBase = "https://api.xiaoheihe.cn"
	qrLoginBaseURL      = "https://api.xiaoheihe.cn/account/chat_qr_login/web?qr="
	defaultCaptchaAppID = "2061805035"
	defaultQRExpire     = 120
	maxQRTokenLength    = 128
	maxHeyboxRSABytes   = 117
	maxLoginCookieLen   = 32768
	heyboxRSAPublicPEM  = "-----BEGIN PUBLIC KEY-----\n" +
		"MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDZgjVwAiKTjZ55nG+mW6r3TSU4\n" +
		"ECvNYqDMIS/bhCj2QaH5GI/KZb2TBp+CBvUj9SLFnmJQ0kzHzHoGZCQ88VevCffF\n" +
		"7JePGF9cmKQqotlfTKbV4oxV5iLz7JSG6b/Vg7AXtrTolNtWsa8HiB0tI0YClYaQ\n" +
		"lOXm4UxLeSxQwSFETwIDAQAB\n" +
		"-----END PUBLIC KEY-----\n"
)

var (
	loginXHHBase     = defaultLoginXHHBase
	profileChatBase  = baseHTTP
	heyboxPubKeyOnce sync.Once
	heyboxPubKey     *rsa.PublicKey
	heyboxPubKeyErr  error

	xhhTokenMu       sync.RWMutex
	cachedXhhTokenID string
)

type smsSendResult struct {
	Sent            bool   `json:"sent,omitempty"`
	RemainTime      int    `json:"remain_time,omitempty"`
	Msg             string `json:"msg,omitempty"`
	CaptchaRequired bool   `json:"captcha_required,omitempty"`
	ChallengeMode   string `json:"challenge_mode,omitempty"`
	AppID           string `json:"appid,omitempty"`
}

type accountLoginResult struct {
	LoggedIn        bool   `json:"logged_in,omitempty"`
	Cookie          string `json:"cookie,omitempty"`
	UserID          string `json:"user_id,omitempty"`
	Nickname        string `json:"nickname,omitempty"`
	Avatar          string `json:"avatar,omitempty"`
	CaptchaRequired bool   `json:"captcha_required,omitempty"`
	ChallengeMode   string `json:"challenge_mode,omitempty"`
	AppID           string `json:"appid,omitempty"`
}

type deviceTokenResult struct {
	TokenID string `json:"x_xhh_tokenid"`
}

type cookieRenewResult struct {
	Cookie   string `json:"cookie"`
	UserID   string `json:"user_id"`
	Nickname string `json:"nickname,omitempty"`
	Avatar   string `json:"avatar,omitempty"`
}

type loginQRResult struct {
	QR     string `json:"qr"`
	URL    string `json:"url"`
	Expire int    `json:"expire"`
}

type loginQRPollResult struct {
	State    string `json:"state"`
	ErrorMsg string `json:"error_msg,omitempty"`
	Cookie   string `json:"cookie,omitempty"`
	UserID   string `json:"user_id,omitempty"`
	Nickname string `json:"nickname,omitempty"`
	Avatar   string `json:"avatar,omitempty"`
}

type accountProfile struct {
	UserID   string `json:"user_id"`
	Nickname string `json:"nickname"`
	Avatar   string `json:"avatar,omitempty"`
}

func encryptHeyboxField(plaintext string) (string, error) {
	if len(plaintext) > maxHeyboxRSABytes {
		return "", errors.New("输入长度超出加密限制")
	}
	heyboxPubKeyOnce.Do(func() {
		block, _ := pem.Decode([]byte(heyboxRSAPublicPEM))
		if block == nil {
			heyboxPubKeyErr = errors.New("invalid heybox RSA PEM")
			return
		}
		pub, err := x509.ParsePKIXPublicKey(block.Bytes)
		if err != nil {
			heyboxPubKeyErr = err
			return
		}
		rsaPub, ok := pub.(*rsa.PublicKey)
		if !ok {
			heyboxPubKeyErr = errors.New("unexpected public key type")
			return
		}
		heyboxPubKey = rsaPub
	})
	if heyboxPubKeyErr != nil {
		return "", heyboxPubKeyErr
	}
	ciphertext, err := rsa.EncryptPKCS1v15(rand.Reader, heyboxPubKey, []byte(plaintext))
	if err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(ciphertext), nil
}

func normalizePhoneCode(code string) (string, bool) {
	code = strings.TrimSpace(code)
	if code == "" {
		return "+86", true
	}
	if !strings.HasPrefix(code, "+") {
		code = "+" + code
	}
	if len(code) < 2 || len(code) > 6 {
		return "", false
	}
	for i := 1; i < len(code); i++ {
		if code[i] < '0' || code[i] > '9' {
			return "", false
		}
	}
	return code, true
}

func normalizePhoneNum(num string) (string, bool) {
	num = strings.TrimSpace(num)
	if len(num) < 5 || len(num) > 20 {
		return "", false
	}
	for i := 0; i < len(num); i++ {
		if num[i] < '0' || num[i] > '9' {
			return "", false
		}
	}
	return num, true
}

func sanitizeCaptchaAppID(raw any) string {
	s := ""
	switch v := raw.(type) {
	case string:
		s = strings.TrimSpace(v)
	case json.Number:
		s = strings.TrimSpace(v.String())
	case float64:
		if v > 0 {
			s = fmt.Sprintf("%.0f", v)
		}
	case int:
		if v > 0 {
			s = fmt.Sprintf("%d", v)
		}
	case int64:
		if v > 0 {
			s = fmt.Sprintf("%d", v)
		}
	}
	if s == "" || s == "0" || len(s) > 32 {
		return defaultCaptchaAppID
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return defaultCaptchaAppID
		}
	}
	return s
}

func validXhhTokenID(tokenID string) bool {
	if len(tokenID) < 8 || len(tokenID) > 512 {
		return false
	}
	for i := 0; i < len(tokenID); i++ {
		c := tokenID[i]
		if c <= 0x20 || c >= 0x7F {
			return false
		}
		if c == ';' || c == ',' || c == '"' || c == '\'' || c == '\\' {
			return false
		}
	}
	return true
}

func validSmDeviceID(deviceID string) bool {
	if len(deviceID) < 8 || len(deviceID) > 32768 {
		return false
	}
	if deviceID[0] != 'B' && deviceID[0] != 'D' {
		return false
	}
	for i := 0; i < len(deviceID); i++ {
		c := deviceID[i]
		if c <= 0x20 || c >= 0x7F {
			return false
		}
		if c == ';' || c == ',' || c == '"' || c == '\'' || c == '\\' {
			return false
		}
	}
	return true
}

func getCachedXhhTokenID() string {
	xhhTokenMu.RLock()
	defer xhhTokenMu.RUnlock()
	return cachedXhhTokenID
}

func setCachedXhhTokenID(tokenID string) {
	tokenID = strings.TrimSpace(tokenID)
	if !validXhhTokenID(tokenID) {
		return
	}
	xhhTokenMu.Lock()
	cachedXhhTokenID = tokenID
	xhhTokenMu.Unlock()
}

func clearCachedXhhTokenIDIf(tokenID string) {
	tokenID = strings.TrimSpace(tokenID)
	xhhTokenMu.Lock()
	if tokenID == "" || cachedXhhTokenID == tokenID {
		cachedXhhTokenID = ""
	}
	xhhTokenMu.Unlock()
}

func resolveXhhTokenID(explicitTokenID, cookieHint string) string {
	if trimmed := strings.TrimSpace(explicitTokenID); validXhhTokenID(trimmed) {
		setCachedXhhTokenID(trimmed)
		return trimmed
	}
	if cached := getCachedXhhTokenID(); validXhhTokenID(cached) {
		return cached
	}
	if cookieHint != "" {
		if fromCookie := strings.TrimSpace(cookieValue(cookieHint, "x_xhh_tokenid")); validXhhTokenID(fromCookie) {
			setCachedXhhTokenID(fromCookie)
			return fromCookie
		}
	}
	return ""
}

func isMissingXhhTokenIDMsg(raw string) bool {
	return strings.Contains(strings.ToLower(strings.TrimSpace(raw)), "x_xhh_tokenid")
}

func safeUpstreamLoginMsg(msg, fallback string) string {
	msg = strings.TrimSpace(msg)
	if msg == "" || len(msg) > 120 {
		return fallback
	}
	lower := strings.ToLower(msg)
	for _, bad := range []string{"http://", "https://", "wss://"} {
		if strings.Contains(lower, bad) {
			return fallback
		}
	}
	if strings.Contains(lower, "x_xhh_tokenid") &&
		!strings.Contains(msg, "=") &&
		!strings.Contains(msg, ":") {
		return "缺少设备安全标识，请完成浏览器安全验证后重试"
	}
	digitRun := 0
	for i := 0; i < len(msg); i++ {
		if msg[i] >= '0' && msg[i] <= '9' {
			digitRun++
			if digitRun >= 5 {
				return fallback
			}
		} else {
			digitRun = 0
		}
	}
	for _, bad := range []string{"pkey", "cookie", "token", "ticket", "pwd", "password", "randstr", "secret", "bearer"} {
		if strings.Contains(lower, bad) {
			return fallback
		}
	}
	return msg
}

func validQRToken(qr string) bool {
	if len(qr) == 0 || len(qr) > maxQRTokenLength {
		return false
	}
	for i := 0; i < len(qr); i++ {
		c := qr[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_'
		if !ok {
			return false
		}
	}
	return true
}

func hasAuthCredential(cookie string) bool {
	if cookie == "" || len(cookie) > maxLoginCookieLen || cookieValue(cookie, "user_heybox_id") == "" {
		return false
	}
	return cookieValue(cookie, "user_pkey") != "" ||
		cookieValue(cookie, "pkey") != "" ||
		cookieValue(cookie, "x_xhh_tokenid") != ""
}

func hasNonIdentityCookie(cookie string) bool {
	for _, part := range strings.Split(cookie, ";") {
		kv := strings.SplitN(strings.TrimSpace(part), "=", 2)
		if len(kv) != 2 {
			continue
		}
		name := strings.TrimSpace(kv[0])
		val := strings.TrimSpace(kv[1])
		if name != "" && val != "" && name != "user_heybox_id" && name != "heybox_id" {
			return true
		}
	}
	return false
}

func ensureValidLoginCookie(ctx context.Context, cookie string) bool {
	if hasAuthCredential(cookie) {
		return true
	}
	if cookie != "" && len(cookie) <= maxLoginCookieLen &&
		cookieValue(cookie, "user_heybox_id") != "" && hasNonIdentityCookie(cookie) {
		vctx, cancel := context.WithTimeout(ctx, 8*time.Second)
		_, err := fetchAccountRooms(vctx, cookie)
		cancel()
		if err == nil {
			return true
		}
	}
	return false
}

func exchangeBoxDataForTokenID(ctx context.Context, boxData string) (string, error) {
	trimmed := strings.TrimSpace(boxData)
	if !validSmDeviceID(trimmed) {
		return "", errors.New("设备安全标识格式无效")
	}
	form := url.Values{}
	form.Set("box_data", trimmed)
	env, _, err := postSignedXHHForm(ctx, "/rc/box_data/callback", nil, form, "")
	if err != nil {
		return "", err
	}
	if stringValue(env, "status") != "ok" {
		return "", errors.New(safeUpstreamLoginMsg(stringValue(env, "msg"), "获取设备安全标识失败"))
	}
	res := mapValue(env, "result")
	token := strings.TrimSpace(stringValue(res, "heybox_token"))
	if !validXhhTokenID(token) {
		return "", errors.New("设备安全标识响应缺少有效凭证")
	}
	return token, nil
}

func resolveDeviceToken(ctx context.Context, smDeviceID string) (deviceTokenResult, error) {
	smID := strings.TrimSpace(smDeviceID)
	if !validSmDeviceID(smID) {
		return deviceTokenResult{}, errors.New("设备安全标识格式无效")
	}
	var resolved string
	if smID[0] == 'B' && len(smID) == 89 {
		resolved = smID
	} else if smID[0] == 'D' {
		exCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
		tok, err := exchangeBoxDataForTokenID(exCtx, smID)
		cancel()
		if err != nil {
			return deviceTokenResult{}, err
		}
		resolved = tok
	} else if validXhhTokenID(smID) {
		resolved = smID
	} else {
		return deviceTokenResult{}, errors.New("设备安全标识格式无效")
	}
	setCachedXhhTokenID(resolved)
	return deviceTokenResult{TokenID: resolved}, nil
}

func resolveTokenForRequest(ctx context.Context, explicitTokenID, smDeviceID, cookieHint string, requireSmValid bool) (string, error) {
	if smID := strings.TrimSpace(smDeviceID); smID != "" {
		res, err := resolveDeviceToken(ctx, smID)
		if err == nil && validXhhTokenID(res.TokenID) {
			return res.TokenID, nil
		}
		if requireSmValid {
			return "", err
		}
	}
	return resolveXhhTokenID(explicitTokenID, cookieHint), nil
}

func idStringValue(m map[string]any, key string) string {
	if m == nil {
		return ""
	}
	switch v := m[key].(type) {
	case string:
		return strings.TrimSpace(v)
	case float64:
		if v >= 0 && math.Trunc(v) == v {
			return strconv.FormatInt(int64(v), 10)
		}
	case int64:
		if v >= 0 {
			return strconv.FormatInt(v, 10)
		}
	case int:
		if v >= 0 {
			return strconv.Itoa(v)
		}
	case json.Number:
		return strings.TrimSpace(v.String())
	}
	return ""
}

func mergeLoginCookies(setCookieHeaders []string, userID, pkey, userPkey, xhhTokenID string) string {
	jar := make(map[string]string)
	for _, raw := range setCookieHeaders {
		pair := raw
		if idx := strings.IndexByte(pair, ';'); idx >= 0 {
			pair = pair[:idx]
		}
		eq := strings.IndexByte(pair, '=')
		if eq <= 0 {
			continue
		}
		name := strings.TrimSpace(pair[:eq])
		val := strings.TrimSpace(pair[eq+1:])
		if name == "" || val == "" || strings.EqualFold(val, "deleted") {
			continue
		}
		jar[name] = val
	}
	if userID == "" {
		if v := jar["user_heybox_id"]; v != "" {
			userID = v
		} else if v := jar["heybox_id"]; v != "" {
			userID = v
		}
	}
	if userID != "" {
		jar["user_heybox_id"] = userID
		jar["heybox_id"] = userID
	}
	if pkey != "" && jar["pkey"] == "" {
		jar["pkey"] = pkey
	}
	if userPkey != "" && jar["user_pkey"] == "" {
		jar["user_pkey"] = userPkey
	}
	if len(jar) == 0 {
		return ""
	}
	build := func() string {
		keys := make([]string, 0, len(jar))
		for k := range jar {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		parts := make([]string, 0, len(keys))
		for _, k := range keys {
			parts = append(parts, k+"="+jar[k])
		}
		return strings.Join(parts, "; ")
	}
	baseCookie := build()
	if validXhhTokenID(xhhTokenID) && jar["x_xhh_tokenid"] == "" {
		jar["x_xhh_tokenid"] = xhhTokenID
		merged := build()
		if len(merged) <= maxLoginCookieLen {
			return merged
		}
	}
	return baseCookie
}

func postSignedXHHForm(ctx context.Context, path string, extraQuery map[string]string, form url.Values, xhhTokenID string) (map[string]any, http.Header, error) {
	q := commonQuery("")
	for k, v := range extraQuery {
		if v != "" {
			q.Set(k, v)
		}
	}
	signQuery(path, q)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, loginXHHBase+path+"?"+q.Encode(), strings.NewReader(form.Encode()))
	if err != nil {
		return nil, nil, err
	}
	req.Header.Set("Accept", "application/json, text/plain, */*")
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded;charset=utf-8")
	req.Header.Set("Origin", baseHTTP)
	req.Header.Set("Referer", baseHTTP+"/")
	req.Header.Set("User-Agent", userAgent)
	if validXhhTokenID(xhhTokenID) {
		req.Header.Set("Cookie", "x_xhh_tokenid="+xhhTokenID)
	}
	resp, err := accountHTTP.Do(req)
	if err != nil {
		return nil, nil, errors.New("连接小黑盒登录服务失败")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, nil, fmt.Errorf("小黑盒登录接口返回 HTTP %d", resp.StatusCode)
	}
	var env map[string]any
	dec := json.NewDecoder(io.LimitReader(resp.Body, 1<<20))
	dec.UseNumber()
	if err := dec.Decode(&env); err != nil {
		return nil, nil, errors.New("登录响应格式无效")
	}
	return env, resp.Header, nil
}

func extractProfileFields(roots ...map[string]any) (nickname, avatar string) {
	queue := make([]map[string]any, 0, len(roots)*4)
	for _, r := range roots {
		if r == nil {
			continue
		}
		for _, subKey := range []string{"account_detail", "user_info", "account_info", "user", "my_room_info"} {
			if sub := mapValue(r, subKey); sub != nil {
				queue = append(queue, sub)
			}
		}
		queue = append(queue, r)
	}
	for _, src := range queue {
		if nickname == "" {
			for _, k := range []string{"nickname", "username", "nick_name", "user_name", "room_nickname"} {
				if v := strings.TrimSpace(stringValue(src, k)); v != "" {
					nickname = v
					break
				}
			}
		}
		if avatar == "" {
			avatar = avatarURL(src, "avatar", "avartar", "avatar_url", "avatar_thumb", "head_img", "icon")
		}
		if nickname != "" && avatar != "" {
			break
		}
	}
	return nickname, avatar
}

func extractAccountLoginResult(ctx context.Context, env map[string]any, headers http.Header, xhhTokenID string) (accountLoginResult, error) {
	res := mapValue(env, "result")
	detail := mapValue(res, "account_detail")
	userID := idStringValue(detail, "userid")
	if userID == "" {
		userID = idStringValue(detail, "user_id")
	}
	if userID == "" {
		userID = idStringValue(res, "userid")
	}
	if userID == "" {
		userID = idStringValue(res, "user_id")
	}
	if userID == "" {
		userID = idStringValue(res, "heybox_id")
	}
	if userID == "" {
		userID = idStringValue(res, "heyboxid")
	}
	pkey := strings.TrimSpace(stringValue(res, "pkey"))
	userPkey := strings.TrimSpace(stringValue(res, "user_pkey"))
	if userPkey == "" {
		userPkey = strings.TrimSpace(stringValue(detail, "user_pkey"))
	}
	cookie := mergeLoginCookies(headers.Values("Set-Cookie"), userID, pkey, userPkey, "")
	if userID == "" {
		userID = cookieValue(cookie, "user_heybox_id")
	}
	if !ensureValidLoginCookie(ctx, cookie) {
		return accountLoginResult{}, errors.New("登录结果缺少账号凭证")
	}
	cookie = mergeLoginCookies(headers.Values("Set-Cookie"), userID, pkey, userPkey, xhhTokenID)
	nickname, avatar := extractProfileFields(detail, res)
	if (nickname == "" || avatar == "") && userID != "" {
		pctx, cancel := context.WithTimeout(ctx, 5*time.Second)
		dn, da := fetchDirectProfile(pctx, cookie, userID)
		cancel()
		if nickname == "" {
			nickname = dn
		}
		if avatar == "" {
			avatar = da
		}
	}
	return accountLoginResult{
		LoggedIn: true,
		Cookie:   cookie,
		UserID:   userID,
		Nickname: nickname,
		Avatar:   avatar,
	}, nil
}

func sendLoginSMS(ctx context.Context, phoneCode, phoneNum, ticket, randstr, xhhTokenID, smDeviceID, cookieHint string) (smsSendResult, error) {
	code, okCode := normalizePhoneCode(phoneCode)
	num, okNum := normalizePhoneNum(phoneNum)
	if !okCode || !okNum {
		return smsSendResult{}, errors.New("请填写正确的手机号")
	}
	encPhone, err := encryptHeyboxField(code + num)
	if err != nil {
		return smsSendResult{}, errors.New("加密登录参数失败")
	}
	tok, _ := resolveTokenForRequest(ctx, xhhTokenID, smDeviceID, cookieHint, false)
	extra := map[string]string{"_notip": "true"}
	if t, rs := strings.TrimSpace(ticket), strings.TrimSpace(randstr); t != "" && rs != "" {
		extra["ticket"] = t
		extra["randstr"] = rs
		extra["captcha_type"] = "confirm"
	}
	form := url.Values{}
	if validXhhTokenID(tok) {
		form.Set("x_xhh_tokenid", tok)
	}
	form.Set("phone_num", encPhone)
	env, _, err := postSignedXHHForm(ctx, "/account/get_login_code/", extra, form, tok)
	if err != nil {
		return smsSendResult{}, err
	}
	switch stringValue(env, "status") {
	case "ok":
		res := mapValue(env, "result")
		remain := intValue(res, "remain_time")
		if remain <= 0 {
			remain = 60
		}
		return smsSendResult{
			Sent:       true,
			RemainTime: remain,
			Msg:        safeUpstreamLoginMsg(stringValue(env, "msg"), ""),
		}, nil
	case "show_captcha":
		res := mapValue(env, "result")
		return smsSendResult{
			CaptchaRequired: true,
			ChallengeMode:   "captcha",
			AppID:           sanitizeCaptchaAppID(res["appid"]),
		}, nil
	default:
		rawMsg := stringValue(env, "msg")
		if isMissingXhhTokenIDMsg(rawMsg) {
			if tok != "" {
				clearCachedXhhTokenIDIf(tok)
			}
			return smsSendResult{
				CaptchaRequired: true,
				ChallengeMode:   "device",
				AppID:           defaultCaptchaAppID,
			}, nil
		}
		return smsSendResult{}, errors.New(safeUpstreamLoginMsg(rawMsg, "发送验证码失败"))
	}
}

func loginWithSMS(ctx context.Context, phoneCode, phoneNum, smsCode, ticket, randstr, xhhTokenID, smDeviceID, cookieHint string) (accountLoginResult, error) {
	pcode, okCode := normalizePhoneCode(phoneCode)
	num, okNum := normalizePhoneNum(phoneNum)
	code := strings.TrimSpace(smsCode)
	if !okCode || !okNum {
		return accountLoginResult{}, errors.New("请填写正确的手机号")
	}
	if code == "" || len(code) > 16 {
		return accountLoginResult{}, errors.New("请输入有效的短信验证码")
	}
	encPhone, err := encryptHeyboxField(pcode + num)
	if err != nil {
		return accountLoginResult{}, errors.New("加密登录参数失败")
	}
	tok, _ := resolveTokenForRequest(ctx, xhhTokenID, smDeviceID, cookieHint, false)
	extra := map[string]string{"code": code}
	if t, rs := strings.TrimSpace(ticket), strings.TrimSpace(randstr); t != "" && rs != "" {
		extra["ticket"] = t
		extra["randstr"] = rs
		extra["captcha_type"] = "confirm"
	}
	form := url.Values{}
	if validXhhTokenID(tok) {
		form.Set("x_xhh_tokenid", tok)
	}
	form.Set("phone_num", encPhone)
	env, headers, err := postSignedXHHForm(ctx, "/account/login_code/", extra, form, tok)
	if err != nil {
		return accountLoginResult{}, err
	}
	switch stringValue(env, "status") {
	case "ok":
		return extractAccountLoginResult(ctx, env, headers, tok)
	case "show_captcha":
		res := mapValue(env, "result")
		return accountLoginResult{
			CaptchaRequired: true,
			ChallengeMode:   "captcha",
			AppID:           sanitizeCaptchaAppID(res["appid"]),
		}, nil
	default:
		rawMsg := stringValue(env, "msg")
		if isMissingXhhTokenIDMsg(rawMsg) {
			if tok != "" {
				clearCachedXhhTokenIDIf(tok)
			}
			return accountLoginResult{
				CaptchaRequired: true,
				ChallengeMode:   "device",
				AppID:           defaultCaptchaAppID,
			}, nil
		}
		return accountLoginResult{}, errors.New(safeUpstreamLoginMsg(rawMsg, "验证码登录失败"))
	}
}

func loginWithPassword(ctx context.Context, phoneCode, phoneNum, password, ticket, randstr, xhhTokenID, smDeviceID, cookieHint string) (accountLoginResult, error) {
	pcode, okCode := normalizePhoneCode(phoneCode)
	num, okNum := normalizePhoneNum(phoneNum)
	if !okCode || !okNum {
		return accountLoginResult{}, errors.New("请填写正确的手机号")
	}
	if password == "" {
		return accountLoginResult{}, errors.New("请输入小黑盒密码")
	}
	if len(password) > maxHeyboxRSABytes {
		return accountLoginResult{}, errors.New("密码长度超出限制")
	}
	encPhone, err := encryptHeyboxField(pcode + num)
	if err != nil {
		return accountLoginResult{}, errors.New("加密登录参数失败")
	}
	encPwd, err := encryptHeyboxField(password)
	if err != nil {
		return accountLoginResult{}, errors.New("加密登录参数失败")
	}
	tok, _ := resolveTokenForRequest(ctx, xhhTokenID, smDeviceID, cookieHint, false)
	extra := map[string]string{}
	if t, rs := strings.TrimSpace(ticket), strings.TrimSpace(randstr); t != "" && rs != "" {
		extra["ticket"] = t
		extra["randstr"] = rs
		extra["captcha_type"] = "confirm"
	}
	form := url.Values{}
	if validXhhTokenID(tok) {
		form.Set("x_xhh_tokenid", tok)
	}
	form.Set("phone_num", encPhone)
	form.Set("pwd", encPwd)
	env, headers, err := postSignedXHHForm(ctx, "/account/login/", extra, form, tok)
	if err != nil {
		return accountLoginResult{}, err
	}
	switch stringValue(env, "status") {
	case "ok":
		return extractAccountLoginResult(ctx, env, headers, tok)
	case "show_captcha":
		res := mapValue(env, "result")
		return accountLoginResult{
			CaptchaRequired: true,
			ChallengeMode:   "captcha",
			AppID:           sanitizeCaptchaAppID(res["appid"]),
		}, nil
	default:
		rawMsg := stringValue(env, "msg")
		if isMissingXhhTokenIDMsg(rawMsg) {
			if tok != "" {
				clearCachedXhhTokenIDIf(tok)
			}
			return accountLoginResult{
				CaptchaRequired: true,
				ChallengeMode:   "device",
				AppID:           defaultCaptchaAppID,
			}, nil
		}
		return accountLoginResult{}, errors.New(safeUpstreamLoginMsg(rawMsg, "密码登录失败"))
	}
}

func fetchLoginQR(ctx context.Context, xhhTokenID, cookieHint string) (loginQRResult, error) {
	const path = "/account/heychat/get_qr/"
	q := commonQuery("")
	q.Set("app", "web")
	signQuery(path, q)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, loginXHHBase+path+"?"+q.Encode(), nil)
	if err != nil {
		return loginQRResult{}, err
	}
	req.Header.Set("Accept", "application/json, text/plain, */*")
	req.Header.Set("Origin", baseHTTP)
	req.Header.Set("Referer", baseHTTP+"/")
	req.Header.Set("User-Agent", userAgent)
	if tok := resolveXhhTokenID(xhhTokenID, cookieHint); validXhhTokenID(tok) {
		req.Header.Set("Cookie", "x_xhh_tokenid="+tok)
	}
	resp, err := accountHTTP.Do(req)
	if err != nil {
		return loginQRResult{}, errors.New("连接小黑盒登录服务失败")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return loginQRResult{}, fmt.Errorf("获取登录二维码失败（HTTP %d）", resp.StatusCode)
	}
	var env map[string]any
	dec := json.NewDecoder(io.LimitReader(resp.Body, 1<<20))
	dec.UseNumber()
	if err := dec.Decode(&env); err != nil {
		return loginQRResult{}, errors.New("登录二维码响应格式无效")
	}
	if stringValue(env, "status") != "ok" {
		return loginQRResult{}, errors.New(safeUpstreamLoginMsg(stringValue(env, "msg"), "获取登录二维码失败"))
	}
	res := mapValue(env, "result")
	qr := strings.TrimSpace(stringValue(res, "qr"))
	if !validQRToken(qr) {
		return loginQRResult{}, errors.New("未返回有效的登录二维码标识")
	}
	expire := intValue(res, "expire")
	if expire <= 0 {
		expire = defaultQRExpire
	}
	return loginQRResult{
		QR:     qr,
		URL:    qrLoginBaseURL + qr,
		Expire: expire,
	}, nil
}

func pollLoginQR(ctx context.Context, qr, xhhTokenID, cookieHint string) (loginQRPollResult, error) {
	qr = strings.TrimSpace(qr)
	if !validQRToken(qr) {
		return loginQRPollResult{}, errors.New("二维码标识无效")
	}
	const path = "/account/qr_state/"
	q := commonQuery("")
	q.Set("app", "web")
	q.Set("qr", qr)
	signQuery(path, q)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, loginXHHBase+path+"?"+q.Encode(), nil)
	if err != nil {
		return loginQRPollResult{}, err
	}
	req.Header.Set("Accept", "application/json, text/plain, */*")
	req.Header.Set("Origin", baseHTTP)
	req.Header.Set("Referer", baseHTTP+"/")
	req.Header.Set("User-Agent", userAgent)
	tok := resolveXhhTokenID(xhhTokenID, cookieHint)
	if validXhhTokenID(tok) {
		req.Header.Set("Cookie", "x_xhh_tokenid="+tok)
	}
	resp, err := accountHTTP.Do(req)
	if err != nil {
		return loginQRPollResult{}, errors.New("查询扫码状态失败")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return loginQRPollResult{}, fmt.Errorf("查询扫码状态失败（HTTP %d）", resp.StatusCode)
	}
	var env map[string]any
	dec := json.NewDecoder(io.LimitReader(resp.Body, 1<<20))
	dec.UseNumber()
	if err := dec.Decode(&env); err != nil {
		return loginQRPollResult{}, errors.New("扫码状态响应格式无效")
	}
	if stringValue(env, "status") != "ok" {
		return loginQRPollResult{}, errors.New(safeUpstreamLoginMsg(stringValue(env, "msg"), "查询扫码状态失败"))
	}
	res := mapValue(env, "result")
	state := safeUpstreamLoginMsg(stringValue(res, "error"), "error")
	out := loginQRPollResult{
		State:    state,
		ErrorMsg: safeUpstreamLoginMsg(stringValue(res, "error_msg"), ""),
	}
	if state != "ok" {
		return out, nil
	}
	detail := mapValue(res, "account_detail")
	userID := idStringValue(detail, "userid")
	if userID == "" {
		userID = idStringValue(detail, "user_id")
	}
	if userID == "" {
		userID = idStringValue(res, "userid")
	}
	if userID == "" {
		userID = idStringValue(res, "user_id")
	}
	if userID == "" {
		userID = idStringValue(res, "heybox_id")
	}
	if userID == "" {
		userID = idStringValue(res, "heyboxid")
	}
	pkey := strings.TrimSpace(stringValue(res, "pkey"))
	userPkey := strings.TrimSpace(stringValue(res, "user_pkey"))
	if userPkey == "" {
		userPkey = strings.TrimSpace(stringValue(detail, "user_pkey"))
	}
	baseCookie := mergeLoginCookies(resp.Header.Values("Set-Cookie"), userID, pkey, userPkey, "")
	if userID == "" {
		userID = cookieValue(baseCookie, "user_heybox_id")
	}
	if !ensureValidLoginCookie(ctx, baseCookie) {
		return loginQRPollResult{}, errors.New("登录结果缺少账号凭证")
	}
	out.Cookie = mergeLoginCookies(resp.Header.Values("Set-Cookie"), userID, pkey, userPkey, tok)
	out.UserID = userID
	out.Nickname, out.Avatar = extractProfileFields(detail, res)
	if (out.Nickname == "" || out.Avatar == "") && userID != "" {
		pctx, cancel := context.WithTimeout(ctx, 5*time.Second)
		dn, da := fetchDirectProfile(pctx, out.Cookie, userID)
		cancel()
		if out.Nickname == "" {
			out.Nickname = dn
		}
		if out.Avatar == "" {
			out.Avatar = da
		}
	}
	return out, nil
}

func hasSetCookieMaxAgeZero(hdr string) bool {
	semi := strings.IndexByte(hdr, ';')
	for semi >= 0 {
		rest := hdr[semi+1:]
		next := strings.IndexByte(rest, ';')
		attr := rest
		if next >= 0 {
			attr = rest[:next]
			semi += 1 + next
		} else {
			semi = -1
		}
		eq := strings.IndexByte(attr, '=')
		if eq < 0 {
			continue
		}
		k := strings.TrimSpace(attr[:eq])
		if !strings.EqualFold(k, "max-age") {
			continue
		}
		v := strings.TrimSpace(attr[eq+1:])
		if n, err := strconv.ParseInt(v, 10, 64); err == nil && n <= 0 {
			return true
		}
		if strings.HasPrefix(v, "-") {
			return true
		}
	}
	return false
}

func hasSafeCookieTokenChars(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c <= 0x20 || c >= 0x7F || c == ';' || c == ',' {
			return false
		}
	}
	return true
}

func parseCookieHeaderMap(cookie string) map[string]string {
	out := make(map[string]string)
	for _, part := range strings.Split(cookie, ";") {
		eq := strings.IndexByte(part, '=')
		if eq <= 0 {
			continue
		}
		name := strings.TrimSpace(part[:eq])
		val := strings.TrimSpace(part[eq+1:])
		if name != "" && val != "" {
			out[name] = val
		}
	}
	return out
}

func renewHeyboxCookie(ctx context.Context, cookie string) (cookieRenewResult, error) {
	trimmedCookie := strings.TrimSpace(cookie)
	if trimmedCookie == "" || len(trimmedCookie) > maxLoginCookieLen {
		return cookieRenewResult{}, errors.New("小黑盒 Cookie 无效或过长")
	}
	expectedUID := strings.TrimSpace(cookieValue(trimmedCookie, "user_heybox_id"))
	if expectedUID == "" {
		return cookieRenewResult{}, errors.New("Cookie 缺少 user_heybox_id")
	}

	// Step 1: Exchange current authenticated cookie for a short-lived web login token.
	const genPath = "/account/gen_token_for_web_login/"
	q1 := commonQuery(expectedUID)
	q1.Set("_notip", "1")
	signQuery(genPath, q1)
	req1, err := http.NewRequestWithContext(ctx, http.MethodGet, loginXHHBase+genPath+"?"+q1.Encode(), nil)
	if err != nil {
		return cookieRenewResult{}, err
	}
	req1.Header.Set("Accept", "application/json, text/plain, */*")
	req1.Header.Set("Cookie", trimmedCookie)
	req1.Header.Set("Origin", baseHTTP)
	req1.Header.Set("Referer", baseHTTP+"/")
	req1.Header.Set("User-Agent", userAgent)
	resp1, err := accountHTTP.Do(req1)
	if err != nil {
		return cookieRenewResult{}, errors.New("连接小黑盒续期服务失败")
	}
	var env1 map[string]any
	dec1 := json.NewDecoder(io.LimitReader(resp1.Body, 1<<20))
	dec1.UseNumber()
	decodeErr1 := dec1.Decode(&env1)
	_ = resp1.Body.Close()
	if resp1.StatusCode != http.StatusOK {
		return cookieRenewResult{}, fmt.Errorf("生成续期令牌失败 HTTP %d", resp1.StatusCode)
	}
	if decodeErr1 != nil {
		return cookieRenewResult{}, errors.New("生成续期令牌响应格式无效")
	}
	if stringValue(env1, "status") != "ok" {
		return cookieRenewResult{}, errors.New(safeUpstreamLoginMsg(stringValue(env1, "msg"), "当前小黑盒凭据已失效，请重新登录"))
	}
	webToken := strings.TrimSpace(stringValue(mapValue(env1, "result"), "token"))
	if webToken == "" || len(webToken) > 512 || !hasSafeCookieTokenChars(webToken) {
		return cookieRenewResult{}, errors.New("小黑盒续期令牌无效")
	}

	// Step 2: Redeem token without auth cookie to obtain fresh 30-day Set-Cookie credentials.
	const redeemPath = "/account/web_login_with_token/"
	q2 := commonQuery("")
	q2.Set("token", webToken)
	q2.Set("_notip", "1")
	signQuery(redeemPath, q2)
	req2, err := http.NewRequestWithContext(ctx, http.MethodGet, loginXHHBase+redeemPath+"?"+q2.Encode(), nil)
	if err != nil {
		return cookieRenewResult{}, err
	}
	req2.Header.Set("Accept", "application/json, text/plain, */*")
	req2.Header.Set("Origin", baseHTTP)
	req2.Header.Set("Referer", baseHTTP+"/")
	req2.Header.Set("User-Agent", userAgent)
	if tokID := strings.TrimSpace(cookieValue(trimmedCookie, "x_xhh_tokenid")); validXhhTokenID(tokID) {
		req2.Header.Set("Cookie", "x_xhh_tokenid="+tokID)
	}
	resp2, err := accountHTTP.Do(req2)
	if err != nil {
		return cookieRenewResult{}, errors.New("兑换小黑盒续期凭据失败")
	}
	var env2 map[string]any
	dec2 := json.NewDecoder(io.LimitReader(resp2.Body, 1<<20))
	dec2.UseNumber()
	decodeErr2 := dec2.Decode(&env2)
	setCookies := resp2.Header.Values("Set-Cookie")
	_ = resp2.Body.Close()
	if resp2.StatusCode != http.StatusOK {
		return cookieRenewResult{}, fmt.Errorf("兑换小黑盒续期凭据 HTTP %d", resp2.StatusCode)
	}
	if decodeErr2 != nil {
		return cookieRenewResult{}, errors.New("小黑盒续期响应格式无效")
	}
	if stringValue(env2, "status") != "ok" {
		return cookieRenewResult{}, errors.New(safeUpstreamLoginMsg(stringValue(env2, "msg"), "兑换小黑盒续期凭据失败"))
	}

	// Process Set-Cookie directives in order so deletions remove revoked cookies cleanly.
	freshCookies := make(map[string]string)
	deletedCookies := make(map[string]bool)
	for _, hdr := range setCookies {
		pair := hdr
		if idx := strings.IndexByte(pair, ';'); idx >= 0 {
			pair = pair[:idx]
		}
		eq := strings.IndexByte(pair, '=')
		if eq <= 0 {
			continue
		}
		name := strings.TrimSpace(pair[:eq])
		val := strings.TrimSpace(pair[eq+1:])
		if name == "" || !hasSafeCookieTokenChars(name) {
			continue
		}
		if hasSetCookieMaxAgeZero(hdr) || val == "" || strings.EqualFold(val, "deleted") {
			delete(freshCookies, name)
			deletedCookies[name] = true
			continue
		}
		if !hasSafeCookieTokenChars(val) {
			continue
		}
		delete(deletedCookies, name)
		freshCookies[name] = val
	}

	if freshCookies["user_pkey"] == "" && freshCookies["pkey"] == "" {
		return cookieRenewResult{}, errors.New("小黑盒续期响应未下发新的登录凭据")
	}
	if deletedCookies["user_heybox_id"] {
		return cookieRenewResult{}, errors.New("小黑盒续期响应清除了账号身份")
	}
	if v := freshCookies["user_heybox_id"]; v != "" && v != expectedUID {
		return cookieRenewResult{}, errors.New("小黑盒续期返回的账号 ID 不匹配")
	}
	if v := freshCookies["heybox_id"]; v != "" && v != expectedUID {
		return cookieRenewResult{}, errors.New("小黑盒续期返回的账号 ID 不匹配")
	}

	res2 := mapValue(env2, "result")
	detail2 := mapValue(res2, "account_detail")
	bodyUID := idStringValue(detail2, "userid")
	if bodyUID == "" {
		bodyUID = idStringValue(detail2, "user_id")
	}
	if bodyUID == "" {
		bodyUID = idStringValue(res2, "userid")
	}
	if bodyUID == "" {
		bodyUID = idStringValue(res2, "user_id")
	}
	if bodyUID == "" {
		bodyUID = idStringValue(res2, "heybox_id")
	}
	if bodyUID == "" {
		bodyUID = idStringValue(res2, "heyboxid")
	}
	if bodyUID != "" && bodyUID != expectedUID {
		return cookieRenewResult{}, errors.New("小黑盒续期返回的账号身份不匹配")
	}

	// Merge fresh Set-Cookie keys over existing cookie while preserving non-rotated keys (e.g. x_xhh_tokenid).
	merged := parseCookieHeaderMap(trimmedCookie)
	for delKey := range deletedCookies {
		delete(merged, delKey)
	}
	for k, v := range freshCookies {
		merged[k] = v
	}
	merged["user_heybox_id"] = expectedUID
	if !deletedCookies["heybox_id"] {
		merged["heybox_id"] = expectedUID
	}
	keys := make([]string, 0, len(merged))
	for k := range merged {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(keys))
	for _, k := range keys {
		parts = append(parts, k+"="+merged[k])
	}
	mergedCookie := strings.Join(parts, "; ")
	if len(mergedCookie) > maxLoginCookieLen {
		return cookieRenewResult{}, errors.New("续期后的小黑盒 Cookie 长度超出限制")
	}

	nickname, avatar := extractProfileFields(detail2, res2)
	return cookieRenewResult{
		Cookie:   mergedCookie,
		UserID:   expectedUID,
		Nickname: nickname,
		Avatar:   avatar,
	}, nil
}

// fetchDirectProfile queries Heybox's direct user profile API using the signed-in Cookie.
func fetchDirectProfile(ctx context.Context, cookie, userID string) (nickname, avatar string) {
	if cookie == "" || userID == "" {
		return "", ""
	}
	const path = "/bbs/app/profile/user/profile"
	q := commonQuery(userID)
	q.Set("userid", userID)
	signQuery(path, q)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, loginXHHBase+path+"?"+q.Encode(), nil)
	if err != nil {
		return "", ""
	}
	req.Header.Set("Accept", "application/json, text/plain, */*")
	req.Header.Set("Cookie", cookie)
	req.Header.Set("Referer", baseHTTP+"/app/")
	req.Header.Set("User-Agent", userAgent)
	resp, err := accountHTTP.Do(req)
	if err != nil {
		return "", ""
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", ""
	}
	var env map[string]any
	dec := json.NewDecoder(io.LimitReader(resp.Body, 2<<20))
	dec.UseNumber()
	if err := dec.Decode(&env); err != nil || stringValue(env, "status") != "ok" {
		return "", ""
	}
	return extractProfileFields(mapValue(env, "result"))
}

// fetchProfileFromRoomUsers queries HeyChat's /chatroom/v2/room/users member directory
// (pure HTTP GET, zero voice signaling) to locate the signed-in user's nickname & avatar.
func fetchProfileFromRoomUsers(ctx context.Context, cookie, userID, roomID string) (nickname, avatar string) {
	if !validRoomID(roomID) || userID == "" {
		return "", ""
	}
	const pageSize = 100
	const maxPages = 5
	for page := 0; page < maxPages; page++ {
		const path = "/chatroom/v2/room/users"
		q := commonQuery(userID)
		q.Set("room_id", roomID)
		q.Set("offset", strconv.Itoa(page*pageSize))
		q.Set("limit", strconv.Itoa(pageSize))
		signQuery(path, q)
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, profileChatBase+path+"?"+q.Encode(), nil)
		if err != nil {
			return nickname, avatar
		}
		req.Header.Set("Accept", "application/json, text/plain, */*")
		req.Header.Set("Cookie", cookie)
		req.Header.Set("Referer", profileChatBase+"/app/room/"+roomID)
		req.Header.Set("User-Agent", userAgent)
		resp, err := accountHTTP.Do(req)
		if err != nil {
			return nickname, avatar
		}
		var env map[string]any
		dec := json.NewDecoder(io.LimitReader(resp.Body, 4<<20))
		dec.UseNumber()
		decodeErr := dec.Decode(&env)
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusOK || decodeErr != nil || stringValue(env, "status") != "ok" {
			return nickname, avatar
		}
		result := mapValue(env, "result")
		roomInfo := mapValue(result, "room_info")
		var rawUsers []any
		if roomInfo != nil {
			rawUsers, _ = roomInfo["user_info"].([]any)
		}
		if len(rawUsers) == 0 && result != nil {
			if list, ok := result["user_info"].([]any); ok && len(list) > 0 {
				rawUsers = list
			} else if list, ok := result["users"].([]any); ok && len(list) > 0 {
				rawUsers = list
			}
		}
		for _, entry := range rawUsers {
			u, _ := entry.(map[string]any)
			if u == nil {
				continue
			}
			uid := idStringValue(u, "user_id")
			if uid == "" {
				uid = idStringValue(u, "userid")
			}
			if uid == "" {
				if ui := mapValue(u, "user_info"); ui != nil {
					uid = idStringValue(ui, "user_id")
					if uid == "" {
						uid = idStringValue(ui, "userid")
					}
				}
			}
			if uid != userID {
				continue
			}
			n, a := extractProfileFields(u)
			if nickname == "" {
				nickname = n
			}
			if avatar == "" {
				avatar = a
			}
			if nickname != "" && avatar != "" {
				return nickname, avatar
			}
		}
		if len(rawUsers) < pageSize {
			break
		}
	}
	return nickname, avatar
}

// fetchAccountProfile resolves the signed-in user's nickname & avatar via:
// 1. Direct Heybox user profile API (/bbs/app/profile/user/profile)
// 2. HeyChat room members directory (/chatroom/v2/room/users, pure HTTP GET)
// 3. Room snapshot fallback (if user is currently in a voice channel)
func fetchAccountProfile(ctx context.Context, cookie string, roomIDs []string) (accountProfile, error) {
	userID := cookieValue(cookie, "user_heybox_id")
	if userID == "" {
		return accountProfile{}, errors.New("Cookie 中缺少 user_heybox_id")
	}
	prof := accountProfile{UserID: userID}

	if n, a := fetchDirectProfile(ctx, cookie, userID); n != "" || a != "" {
		prof.Nickname = n
		prof.Avatar = a
		if prof.Nickname != "" && prof.Avatar != "" {
			return prof, nil
		}
	}

	seen := make(map[string]bool)
	checked := 0
	for _, rid := range roomIDs {
		if !validRoomID(rid) || seen[rid] {
			continue
		}
		seen[rid] = true
		checked++
		n, a := fetchProfileFromRoomUsers(ctx, cookie, userID, rid)
		if prof.Nickname == "" {
			prof.Nickname = n
		}
		if prof.Avatar == "" {
			prof.Avatar = a
		}
		if prof.Nickname != "" && prof.Avatar != "" {
			return prof, nil
		}
		if checked >= 5 {
			break
		}
	}

	for _, rid := range roomIDs {
		if !validRoomID(rid) {
			continue
		}
		ws, _, snap, err := openRoomWithSnapshot(ctx, cookie, rid)
		if err == nil {
			_ = ws.Close()
			view := mapValue(snap, "view")
			for _, m := range parseMemberOptions(view["members"]) {
				if m.UserID == userID {
					if prof.Nickname == "" {
						prof.Nickname = m.Nickname
					}
					if prof.Avatar == "" {
						prof.Avatar = m.Avatar
					}
				}
			}
			n, a := extractProfileFields(mapValue(view, "my_room_info"))
			if prof.Nickname == "" {
				prof.Nickname = n
			}
			if prof.Avatar == "" {
				prof.Avatar = a
			}
		}
		break
	}
	return prof, nil
}
