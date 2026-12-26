package main

import (
	"bytes"
	"compress/zlib"
	"context"
	"crypto"
	"crypto/aes"
	"crypto/cipher"
	"crypto/md5"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"net/url"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	defaultOopzGatewayBase    = "https://gateway.oopz.cn"
	defaultOopzAppVersion     = "91824"
	defaultOopzClientVersion  = "0.91.824"
	defaultOopzUserAgent      = "Oopz/0.91.824 (dart:io)"
	defaultOopzPlatform       = "windows"
	defaultOopzChannel        = "Windows"
	defaultOopzWeb            = "false"
	defaultOopzCaptchaAppID   = "193162446"
	defaultOopzExpireSeconds  = int64(165600) // 46 hours
	maxOopzAreaMemberOffset   = int64(1000000)
	maxOopzAreaMemberPageSpan = int64(99)
	maxOopzPasswordBytes      = 190
	maxOopzCaptchaTicketBytes = 3072
	maxOopzCaptchaRandBytes   = 256

	// Oopz desktop client 0.91.824 sign_v0 PKCS#8 RSA-2048 private key.
	oopzSignV0Pkcs8Base64 = "MIIEwAIBADANBgkqhkiG9w0BAQEFAASCBKowggSmAgEAAoIBAQDZUy5i4YDEHu91" +
		"iesehDeVs+n6l+wwitb3jKvzxB525xxInm/nTQczQDJWrQMZH/LZPZHjaEh6YT1E" +
		"p2WjFAI1haw/SiKAH/HbS+emNaq2pxrO6a4/DymQmQvhz72+7rPF6bT8hjMmu+Ez" +
		"XhfL5q7m5QVC+XndU9M15nlBy5s5+SUaNAmq6F6gXNhQ6t8pEdQuOUHN/fumiKF7" +
		"b/vAcMgxsOUyiLGcOaRYJOK/gXwrrxJYXPtkEiAcxvZc3bRiaWp+VbmGe46lBIbH" +
		"jnSMVGNKcXR7sayhXAQdiK66zipkjR3zEwHsU/oVdHtGtvwRVZx3NwVmmyjZy4g3" +
		"lyMR2LDPAgMBAAECggEBAKjcUwyNvymkB9fCRCg//5iYZNNLvD+zgXhzmyAbYLhu" +
		"trFOOhD07wVJelOStveMtXtKtdKGsto0OBDiKLzfzR+dL8s1ZT08lQYaInIo/O5T" +
		"RSdEtxlURK2P3YWljv+OJa0//FrCQ3hzP3ZURBUwtvG9PategOwSN+iHnewbsg8G" +
		"MbSeAPFZR/2Jox2pjLNQwLQsQ7CzeH+AwGT4UqRRTnDkKFfC09Lxn4Gi/U8a85r+" +
		"y5pu4ceWmltk8yhLjDaRf4nXTV+k3bkJlmeKptrKN5QZbdhsP74DX5CRt13woNor" +
		"t7XOeJUBtlCVDRoId5FYQ0qhly/6tV0Tc7z2ty0lTFECgYEA/1ZuQ4i/kaRGeY2m" +
		"YlzZHf34X25SW48SicSbCjQ9oVQXWX5nA3ZRwFrsIIiMBvTKn0Hd39qXtzg3RCWZ" +
		"3qmxXbo0kJJqEpsjifLoIA4kt5EG3wHgR0KFSpfG6+nUl5Bb1dBaI4IzBwXfj1uy" +
		"46YoRxCIrjPbgBx+Hy75TbpuuEUCgYEA2eOBnbecFwrwnKRqrEqR/xHQNpN51DhF" +
		"8RNmnc9N7vYKHFl0D0Q7tqWLDP1+2a4gtrqgEMGSIPjqUMAdUCpyqZ8A9YT2vhPg" +
		"aEIg/n0dczSwzjHOdY6aP5nMnsrcmi9Qfej1JOZfMNhI3sVvIOfa2kIMNhINOTwv" +
		"76meU0k26AMCgYEA1Vh7YzRUlLWFKTVhC5j21OeK6vn8GIKQA8rhnIIP6MehhuZl" +
		"3m+zWRzfZUOSdJF+59iaMdusnqt7Cha83V4+U8ks+ItN0+QKqs3qhDYtGbA05Irl" +
		"wcTkKHJvBFlph4ZYJWwklLzKNBkFNfxxmWMRDmfTPHMZ+Y5VF2shZX/b2V0CgYEA" +
		"xmqG/jjVy6YKtpqDCaJekQiHsytZJgiYqJAiQlMlhRZI3sgXCE/6kLjvh0TQ3ynS" +
		"YJRSbu/XQm9p8V8BUp9VC2HgXbRXfYBcOpT9tsH4r5Cr8RkqCaNyk7havb++ZCny" +
		"ArbBhnjC9pf+w97G9BAvG9JJjHOj1xsYDAdKRk3F0kECgYEArY4tlfMAFln9gqw8" +
		"UCnK7Yp6weA5SGpq8gCiva34emeK3w+wtnYdc0L8I44HxA4CRZUU7PFlmlXXOPVr" +
		"6TmXNMiCA3qS6L9zXdWfe3P3vfeG6YLrOmx5qfdCZYWjYxg0YxIsZFM0VVu096oz" +
		"oD4Lu2Rvhjq0M42QCFpuxdzqVJI="

	// Official Oopz desktop 0.91.824 RSA-2048 OAEP-SHA256 public modulus n (e = 65537).
	oopzPasswordRsaModulusB64Url = "wf935Evk12yBMDq5u-2WGXG7rI80-WTu5BQXVnMm2HRZWKmOEdjW5XG4WhsbidDF" +
		"2hhxO4emVqRlEE-EAZ8Ro936fk-oDvuYcLGbe_AUhgkb_uCldl32inF7dYXuONb-" +
		"eigNSlGjapv8Ef__rFi0srg1dJg7_j8IQBm2RC5Hgd98-7QKokpjZHQmi-WpYAya" +
		"W7rZk1s6Ac6vZiAAq8HEa-eaEFTeQBcxrgYMwL65FfNFomh3Xvd1tMMtTx-dp4df" +
		"ARfJB8UHhC8_xsUlHp14KYg4YRq9eRelnM_pV1ZXEAjPCbl6hwEsGrxWz40m-OeV" +
		"sEZy-XGcoeeZfZ5dbTsicQ"

	oopzSettingsAesKeyB64 = "blkzbXhVeHMxSkNYN3NQNFlyZDVZRGF5WEc2NVRQSHI="
	oopzSettingsAesIvB64  = "8ypRJNyK5KY4IDb3ZMTekQ=="
)

var (
	oopzGatewayBase = defaultOopzGatewayBase
	oopzSignMethod  atomic.Int32
	oopzSignKeyOnce sync.Once
	oopzSignKey     *rsa.PrivateKey
	oopzSignKeyErr  error
	oopzPwdKeyOnce  sync.Once
	oopzPwdKey      *rsa.PublicKey
	oopzPwdKeyErr   error
)

type oopzAuth struct {
	UID       string `json:"uid"`
	Signature string `json:"signature"`
	DeviceID  string `json:"device_id"`
}

type oopzQrCreateResult struct {
	Code      string `json:"code"`
	QRContent string `json:"qr_content"`
	ExpireAt  int64  `json:"expire_at"`
}

type oopzSignatureRotation struct {
	UID          string `json:"uid"`
	OldSignature string `json:"old_signature"`
	NewSignature string `json:"new_signature"`
}

type oopzRotationSink struct {
	mu       sync.Mutex
	disabled bool
	rotated  *oopzSignatureRotation
}

type oopzRotationCtxKey struct{}

func withOopzRotationSink(ctx context.Context, sink *oopzRotationSink) context.Context {
	return context.WithValue(ctx, oopzRotationCtxKey{}, sink)
}

func withOopzRotationDisabled(ctx context.Context) context.Context {
	return context.WithValue(ctx, oopzRotationCtxKey{}, &oopzRotationSink{disabled: true})
}

func recordOopzSignatureRotation(ctx context.Context, uid, oldSig, newSig string) {
	sink, _ := ctx.Value(oopzRotationCtxKey{}).(*oopzRotationSink)
	if sink == nil || sink.disabled {
		return
	}
	sink.mu.Lock()
	sink.rotated = &oopzSignatureRotation{
		UID:          uid,
		OldSignature: oldSig,
		NewSignature: newSig,
	}
	sink.mu.Unlock()
}

func hasSafeOopzSignatureChars(s string) bool {
	if s == "" || len(s) > 1024 {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] <= 0x20 || s[i] >= 0x7F {
			return false
		}
	}
	return true
}

func oopzFirstOptionalBool(m map[string]any, keys ...string) *bool {
	for _, k := range keys {
		if v, ok := oopzFindCI(m, k); ok && v != nil {
			switch x := v.(type) {
			case bool:
				b := x
				return &b
			case json.Number:
				if n, err := x.Int64(); err == nil {
					b := n != 0
					return &b
				}
			case float64:
				b := x != 0
				return &b
			case string:
				low := strings.ToLower(strings.TrimSpace(x))
				if low == "true" || low == "1" || low == "yes" {
					b := true
					return &b
				}
				if low == "false" || low == "0" || low == "no" {
					b := false
					return &b
				}
			}
		}
	}
	return nil
}

type oopzQrStatusResult struct {
	Status               string `json:"status"`
	Confirmed            bool   `json:"confirmed"`
	Expired              bool   `json:"expired"`
	Cancelled            bool   `json:"cancelled"`
	UID                  string `json:"uid,omitempty"`
	Signature            string `json:"signature,omitempty"`
	SignatureNearExpired int64  `json:"signature_near_expired,omitempty"`
	Nickname             string `json:"nickname,omitempty"`
	Avatar               string `json:"avatar,omitempty"`
	CommonID             string `json:"common_id,omitempty"`
	Stealth              bool   `json:"stealth"`
	Message              string `json:"message,omitempty"`
}

type oopzSmsSendResult struct {
	Sent            bool   `json:"sent,omitempty"`
	CaptchaRequired bool   `json:"captcha_required,omitempty"`
	AppID           string `json:"appid,omitempty"`
	RemainTime      int    `json:"remain_time,omitempty"`
	Msg             string `json:"msg,omitempty"`
}

type oopzLoginResult struct {
	LoggedIn             bool   `json:"logged_in"`
	UID                  string `json:"uid"`
	Signature            string `json:"signature"`
	SignatureNearExpired int64  `json:"signature_near_expired,omitempty"`
	Nickname             string `json:"nickname,omitempty"`
	Avatar               string `json:"avatar,omitempty"`
	CommonID             string `json:"common_id,omitempty"`
	Stealth              *bool  `json:"stealth,omitempty"`
	DeviceID             string `json:"device_id,omitempty"`
}

type oopzPersonProfile struct {
	UID      string `json:"uid"`
	CommonID string `json:"common_id,omitempty"`
	Nickname string `json:"nickname,omitempty"`
	Avatar   string `json:"avatar,omitempty"`
}

type oopzArea struct {
	AreaID    string `json:"area_id"`
	Code      string `json:"code,omitempty"`
	Name      string `json:"name"`
	Avatar    string `json:"avatar,omitempty"`
	Banner    string `json:"banner,omitempty"`
	Owner     string `json:"owner,omitempty"`
	GroupID   string `json:"group_id,omitempty"`
	GroupName string `json:"group_name,omitempty"`
}

type oopzChannelGroup struct {
	GroupID string `json:"group_id"`
	Name    string `json:"name"`
	Sort    int64  `json:"sort"`
}

type oopzAreaSnapshot struct {
	AreaID        string             `json:"area_id"`
	AreaName      string             `json:"area_name,omitempty"`
	Groups        []oopzChannelGroup `json:"groups"`
	VoiceChannels []oopzChannel      `json:"voice_channels"`
	TextChannels  []oopzChannel      `json:"text_channels"`
}

type oopzAreaMember struct {
	UserID        string `json:"user_id"`
	CommonID      string `json:"common_id,omitempty"`
	Nickname      string `json:"nickname"`
	Avatar        string `json:"avatar,omitempty"`
	Online        bool   `json:"online"`
	ActivityKind  string `json:"activity_kind,omitempty"`
	ActivityLabel string `json:"activity_label,omitempty"`
}

type oopzAreaMembersResult struct {
	AreaID     string           `json:"area_id"`
	TotalCount int64            `json:"total_count"`
	RawCount   int64            `json:"raw_count"`
	Members    []oopzAreaMember `json:"members"`
}

type oopzChatImage struct {
	URL    string `json:"url"`
	Width  int64  `json:"width,omitempty"`
	Height int64  `json:"height,omitempty"`
}

type oopzChatMessage struct {
	MessageID     string          `json:"msg_id"`
	AreaID        string          `json:"area_id"`
	ChannelID     string          `json:"channel_id"`
	UserID        string          `json:"user_id"`
	Nickname      string          `json:"nickname,omitempty"`
	Avatar        string          `json:"avatar,omitempty"`
	Msg           string          `json:"msg"`
	SendTimeMS    int64           `json:"send_time_ms"`
	IsRevoke      bool            `json:"is_revoke"`
	IsSticker     bool            `json:"is_sticker,omitempty"`
	ReplyID       string          `json:"reply_id,omitempty"`
	ReplyNickname string          `json:"reply_nickname,omitempty"`
	ReplyMsg      string          `json:"reply_msg,omitempty"`
	Images        []oopzChatImage `json:"imgs,omitempty"`
	FileURL       string          `json:"file_url,omitempty"`
	FileName      string          `json:"file_name,omitempty"`
	FileSize      int64           `json:"file_size,omitempty"`
}

type oopzChatMessagesResult struct {
	AreaID    string            `json:"area_id"`
	ChannelID string            `json:"channel_id"`
	Messages  []oopzChatMessage `json:"messages"`
}

type oopzSendChatResult struct {
	MessageID   string `json:"msg_id"`
	TimestampMS int64  `json:"timestamp_ms"`
}

type oopzChannelMember struct {
	UserID        string `json:"user_id"`
	CommonID      string `json:"common_id,omitempty"`
	Nickname      string `json:"nickname"`
	Avatar        string `json:"avatar,omitempty"`
	MicMuted      bool   `json:"mic_muted"`
	SpeakerMuted  bool   `json:"speaker_muted"`
	ScreenSharing bool   `json:"screen_sharing"`
	Stealth       bool   `json:"stealth"`
}

type oopzChannel struct {
	ChannelID   string              `json:"channel_id"`
	Name        string              `json:"name"`
	Type        string              `json:"type"`
	GroupID     string              `json:"group_id,omitempty"`
	HasPassword bool                `json:"has_password"`
	Count       int                 `json:"count"`
	Members     []oopzChannelMember `json:"members"`
}

type oopzEnterVoiceResult struct {
	AreaID        string `json:"area_id"`
	ChannelID     string `json:"channel_id"`
	RoomID        string `json:"room_id"`
	Provider      string `json:"provider"`
	Supplier      string `json:"supplier"`
	AppID         string `json:"app_id"`
	Token         string `json:"token"`
	UserID        string `json:"user_id"`
	JoinUserID    string `json:"join_user_id,omitempty"`
	PID           string `json:"pid"`
	ExpireSeconds int64  `json:"expire_seconds"`
	ExpireAt      int64  `json:"expire_at"`
	ChannelExited bool   `json:"channel_exited"`
}

type oopzScreenShareSignResult struct {
	Sign            string `json:"sign"`
	SignPID         string `json:"sign_pid"`
	SignBoundUID    string `json:"sign_bound_uid,omitempty"`
	SignPIDBoundUID string `json:"sign_pid_bound_uid,omitempty"`
	RoomID          string `json:"room_id"`
}

func oopzGenerateUUIDv4() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func oopzMD5Hex(s string) string {
	sum := md5.Sum([]byte(s))
	return hex.EncodeToString(sum[:])
}

func oopzTokenSuffix(token string, n int) string {
	if token == "" || n <= 0 {
		return ""
	}
	if len(token) >= n {
		return token[len(token)-n:]
	}
	return token
}

func parseOopzCheckMethod(header string) (int, bool) {
	s := strings.TrimSpace(header)
	if s == "" {
		return 0, false
	}
	parseRange := func(sub string) (int, bool) {
		if sub == "" {
			return 0, false
		}
		v, err := strconv.Atoi(sub)
		if err != nil || v < 0 || v > 4 {
			return 0, false
		}
		return v, true
	}
	if len(s) >= 7 {
		if m, ok := parseRange(s[1:4]); ok {
			return m, true
		}
	}
	return parseRange(s)
}

func oopzLoadSignKey() (*rsa.PrivateKey, error) {
	oopzSignKeyOnce.Do(func() {
		der, err := base64.StdEncoding.DecodeString(oopzSignV0Pkcs8Base64)
		if err != nil {
			oopzSignKeyErr = err
			return
		}
		key, err := x509.ParsePKCS8PrivateKey(der)
		if err != nil {
			oopzSignKeyErr = err
			return
		}
		rsaKey, ok := key.(*rsa.PrivateKey)
		if !ok {
			oopzSignKeyErr = errors.New("oopz sign_v0 key is not RSA")
			return
		}
		oopzSignKey = rsaKey
	})
	return oopzSignKey, oopzSignKeyErr
}

func oopzSignV0(path, body, timeStr string) (string, error) {
	key, err := oopzLoadSignKey()
	if err != nil {
		return "", err
	}
	msg := oopzMD5Hex(path+body) + timeStr
	digest := sha256.Sum256([]byte(msg))
	sig, err := rsa.SignPKCS1v15(rand.Reader, key, crypto.SHA256, digest[:])
	if err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(sig), nil
}

func oopzSignRequest(method int, path, body, reqID, signature, appVer, timeStr, uid string) (string, error) {
	switch method {
	case 1:
		return oopzMD5Hex(body + path + reqID + "20230808" + oopzTokenSuffix(signature, 8) + uid + timeStr), nil
	case 2:
		inner := oopzMD5Hex(reqID + path + "81504229")
		return oopzMD5Hex(body + inner + oopzTokenSuffix(signature, 8) + appVer + uid + timeStr), nil
	case 3:
		suf := oopzTokenSuffix(signature, 8)
		return oopzMD5Hex("fkaty" + suf + "fkaty" + body + reqID + path + uid + timeStr), nil
	case 4:
		inner := oopzMD5Hex(reqID + path + timeStr)
		suf := oopzTokenSuffix(signature, 28)
		return oopzMD5Hex("20200670" + suf + appVer + body + "20200670" + uid + inner), nil
	default:
		return oopzSignV0(path, body, timeStr)
	}
}

func decodeBase64Flexible(input string) ([]byte, error) {
	var b strings.Builder
	b.Grow(len(input) + 4)
	for i := 0; i < len(input); i++ {
		c := input[i]
		switch c {
		case ' ', '\t', '\r', '\n':
			continue
		case '-':
			b.WriteByte('+')
		case '_':
			b.WriteByte('/')
		default:
			b.WriteByte(c)
		}
	}
	s := b.String()
	for len(s)%4 != 0 {
		s += "="
	}
	return base64.StdEncoding.DecodeString(s)
}

func encryptOopzPassword(password string) (string, error) {
	if password == "" {
		return "", errors.New("密码不能为空")
	}
	if len(password) > maxOopzPasswordBytes {
		return "", errors.New("密码长度超过安全加密上限")
	}
	oopzPwdKeyOnce.Do(func() {
		modBytes, err := decodeBase64Flexible(oopzPasswordRsaModulusB64Url)
		if err != nil || len(modBytes) != 256 {
			oopzPwdKeyErr = errors.New("Oopz 密码加密公钥无效")
			return
		}
		n := new(big.Int).SetBytes(modBytes)
		oopzPwdKey = &rsa.PublicKey{N: n, E: 65537}
	})
	if oopzPwdKeyErr != nil {
		return "", oopzPwdKeyErr
	}
	cipherBytes, err := rsa.EncryptOAEP(sha256.New(), rand.Reader, oopzPwdKey, []byte(password), nil)
	if err != nil {
		return "", errors.New("加密 Oopz 密码失败")
	}
	return base64.StdEncoding.EncodeToString(cipherBytes), nil
}

func decryptOopzSettingsAes(encodedB64 string) ([]byte, error) {
	if encodedB64 == "" || len(encodedB64) > (2<<20) {
		return nil, errors.New("Oopz 配置密文无效")
	}
	cipherBytes, err := decodeBase64Flexible(encodedB64)
	if err != nil || len(cipherBytes) == 0 || len(cipherBytes)%aes.BlockSize != 0 {
		return nil, errors.New("Oopz 配置密文长度无效")
	}
	key, err1 := decodeBase64Flexible(oopzSettingsAesKeyB64)
	iv, err2 := decodeBase64Flexible(oopzSettingsAesIvB64)
	if err1 != nil || len(key) != 32 || err2 != nil || len(iv) != aes.BlockSize {
		return nil, errors.New("Oopz 配置解密密钥无效")
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	plain := make([]byte, len(cipherBytes))
	cipher.NewCBCDecrypter(block, iv).CryptBlocks(plain, cipherBytes)
	pad := int(plain[len(plain)-1])
	if pad <= 0 || pad > aes.BlockSize || pad > len(plain) {
		return nil, errors.New("Oopz 配置解密填充无效")
	}
	for i := len(plain) - pad; i < len(plain); i++ {
		if int(plain[i]) != pad {
			return nil, errors.New("Oopz 配置解密填充校验失败")
		}
	}
	return plain[:len(plain)-pad], nil
}

func oopzMarshalCompact(v any) string {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return "{}"
	}
	return strings.TrimSuffix(buf.String(), "\n")
}

func oopzFindCI(obj map[string]any, key string) (any, bool) {
	if obj == nil {
		return nil, false
	}
	if v, ok := obj[key]; ok {
		return v, true
	}
	for k, v := range obj {
		if strings.EqualFold(k, key) {
			return v, true
		}
	}
	return nil, false
}

func oopzScalarString(v any) string {
	switch x := v.(type) {
	case nil:
		return ""
	case string:
		return strings.TrimSpace(x)
	case json.Number:
		return strings.TrimSpace(x.String())
	case float64:
		if x == float64(int64(x)) {
			return strconv.FormatInt(int64(x), 10)
		}
		return strconv.FormatFloat(x, 'f', -1, 64)
	case int64:
		return strconv.FormatInt(x, 10)
	case int:
		return strconv.Itoa(x)
	case bool:
		if x {
			return "true"
		}
		return "false"
	default:
		return ""
	}
}

func oopzFirstString(obj map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := oopzFindCI(obj, k); ok {
			if s := oopzScalarString(v); s != "" {
				return s
			}
		}
	}
	return ""
}

func oopzTryFirstInt64(obj map[string]any, keys ...string) (int64, bool) {
	for _, k := range keys {
		v, ok := oopzFindCI(obj, k)
		if !ok || v == nil {
			continue
		}
		switch x := v.(type) {
		case json.Number:
			if n, err := x.Int64(); err == nil {
				return n, true
			}
			if f, err := x.Float64(); err == nil {
				return int64(f), true
			}
		case float64:
			return int64(x), true
		case int64:
			return x, true
		case int:
			return int64(x), true
		case string:
			if n, err := strconv.ParseInt(strings.TrimSpace(x), 10, 64); err == nil {
				return n, true
			}
		}
	}
	return 0, false
}

func oopzFirstInt64(obj map[string]any, fallback int64, keys ...string) int64 {
	if v, ok := oopzTryFirstInt64(obj, keys...); ok {
		return v
	}
	return fallback
}

func oopzFirstBool(obj map[string]any, fallback bool, keys ...string) bool {
	for _, k := range keys {
		v, ok := oopzFindCI(obj, k)
		if !ok || v == nil {
			continue
		}
		switch x := v.(type) {
		case bool:
			return x
		case json.Number:
			if n, err := x.Int64(); err == nil {
				return n != 0
			}
		case float64:
			return x != 0
		case int64:
			return x != 0
		case int:
			return x != 0
		case string:
			low := strings.ToLower(strings.TrimSpace(x))
			switch low {
			case "true", "1", "yes", "on", "open":
				return true
			case "false", "0", "no", "off", "close":
				return false
			}
		}
	}
	return fallback
}

func oopzFirstMap(obj map[string]any, keys ...string) map[string]any {
	for _, k := range keys {
		if v, ok := oopzFindCI(obj, k); ok {
			if m, ok := v.(map[string]any); ok {
				return m
			}
		}
	}
	return nil
}

func oopzFirstSlice(obj map[string]any, keys ...string) []any {
	for _, k := range keys {
		if v, ok := oopzFindCI(obj, k); ok {
			if arr, ok := v.([]any); ok {
				return arr
			}
		}
	}
	return nil
}

func oopzSanitizeURL(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" || len(raw) > 4096 {
		return ""
	}
	if strings.HasPrefix(raw, "//") {
		raw = "https:" + raw
	}
	if u, err := url.Parse(raw); err == nil && u.Hostname() != "" && u.User == nil && (u.Scheme == "https" || u.Scheme == "http") {
		u.Scheme = "https"
		return u.String()
	}
	return ""
}

func oopzAvatarURL(obj map[string]any, nested map[string]any) string {
	for _, src := range []map[string]any{obj, nested} {
		if src == nil {
			continue
		}
		raw := oopzFirstString(src, "avatar", "avatarUrl", "headImg", "icon", "cover", "img")
		if cleaned := oopzSanitizeURL(raw); cleaned != "" {
			return cleaned
		}
	}
	return ""
}

func oopzBannerURL(obj map[string]any, nested map[string]any) string {
	for _, src := range []map[string]any{obj, nested} {
		if src == nil {
			continue
		}
		raw := oopzFirstString(src, "banner", "background", "bg", "bgImg", "bg_img", "cover", "bannerUrl", "backgroundUrl", "backImg")
		if cleaned := oopzSanitizeURL(raw); cleaned != "" {
			return cleaned
		}
	}
	return ""
}

func oopzIsSuccessCode(code string) bool {
	c := strings.ToLower(strings.TrimSpace(code))
	return c == "" || c == "0" || c == "200" || c == "ok" || c == "success"
}

func oopzNormalizeProvider(supplier string) string {
	upper := strings.ToUpper(strings.TrimSpace(supplier))
	if strings.HasPrefix(upper, "AG") {
		return "agora"
	}
	if strings.HasPrefix(upper, "TRTC") {
		return "trtc"
	}
	return strings.ToLower(upper)
}

func requestOopzAPI(ctx context.Context, method, pathAndQuery, body string, auth *oopzAuth, fallbackDeviceID string) (any, int, string, error) {
	normPath := pathAndQuery
	if normPath == "" {
		normPath = "/"
	} else if normPath[0] != '/' {
		normPath = "/" + normPath
	}
	base := strings.TrimRight(strings.TrimSpace(oopzGatewayBase), "/")
	if base == "" {
		base = defaultOopzGatewayBase
	}
	fullURL := base + normPath

	devID := fallbackDeviceID
	uid := ""
	sig := ""
	if auth != nil {
		uid = strings.TrimSpace(auth.UID)
		sig = strings.TrimSpace(auth.Signature)
		if strings.TrimSpace(auth.DeviceID) != "" {
			devID = strings.TrimSpace(auth.DeviceID)
		}
	}
	if devID == "" {
		devID = oopzGenerateUUIDv4()
	}

	signMethod := int(oopzSignMethod.Load())
	if signMethod < 0 || signMethod > 4 {
		signMethod = 0
	}

	var lastStatus int
	var lastCode string
	for attempt := 0; attempt < 2; attempt++ {
		reqID := oopzGenerateUUIDv4()
		timeStr := strconv.FormatInt(time.Now().UnixMilli(), 10)
		sign, err := oopzSignRequest(signMethod, normPath, body, reqID, sig, defaultOopzAppVersion, timeStr, uid)
		if err != nil {
			return nil, 0, "", err
		}

		var bodyReader io.Reader
		if method != http.MethodGet && method != http.MethodHead && body != "" {
			bodyReader = strings.NewReader(body)
		}
		req, err := http.NewRequestWithContext(ctx, method, fullURL, bodyReader)
		if err != nil {
			return nil, 0, "", err
		}
		req.Header.Set("Oopz-Request-Id", reqID)
		req.Header.Set("Oopz-Time", timeStr)
		req.Header.Set("Oopz-App-Version-Number", defaultOopzAppVersion)
		req.Header.Set("Oopz-Device-Id", devID)
		req.Header.Set("Oopz-Web", defaultOopzWeb)
		req.Header.Set("Oopz-Platform", defaultOopzPlatform)
		req.Header.Set("Oopz-Channel", defaultOopzChannel)
		if uid != "" {
			req.Header.Set("Oopz-Person", uid)
		}
		if sig != "" {
			req.Header.Set("Oopz-Signature", sig)
		}
		req.Header.Set("Accept", "*/*")
		req.Header.Set("Content-Type", "application/json;charset=utf-8")
		req.Header.Set("Oopz-Sign", sign)
		req.Header.Set("User-Agent", defaultOopzUserAgent)

		resp, err := accountHTTP.Do(req)
		if err != nil {
			return nil, 0, "", errors.New("连接 Oopz 服务失败")
		}
		rawBytes, readErr := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
		_ = resp.Body.Close()
		lastStatus = resp.StatusCode
		if newMethod, ok := parseOopzCheckMethod(resp.Header.Get("oopz-check")); ok {
			oopzSignMethod.Store(int32(newMethod))
			if attempt == 0 && resp.StatusCode == 428 && newMethod != signMethod {
				signMethod = newMethod
				continue
			}
		}
		if readErr != nil {
			return nil, lastStatus, "", errors.New("读取 Oopz 响应失败")
		}

		var root any
		dec := json.NewDecoder(bytes.NewReader(rawBytes))
		dec.UseNumber()
		if err := dec.Decode(&root); err != nil {
			if resp.StatusCode != http.StatusOK {
				return nil, lastStatus, "", fmt.Errorf("Oopz HTTP %d", resp.StatusCode)
			}
			return nil, lastStatus, "", errors.New("解析 Oopz 响应失败")
		}

		obj, isObj := root.(map[string]any)
		if !isObj {
			if resp.StatusCode != http.StatusOK {
				return nil, lastStatus, "", fmt.Errorf("Oopz HTTP %d", resp.StatusCode)
			}
			return root, lastStatus, "", nil
		}

		msg := oopzFirstString(obj, "message", "msg")
		code := oopzFirstString(obj, "code")
		lastCode = code
		if resp.StatusCode != http.StatusOK {
			if msg != "" {
				return nil, lastStatus, code, fmt.Errorf("Oopz HTTP %d: %s", resp.StatusCode, msg)
			}
			return nil, lastStatus, code, fmt.Errorf("Oopz HTTP %d", resp.StatusCode)
		}

		errFlag := false
		errStr := ""
		if ev, ok := obj["error"]; ok && ev != nil {
			switch x := ev.(type) {
			case bool:
				errFlag = x
			case string:
				errStr = strings.TrimSpace(x)
				low := strings.ToLower(errStr)
				if low != "" && low != "false" && low != "0" && low != "ok" && low != "none" {
					errFlag = true
				}
			case json.Number:
				if n, err := x.Int64(); err == nil && n != 0 {
					errFlag = true
				}
			case float64:
				errFlag = x != 0
			}
		}

		statusFail := false
		if sv, ok := obj["status"]; ok && sv != nil {
			if b, ok := sv.(bool); ok {
				statusFail = !b
			} else {
				low := strings.ToLower(oopzScalarString(sv))
				statusFail = low == "false" || low == "0" || low == "error" || low == "fail" || low == "failed"
			}
		}

		if errFlag || !oopzIsSuccessCode(code) || statusFail {
			if msg != "" {
				return nil, lastStatus, code, errors.New(msg)
			}
			if errFlag && errStr != "" {
				return nil, lastStatus, code, errors.New(errStr)
			}
			if code != "" {
				return nil, lastStatus, code, fmt.Errorf("Oopz API error (code %s)", code)
			}
			return nil, lastStatus, code, errors.New("Oopz API error")
		}

		// Passive server-side oopz-signature header rotation (matching desktop oopz_api.cpp).
		if auth != nil && uid != "" && sig != "" {
			rotatedSig := strings.TrimSpace(resp.Header.Get("oopz-signature"))
			if rotatedSig != "" && rotatedSig != sig && hasSafeOopzSignatureChars(rotatedSig) {
				recordOopzSignatureRotation(ctx, uid, sig, rotatedSig)
			}
		}

		if data, exists := obj["data"]; exists {
			return data, lastStatus, code, nil
		}
		return obj, lastStatus, code, nil
	}
	return nil, lastStatus, lastCode, errors.New("Oopz 请求失败")
}

func fetchOopzSystemSetting(ctx context.Context, key string, auth *oopzAuth, deviceID string) string {
	path := "/general/v3/settings?oopzChannel=" + url.QueryEscape(defaultOopzChannel) +
		"&versionNo=" + url.QueryEscape(defaultOopzAppVersion)
	data, _, _, err := requestOopzAPI(ctx, http.MethodGet, path, "", auth, deviceID)
	if err != nil {
		return ""
	}
	obj, _ := data.(map[string]any)
	enc := oopzFirstString(obj, "systemSettings")
	if enc == "" {
		return ""
	}
	plain, err := decryptOopzSettingsAes(enc)
	if err != nil {
		return ""
	}
	var parsed map[string]any
	dec := json.NewDecoder(bytes.NewReader(plain))
	dec.UseNumber()
	if err := dec.Decode(&parsed); err != nil {
		return ""
	}
	return oopzFirstString(parsed, key)
}

func fetchOopzCaptchaAppID(ctx context.Context, deviceID string) string {
	appID := fetchOopzSystemSetting(ctx, "captchaAppid", nil, deviceID)
	if len(appID) == 0 || len(appID) > 32 {
		return defaultOopzCaptchaAppID
	}
	for i := 0; i < len(appID); i++ {
		if appID[i] < '0' || appID[i] > '9' {
			return defaultOopzCaptchaAppID
		}
	}
	return appID
}

func mapOopzLoginError(errCode, rawMsg, fallback string) string {
	switch strings.ToUpper(strings.TrimSpace(errCode)) {
	case "ERR.008.00001":
		return "手机号格式不正确"
	case "ERR.008.00002":
		return "请输入正确的验证码"
	case "ERR.008.00003":
		return "验证码已过期，请重新获取"
	case "ERR.008.00004":
		return "该手机号尚未注册"
	case "ERR.008.00005":
		return "账号或密码错误"
	case "ERR.008.00006":
		return "安全验证失败，请重试"
	case "ERR.008.00007":
		return "发送过于频繁，请稍后再试"
	}
	return safeUpstreamLoginMsg(rawMsg, fallback)
}

func validOopzCountryCode(cc string) bool {
	if len(cc) < 2 || len(cc) > 6 || cc[0] != '+' || cc[1] < '1' || cc[1] > '9' {
		return false
	}
	for i := 2; i < len(cc); i++ {
		if cc[i] < '0' || cc[i] > '9' {
			return false
		}
	}
	return true
}

func validOopzPhone(cc, ph string) bool {
	if len(ph) < 5 || len(ph) > 20 {
		return false
	}
	for i := 0; i < len(ph); i++ {
		if ph[i] < '0' || ph[i] > '9' {
			return false
		}
	}
	if cc == "+86" {
		return len(ph) == 11 && ph[0] == '1'
	}
	return true
}

func sendOopzSMS(ctx context.Context, countryCode, phone, ticket, randstr, deviceID string) (oopzSmsSendResult, error) {
	cc, okCC := normalizePhoneCode(countryCode)
	ph := strings.TrimSpace(phone)
	if !okCC || !validOopzCountryCode(cc) || !validOopzPhone(cc, ph) {
		return oopzSmsSendResult{}, errors.New("手机号格式无效")
	}
	tk := strings.TrimSpace(ticket)
	rs := strings.TrimSpace(randstr)
	if tk == "" && rs == "" {
		return oopzSmsSendResult{
			CaptchaRequired: true,
			AppID:           fetchOopzCaptchaAppID(ctx, deviceID),
		}, nil
	}
	if tk == "" || rs == "" || len(tk) > maxOopzCaptchaTicketBytes || len(rs) > maxOopzCaptchaRandBytes {
		return oopzSmsSendResult{}, errors.New("安全验证参数无效")
	}
	payload := map[string]any{
		"phone":        ph,
		"country_code": cc,
		"randStr":      rs,
		"ticket":       tk,
	}
	_, _, errCode, err := requestOopzAPI(ctx, http.MethodPost, "/client/v1/sms/v2/sendSmsCode", oopzMarshalCompact(payload), nil, deviceID)
	if err != nil {
		return oopzSmsSendResult{}, errors.New(mapOopzLoginError(errCode, err.Error(), "发送 Oopz 短信验证码失败"))
	}
	return oopzSmsSendResult{Sent: true, RemainTime: 60, Msg: "验证码已发送，请查收短信"}, nil
}

func buildOopzLoginPayload(cc, ph, loginType, code, devID string) string {
	cpus := strconv.Itoa(max(runtime.NumCPU(), 4))
	payload := map[string]any{
		"auto":            false,
		"code":            code,
		"loginType":       loginType,
		"phone":           ph,
		"country_code":    cc,
		"autoRegister":    false,
		"yunhaiToken":     "",
		"deviceId":        devID,
		"deviceRam":       "TBD",
		"deviceProcessor": cpus,
		"loggedIn":        devID,
		"osEdition":       "Windows 10",
		"osVersion":       "Windows 10",
		"resolution":      "TBD",
		"graphics":        "TBD",
		"clientVersion":   defaultOopzClientVersion,
	}
	return oopzMarshalCompact(payload)
}

func parseOopzLoginResult(ctx context.Context, data any, devID string) (oopzLoginResult, error) {
	obj, ok := data.(map[string]any)
	if !ok {
		return oopzLoginResult{}, errors.New("Oopz 登录响应格式无效")
	}
	if strings.EqualFold(oopzFirstString(obj, "status"), "DISABLED") {
		return oopzLoginResult{}, errors.New("该 Oopz 账号已被封禁或停用")
	}
	nested := oopzFirstMap(obj, "person", "user", "userInfo", "loginInfo")
	if nested != nil && strings.EqualFold(oopzFirstString(nested, "status"), "DISABLED") {
		return oopzLoginResult{}, errors.New("该 Oopz 账号已被封禁或停用")
	}

	uid := oopzFirstString(obj, "uid", "personId", "userId", "user_id")
	if uid == "" && nested != nil {
		uid = oopzFirstString(nested, "uid", "personId", "userId", "user_id", "id")
	}
	sig := oopzFirstString(obj, "signature", "token", "accessToken")
	if sig == "" && nested != nil {
		sig = oopzFirstString(nested, "signature", "token", "accessToken")
	}
	if uid == "" || sig == "" {
		return oopzLoginResult{}, errors.New("Oopz 登录响应缺少账号凭证")
	}
	nick := oopzFirstString(obj, "nickname", "nickName", "name", "personName")
	if nick == "" && nested != nil {
		nick = oopzFirstString(nested, "nickname", "nickName", "name", "personName")
	}
	avatar := oopzAvatarURL(obj, nested)
	commonID := oopzFirstString(obj, "userCommonId", "common_id", "commonId", "agoraUid")
	if commonID == "" && nested != nil {
		commonID = oopzFirstString(nested, "userCommonId", "common_id", "commonId", "agoraUid")
	}
	stealth := oopzFirstOptionalBool(obj, "stealth", "isStealth", "invisible")
	if stealth == nil && nested != nil {
		stealth = oopzFirstOptionalBool(nested, "stealth", "isStealth", "invisible")
	}
	nearExp := oopzFirstInt64(obj, 0, "signatureNearExpired", "signature_near_expired")
	if nearExp <= 0 && nested != nil {
		nearExp = oopzFirstInt64(nested, 0, "signatureNearExpired", "signature_near_expired")
	}
	if nearExp > 1000000000000 {
		nearExp /= 1000
	}

	res := oopzLoginResult{
		LoggedIn:             true,
		UID:                  uid,
		Signature:            sig,
		SignatureNearExpired: nearExp,
		Nickname:             nick,
		Avatar:               avatar,
		CommonID:             commonID,
		Stealth:              stealth,
		DeviceID:             devID,
	}
	if res.Nickname == "" || res.Avatar == "" || res.CommonID == "" {
		pctx, cancel := context.WithTimeout(ctx, 5*time.Second)
		profs, err := fetchOopzPersonInfos(pctx, oopzAuth{UID: uid, Signature: sig, DeviceID: devID}, []string{uid})
		cancel()
		if err == nil {
			if p, ok := profs[uid]; ok {
				if res.Nickname == "" {
					res.Nickname = p.Nickname
				}
				if res.Avatar == "" {
					res.Avatar = p.Avatar
				}
				if res.CommonID == "" {
					res.CommonID = p.CommonID
				}
			}
		}
	}
	return res, nil
}

func loginOopzSMS(ctx context.Context, countryCode, phone, smsCode, deviceID string) (oopzLoginResult, error) {
	cc, okCC := normalizePhoneCode(countryCode)
	ph := strings.TrimSpace(phone)
	code := strings.TrimSpace(smsCode)
	if !okCC || !validOopzCountryCode(cc) || !validOopzPhone(cc, ph) {
		return oopzLoginResult{}, errors.New("手机号格式无效")
	}
	if len(code) < 4 || len(code) > 12 {
		return oopzLoginResult{}, errors.New("验证码格式无效")
	}
	devID := strings.TrimSpace(deviceID)
	if devID == "" {
		devID = oopzGenerateUUIDv4()
	}
	data, _, errCode, err := requestOopzAPI(ctx, http.MethodPost, "/client/v1/login/v2/login", buildOopzLoginPayload(cc, ph, "SMSCODE", code, devID), nil, devID)
	if err != nil {
		return oopzLoginResult{}, errors.New(mapOopzLoginError(errCode, err.Error(), "Oopz 短信登录失败"))
	}
	return parseOopzLoginResult(ctx, data, devID)
}

func loginOopzPassword(ctx context.Context, countryCode, phone, password, deviceID string) (oopzLoginResult, error) {
	cc, okCC := normalizePhoneCode(countryCode)
	ph := strings.TrimSpace(phone)
	if !okCC || !validOopzCountryCode(cc) || !validOopzPhone(cc, ph) {
		return oopzLoginResult{}, errors.New("手机号格式无效")
	}
	encPwd, err := encryptOopzPassword(password)
	if err != nil {
		return oopzLoginResult{}, err
	}
	devID := strings.TrimSpace(deviceID)
	if devID == "" {
		devID = oopzGenerateUUIDv4()
	}
	data, _, errCode, err := requestOopzAPI(ctx, http.MethodPost, "/client/v1/login/v2/login", buildOopzLoginPayload(cc, ph, "PASSWORD", encPwd, devID), nil, devID)
	if err != nil {
		return oopzLoginResult{}, errors.New(mapOopzLoginError(errCode, err.Error(), "Oopz 密码登录失败"))
	}
	return parseOopzLoginResult(ctx, data, devID)
}

func autoLoginOopz(ctx context.Context, auth oopzAuth) (oopzLoginResult, error) {
	uid := strings.TrimSpace(auth.UID)
	sig := strings.TrimSpace(auth.Signature)
	if uid == "" || sig == "" {
		return oopzLoginResult{}, errors.New("Oopz 凭证缺少 uid 或 signature")
	}
	devID := strings.TrimSpace(auth.DeviceID)
	if devID == "" {
		devID = oopzGenerateUUIDv4()
	}
	payload := map[string]any{
		"auto":            true,
		"loginType":       "SIGNATURE",
		"deviceId":        devID,
		"deviceRam":       "TBD",
		"deviceProcessor": strconv.Itoa(max(runtime.NumCPU(), 4)),
		"loggedIn":        devID,
		"osEdition":       "Windows 10",
		"osVersion":       "Windows 10",
		"resolution":      "TBD",
		"graphics":        "TBD",
		"clientVersion":   defaultOopzClientVersion,
	}
	// Suppress passive header rotation during autoLogin so the caller commits atomically.
	noRotCtx := withOopzRotationDisabled(ctx)
	cleanAuth := oopzAuth{UID: uid, Signature: sig, DeviceID: devID}
	data, _, errCode, err := requestOopzAPI(noRotCtx, http.MethodPost, "/client/v1/login/v1/autoLogin", oopzMarshalCompact(payload), &cleanAuth, devID)
	if err != nil {
		return oopzLoginResult{}, errors.New(mapOopzLoginError(errCode, err.Error(), "Oopz 凭据续期失败"))
	}
	parsed, err := parseOopzLoginResult(noRotCtx, data, devID)
	if err != nil {
		return oopzLoginResult{}, err
	}
	if parsed.UID != uid {
		return oopzLoginResult{}, errors.New("Oopz 续期返回的账号 uid 不匹配")
	}
	if !hasSafeOopzSignatureChars(parsed.Signature) {
		return oopzLoginResult{}, errors.New("Oopz 续期返回的 signature 格式无效")
	}
	return parsed, nil
}

func createOopzQR(ctx context.Context, deviceID string) (oopzQrCreateResult, error) {
	devID := strings.TrimSpace(deviceID)
	if devID == "" {
		devID = oopzGenerateUUIDv4()
	}
	payload := map[string]any{
		"deviceRam":       "TBD",
		"deviceProcessor": strconv.Itoa(max(runtime.NumCPU(), 4)),
		"osVersion":       "Windows 10",
		"graphics":        "TBD",
		"clientVersion":   defaultOopzClientVersion,
		"loggedIn":        devID,
	}
	data, _, _, err := requestOopzAPI(ctx, http.MethodPost, "/uni/login/v1/qr/create", oopzMarshalCompact(payload), nil, devID)
	if err != nil {
		return oopzQrCreateResult{}, err
	}
	obj, _ := data.(map[string]any)
	code := oopzFirstString(obj, "code", "qrCode", "qr_code", "key", "token")
	if code == "" {
		return oopzQrCreateResult{}, errors.New("Oopz 二维码响应缺少 code")
	}
	content := oopzFirstString(obj, "qr_content", "qrContent", "content", "url", "qrUrl", "qr_url")
	if content == "" {
		content = code
	}
	exp := oopzFirstInt64(obj, 0, "expire_at", "expireAt", "expireTime", "expire_time")
	if exp > 1000000000000 {
		exp /= 1000
	}
	if exp <= 0 {
		ttl := oopzFirstInt64(obj, 180, "expire", "expireSeconds", "expire_seconds", "ttl")
		if ttl > 1000000000 {
			if ttl > 1000000000000 {
				exp = ttl / 1000
			} else {
				exp = ttl
			}
		} else {
			if ttl <= 0 {
				ttl = 180
			}
			exp = time.Now().Unix() + ttl
		}
	}
	return oopzQrCreateResult{Code: code, QRContent: content, ExpireAt: exp}, nil
}

func pollOopzQR(ctx context.Context, code, deviceID string) (oopzQrStatusResult, error) {
	code = strings.TrimSpace(code)
	if code == "" {
		return oopzQrStatusResult{}, errors.New("缺少二维码 code")
	}
	path := "/uni/login/v1/qr/status?code=" + url.QueryEscape(code)
	data, _, _, err := requestOopzAPI(ctx, http.MethodGet, path, "", nil, deviceID)
	if err != nil {
		return oopzQrStatusResult{}, err
	}
	obj, _ := data.(map[string]any)
	nested := oopzFirstMap(obj, "person", "user", "userInfo", "loginInfo")
	rawStatus := strings.ToUpper(oopzFirstString(obj, "status", "state", "qrStatus"))

	out := oopzQrStatusResult{
		Status:  "WAITING",
		Message: oopzFirstString(obj, "message", "msg"),
	}
	out.UID = oopzFirstString(obj, "uid", "person", "personId", "userId", "user_id", "id")
	if out.UID == "" && nested != nil {
		out.UID = oopzFirstString(nested, "uid", "person", "personId", "userId", "user_id", "id")
	}
	out.Signature = oopzFirstString(obj, "signature", "token", "accessToken", "sign")
	if out.Signature == "" && nested != nil {
		out.Signature = oopzFirstString(nested, "signature", "token", "accessToken", "sign")
	}
	out.Nickname = oopzFirstString(obj, "nickname", "nickName", "name", "personName")
	if out.Nickname == "" && nested != nil {
		out.Nickname = oopzFirstString(nested, "nickname", "nickName", "name", "personName")
	}
	out.Avatar = oopzAvatarURL(obj, nested)
	out.CommonID = oopzFirstString(obj, "userCommonId", "common_id", "commonId", "agoraUid")
	if out.CommonID == "" && nested != nil {
		out.CommonID = oopzFirstString(nested, "userCommonId", "common_id", "commonId", "agoraUid")
	}
	out.Stealth = oopzFirstBool(obj, false, "stealth", "isStealth", "invisible")
	if !out.Stealth && nested != nil {
		out.Stealth = oopzFirstBool(nested, false, "stealth", "isStealth", "invisible")
	}
	nearExp := oopzFirstInt64(obj, 0, "signatureNearExpired", "signature_near_expired")
	if nearExp <= 0 && nested != nil {
		nearExp = oopzFirstInt64(nested, 0, "signatureNearExpired", "signature_near_expired")
	}
	if nearExp > 1000000000000 {
		nearExp /= 1000
	}
	if nearExp > 0 {
		out.SignatureNearExpired = nearExp
	}

	if rawStatus == "CONFIRMED" || rawStatus == "SUCCESS" || rawStatus == "DONE" || rawStatus == "LOGIN" || (out.UID != "" && out.Signature != "") {
		out.Status = "CONFIRMED"
		out.Confirmed = true
		if out.UID != "" && out.Signature != "" && (out.Nickname == "" || out.Avatar == "" || out.CommonID == "") {
			pctx, cancel := context.WithTimeout(ctx, 5*time.Second)
			profs, err := fetchOopzPersonInfos(pctx, oopzAuth{UID: out.UID, Signature: out.Signature, DeviceID: deviceID}, []string{out.UID})
			cancel()
			if err == nil {
				if p, ok := profs[out.UID]; ok {
					if out.Nickname == "" {
						out.Nickname = p.Nickname
					}
					if out.Avatar == "" {
						out.Avatar = p.Avatar
					}
					if out.CommonID == "" {
						out.CommonID = p.CommonID
					}
				}
			}
		}
	} else if rawStatus == "EXPIRED" || rawStatus == "TIMEOUT" {
		out.Status = "EXPIRED"
		out.Expired = true
	} else if rawStatus == "CANCELLED" || rawStatus == "CANCELED" {
		out.Status = "CANCELLED"
		out.Cancelled = true
	} else if rawStatus != "" {
		out.Status = rawStatus
	}
	return out, nil
}

func cancelOopzQR(ctx context.Context, code, deviceID string) error {
	code = strings.TrimSpace(code)
	if code == "" {
		return nil
	}
	_, _, _, err := requestOopzAPI(ctx, http.MethodPost, "/uni/login/v1/qr/cancel", oopzMarshalCompact(map[string]any{"code": code}), nil, deviceID)
	return err
}

func setOopzStealth(ctx context.Context, auth oopzAuth, stealth bool) error {
	body := oopzMarshalCompact(map[string]any{"stealth": stealth})
	_, status, _, err := requestOopzAPI(ctx, http.MethodPost, "/client/v1/person/v1/stealth", body, &auth, auth.DeviceID)
	if err == nil {
		return nil
	}
	if status == 404 || status == 405 {
		_, _, _, err2 := requestOopzAPI(ctx, http.MethodPost, "/person/v1/stealth", body, &auth, auth.DeviceID)
		return err2
	}
	return err
}

func fetchOopzPersonInfos(ctx context.Context, auth oopzAuth, uids []string) (map[string]oopzPersonProfile, error) {
	merged := make(map[string]oopzPersonProfile)
	clean := make([]string, 0, len(uids))
	seen := make(map[string]bool)
	for _, u := range uids {
		u = strings.TrimSpace(u)
		if u != "" && !seen[u] {
			seen[u] = true
			clean = append(clean, u)
		}
	}
	if len(clean) == 0 {
		return merged, nil
	}
	const batchSize = 100
	for start := 0; start < len(clean) && start < 300; start += batchSize {
		end := min(len(clean), start+batchSize)
		body := oopzMarshalCompact(map[string]any{"persons": clean[start:end]})
		data, status, _, err := requestOopzAPI(ctx, http.MethodPost, "/client/v1/person/v1/personInfos", body, &auth, auth.DeviceID)
		if err != nil && (status == 404 || status == 405) {
			data, _, _, err = requestOopzAPI(ctx, http.MethodPost, "/person/v1/personInfos", body, &auth, auth.DeviceID)
		}
		if err != nil {
			if len(merged) == 0 {
				return nil, err
			}
			break
		}
		var arr []any
		if a, ok := data.([]any); ok {
			arr = a
		} else if obj, ok := data.(map[string]any); ok {
			arr = oopzFirstSlice(obj, "persons", "list", "items", "users", "records", "data")
		}
		for _, item := range arr {
			m, _ := item.(map[string]any)
			if m == nil {
				continue
			}
			uid := oopzFirstString(m, "uid", "user_id", "userId", "personId", "id")
			if uid == "" {
				continue
			}
			merged[uid] = oopzPersonProfile{
				UID:      uid,
				CommonID: oopzFirstString(m, "userCommonId", "common_id", "commonId", "agoraUid"),
				Nickname: oopzFirstString(m, "name", "nickname", "nickName", "personName", "displayName"),
				Avatar:   oopzAvatarURL(m, nil),
			}
		}
	}
	return merged, nil
}

func parseOopzAreaObj(obj map[string]any, fallbackGroupID, fallbackGroupName string) oopzArea {
	if obj == nil {
		return oopzArea{}
	}
	src := obj
	if inner := oopzFirstMap(obj, "area"); inner != nil {
		src = inner
	}
	id := oopzFirstString(src, "area_id", "areaId", "id", "area")
	if id == "" && src != nil {
		id = oopzFirstString(obj, "area_id", "areaId", "id", "area")
	}
	name := oopzFirstString(src, "name", "areaName", "area_name", "title")
	if name == "" && id != "" {
		name = "Oopz 域 " + id
	}
	gid := oopzFirstString(obj, "group_id", "groupId", "folderId")
	if gid == "" {
		gid = oopzFirstString(src, "group_id", "groupId", "folderId")
	}
	if gid == "" {
		gid = fallbackGroupID
	}
	gname := oopzFirstString(obj, "group_name", "groupName", "folderName")
	if gname == "" {
		gname = oopzFirstString(src, "group_name", "groupName", "folderName")
	}
	if gname == "" {
		gname = fallbackGroupName
	}
	avatar := oopzAvatarURL(src, obj)
	banner := oopzBannerURL(src, obj)
	if avatar == "" && banner != "" {
		avatar = banner
	}
	return oopzArea{
		AreaID:    id,
		Code:      oopzFirstString(src, "code", "areaCode", "area_code", "inviteCode"),
		Name:      name,
		Avatar:    avatar,
		Banner:    banner,
		Owner:     oopzFirstString(src, "owner", "ownerId", "owner_id", "creator"),
		GroupID:   gid,
		GroupName: gname,
	}
}

func fetchOopzAreas(ctx context.Context, auth oopzAuth) ([]oopzArea, error) {
	data, _, _, err := requestOopzAPI(ctx, http.MethodGet, "/trs/subscribe/v1/list", "", &auth, auth.DeviceID)
	if err != nil {
		return nil, err
	}
	areas := make([]oopzArea, 0)
	seen := make(map[string]bool)
	push := func(a oopzArea) {
		if a.AreaID == "" || seen[a.AreaID] {
			return
		}
		seen[a.AreaID] = true
		areas = append(areas, a)
	}
	var parseList func(arr []any, gid, gname string)
	parseList = func(arr []any, gid, gname string) {
		for _, item := range arr {
			m, _ := item.(map[string]any)
			if m == nil {
				continue
			}
			nested := oopzFirstSlice(m, "areas", "list", "children")
			if len(nested) > 0 && oopzFirstString(m, "areaId", "area_id", "area") == "" {
				subGID := oopzFirstString(m, "groupId", "group_id", "id")
				subGName := oopzFirstString(m, "groupName", "group_name", "name")
				parseList(nested, subGID, subGName)
				continue
			}
			if strings.EqualFold(oopzFirstString(m, "itemType", "item_type"), "TALKROOM") {
				continue
			}
			push(parseOopzAreaObj(m, gid, gname))
		}
	}
	if arr, ok := data.([]any); ok {
		parseList(arr, "", "")
		return areas, nil
	}
	if obj, ok := data.(map[string]any); ok {
		for _, k := range []string{"areas", "list", "subList", "subscribes", "items", "records", "data", "groups", "folders"} {
			if arr := oopzFirstSlice(obj, k); len(arr) > 0 {
				parseList(arr, "", "")
			}
		}
	}
	return areas, nil
}

func findOopzArea(ctx context.Context, auth oopzAuth, code string, isInvite bool) (oopzArea, error) {
	code = strings.TrimSpace(code)
	if code == "" {
		return oopzArea{}, errors.New("请输入 Oopz 域号或邀请码")
	}
	flag := "false"
	if isInvite {
		flag = "true"
	}
	path := "/client/v1/area/v1/find?code=" + url.QueryEscape(code) + "&isInviteCode=" + flag
	data, _, _, err := requestOopzAPI(ctx, http.MethodGet, path, "", &auth, auth.DeviceID)
	if err != nil {
		return oopzArea{}, err
	}
	obj, _ := data.(map[string]any)
	area := parseOopzAreaObj(obj, "", "")
	if area.AreaID == "" {
		return oopzArea{}, errors.New("未找到对应的 Oopz 域")
	}
	return area, nil
}

func parseOopzMemberObj(raw map[string]any) oopzChannelMember {
	if raw == nil {
		return oopzChannelMember{}
	}
	nested := oopzFirstMap(raw, "person", "user", "member")
	uid := oopzFirstString(raw, "user_id", "userId", "uid", "personId", "person", "pid", "id")
	if uid == "" && nested != nil {
		uid = oopzFirstString(nested, "user_id", "userId", "uid", "personId", "pid", "id")
	}
	cid := oopzFirstString(raw, "userCommonId", "common_id", "commonId", "agoraUid")
	if cid == "" && nested != nil {
		cid = oopzFirstString(nested, "userCommonId", "common_id", "commonId", "agoraUid")
	}
	nick := oopzFirstString(raw, "nickname", "nickName", "name", "personName", "displayName")
	if nick == "" && nested != nil {
		nick = oopzFirstString(nested, "nickname", "nickName", "name", "personName", "displayName")
	}
	micMuted := oopzFirstBool(raw, false, "mic_muted", "micMuted", "muteMic", "microphoneClosed", "closeMic", "isMute", "muted", "audioMute")
	if !micMuted {
		if v, ok := oopzFindCI(raw, "mic"); ok {
			if b, ok := v.(bool); ok && !b {
				micMuted = true
			}
		}
	}
	spkMuted := oopzFirstBool(raw, false, "speaker_muted", "speakerMuted", "muteSpeaker", "headphoneClosed", "closeSpeaker", "isDeaf", "deaf")
	if !spkMuted {
		if v, ok := oopzFindCI(raw, "speaker"); ok {
			if b, ok := v.(bool); ok && !b {
				spkMuted = true
			}
		}
	}
	sharing := oopzFirstBool(raw, false, "screen_sharing", "screenSharing", "isScreenSharing", "sharingScreen", "shareScreen")
	if !sharing {
		ss := strings.ToUpper(oopzFirstString(raw, "screenSharingState", "screenShareState", "screenState"))
		if ss == "OPEN" || ss == "SHARING" || ss == "ON" {
			sharing = true
		}
	}
	stealth := oopzFirstBool(raw, false, "stealth", "isStealth", "invisible")
	if !stealth && nested != nil {
		stealth = oopzFirstBool(nested, false, "stealth", "isStealth", "invisible")
	}
	return oopzChannelMember{
		UserID:        uid,
		CommonID:      cid,
		Nickname:      nick,
		Avatar:        oopzAvatarURL(raw, nested),
		MicMuted:      micMuted,
		SpeakerMuted:  spkMuted,
		ScreenSharing: sharing,
		Stealth:       stealth,
	}
}

func oopzNormalizeChannelType(raw map[string]any) string {
	for _, k := range []string{"type", "channelType"} {
		v, ok := oopzFindCI(raw, k)
		if !ok || v == nil {
			continue
		}
		s := strings.ToUpper(oopzScalarString(v))
		switch s {
		case "0", "2", "AUDIO", "VOICE":
			return "VOICE"
		case "1", "TEXT", "CHAT", "GIM", "NOTICE", "ANNOUNCEMENT":
			return "TEXT"
		default:
			if s != "" {
				return s
			}
		}
	}
	return "VOICE"
}

func parseOopzChannelObj(raw map[string]any, fallbackGroupID string) oopzChannel {
	if raw == nil {
		return oopzChannel{}
	}
	cid := oopzFirstString(raw, "channel_id", "channelId", "channel", "id")
	name := oopzFirstString(raw, "name", "channelName", "channel_name", "title")
	if name == "" && cid != "" {
		name = "频道 " + cid
	}
	gid := oopzFirstString(raw, "group_id", "groupId", "group", "parentId")
	if gid == "" {
		gid = fallbackGroupID
	}
	hasPwd := oopzFirstBool(raw, false, "has_password", "hasPassword", "needPassword", "need_password", "isPrivate", "locked")
	if !hasPwd {
		if settings := oopzFirstMap(raw, "settings"); settings != nil {
			hasPwd = oopzFirstBool(settings, false, "has_password", "hasPassword", "needPassword", "need_password")
		}
	}
	if !hasPwd && oopzFirstString(raw, "password") != "" {
		hasPwd = true
	}
	members := make([]oopzChannelMember, 0)
	for _, item := range oopzFirstSlice(raw, "members") {
		if mobj, ok := item.(map[string]any); ok {
			m := parseOopzMemberObj(mobj)
			if m.UserID != "" {
				members = append(members, m)
			}
		}
	}
	return oopzChannel{
		ChannelID:   cid,
		Name:        name,
		Type:        oopzNormalizeChannelType(raw),
		GroupID:     gid,
		HasPassword: hasPwd,
		Count:       len(members),
		Members:     members,
	}
}

func fetchOopzChannelMembers(ctx context.Context, auth oopzAuth, areaID string, channelIDs []string) (map[string][]oopzChannelMember, error) {
	merged := make(map[string][]oopzChannelMember)
	if len(channelIDs) == 0 {
		return merged, nil
	}
	parseArr := func(arr []any) []oopzChannelMember {
		out := make([]oopzChannelMember, 0, len(arr))
		for _, item := range arr {
			if mobj, ok := item.(map[string]any); ok {
				m := parseOopzMemberObj(mobj)
				if m.UserID != "" {
					out = append(out, m)
				}
			}
		}
		return out
	}
	const batch = 200
	for start := 0; start < len(channelIDs); start += batch {
		end := min(len(channelIDs), start+batch)
		body := oopzMarshalCompact(map[string]any{
			"area":     areaID,
			"channels": channelIDs[start:end],
		})
		data, _, _, err := requestOopzAPI(ctx, http.MethodPost, "/area/v3/channel/membersByChannels", body, &auth, auth.DeviceID)
		if err != nil {
			if len(merged) == 0 {
				return nil, err
			}
			break
		}
		parseBuckets := func(arr []any) {
			for _, item := range arr {
				m, _ := item.(map[string]any)
				if m == nil {
					continue
				}
				cid := oopzFirstString(m, "channel", "channelId", "channel_id", "id")
				if cid == "" {
					continue
				}
				list := oopzFirstSlice(m, "members", "persons", "list", "users")
				merged[cid] = parseArr(list)
			}
		}
		if arr, ok := data.([]any); ok {
			parseBuckets(arr)
			continue
		}
		if obj, ok := data.(map[string]any); ok {
			if arr := oopzFirstSlice(obj, "channels", "list", "items"); len(arr) > 0 {
				parseBuckets(arr)
				continue
			}
			mapObj := obj
			if sub := oopzFirstMap(obj, "channelMembers", "channel_members", "members", "map"); sub != nil {
				mapObj = sub
			}
			for k, v := range mapObj {
				switch val := v.(type) {
				case []any:
					merged[k] = parseArr(val)
				case map[string]any:
					merged[k] = parseArr(oopzFirstSlice(val, "members", "persons", "list"))
				}
			}
		}
	}
	return merged, nil
}

func fetchOopzAreaSnapshot(ctx context.Context, auth oopzAuth, areaID string) (oopzAreaSnapshot, error) {
	areaID = strings.TrimSpace(areaID)
	if areaID == "" {
		return oopzAreaSnapshot{}, errors.New("缺少 Oopz 域 ID")
	}
	path := "/client/v1/area/v1/detail/v1/channels?area=" + url.QueryEscape(areaID)
	data, _, _, err := requestOopzAPI(ctx, http.MethodGet, path, "", &auth, auth.DeviceID)
	if err != nil {
		return oopzAreaSnapshot{}, err
	}

	out := oopzAreaSnapshot{
		AreaID:        areaID,
		Groups:        make([]oopzChannelGroup, 0),
		VoiceChannels: make([]oopzChannel, 0),
		TextChannels:  make([]oopzChannel, 0),
	}
	seenGroups := make(map[string]bool)
	seenChannels := make(map[string]bool)

	addGroup := func(g oopzChannelGroup) {
		if g.GroupID == "" || seenGroups[g.GroupID] {
			return
		}
		seenGroups[g.GroupID] = true
		if g.Name == "" {
			g.Name = "频道分组"
		}
		out.Groups = append(out.Groups, g)
	}

	addCh := func(ch oopzChannel) {
		if ch.ChannelID == "" || seenChannels[ch.ChannelID] {
			return
		}
		seenChannels[ch.ChannelID] = true
		if strings.EqualFold(ch.Type, "TEXT") {
			out.TextChannels = append(out.TextChannels, ch)
		} else if strings.EqualFold(ch.Type, "VOICE") {
			out.VoiceChannels = append(out.VoiceChannels, ch)
		}
	}

	parseArray := func(arr []any) {
		for idx, item := range arr {
			m, _ := item.(map[string]any)
			if m == nil {
				continue
			}
			nested := oopzFirstSlice(m, "channels", "children", "list")
			rawType := strings.ToUpper(oopzFirstString(m, "type", "channelType"))
			if len(nested) > 0 || rawType == "GROUP" || rawType == "CATEGORY" {
				gid := oopzFirstString(m, "group_id", "groupId", "id", "channelId", "channel")
				gname := oopzFirstString(m, "name", "groupName", "group_name", "title")
				gsort := oopzFirstInt64(m, int64(idx), "sort", "order", "index")
				addGroup(oopzChannelGroup{GroupID: gid, Name: gname, Sort: gsort})
				for _, child := range nested {
					if cm, ok := child.(map[string]any); ok {
						addCh(parseOopzChannelObj(cm, gid))
					}
				}
			} else {
				addCh(parseOopzChannelObj(m, ""))
			}
		}
	}

	if arr, ok := data.([]any); ok {
		parseArray(arr)
	} else if obj, ok := data.(map[string]any); ok {
		out.AreaName = oopzFirstString(obj, "area_name", "areaName", "name", "title")
		if out.AreaName == "" {
			if areaObj := oopzFirstMap(obj, "area"); areaObj != nil {
				out.AreaName = oopzFirstString(areaObj, "name", "areaName", "title")
			}
		}
		for _, gkey := range []string{"groups", "channelGroups", "categories"} {
			if garr := oopzFirstSlice(obj, gkey); len(garr) > 0 {
				for idx, item := range garr {
					m, _ := item.(map[string]any)
					if m == nil {
						continue
					}
					gid := oopzFirstString(m, "group_id", "groupId", "id")
					gname := oopzFirstString(m, "name", "groupName", "group_name", "title")
					gsort := oopzFirstInt64(m, int64(idx), "sort", "order", "index")
					addGroup(oopzChannelGroup{GroupID: gid, Name: gname, Sort: gsort})
					for _, child := range oopzFirstSlice(m, "channels", "children", "list") {
						if cm, ok := child.(map[string]any); ok {
							addCh(parseOopzChannelObj(cm, gid))
						}
					}
				}
			}
		}
		for _, ckey := range []string{"channels", "list", "items"} {
			if carr := oopzFirstSlice(obj, ckey); len(carr) > 0 {
				parseArray(carr)
			}
		}
	}

	sort.SliceStable(out.Groups, func(i, j int) bool {
		if out.Groups[i].Sort != out.Groups[j].Sort {
			return out.Groups[i].Sort < out.Groups[j].Sort
		}
		return out.Groups[i].GroupID < out.Groups[j].GroupID
	})

	// Fetch live channel members for all voice channels.
	ids := make([]string, 0, len(out.VoiceChannels))
	for _, ch := range out.VoiceChannels {
		ids = append(ids, ch.ChannelID)
	}
	if len(ids) > 0 {
		if membersMap, err := fetchOopzChannelMembers(ctx, auth, areaID, ids); err == nil {
			missingProfiles := make([]string, 0)
			for i := range out.VoiceChannels {
				if list, ok := membersMap[out.VoiceChannels[i].ChannelID]; ok {
					out.VoiceChannels[i].Members = list
					out.VoiceChannels[i].Count = len(list)
				}
				for _, m := range out.VoiceChannels[i].Members {
					if m.Nickname == "" || m.Avatar == "" || m.CommonID == "" {
						missingProfiles = append(missingProfiles, m.UserID)
					}
				}
			}
			if len(missingProfiles) > 0 {
				if profs, err := fetchOopzPersonInfos(ctx, auth, missingProfiles); err == nil && len(profs) > 0 {
					for i := range out.VoiceChannels {
						for j := range out.VoiceChannels[i].Members {
							m := &out.VoiceChannels[i].Members[j]
							if p, ok := profs[m.UserID]; ok {
								if m.Nickname == "" {
									m.Nickname = p.Nickname
								}
								if m.Avatar == "" {
									m.Avatar = p.Avatar
								}
								if m.CommonID == "" {
									m.CommonID = p.CommonID
								}
							}
						}
					}
				}
			}
		}
	}

	return out, nil
}

func fetchOopzChannels(ctx context.Context, auth oopzAuth, areaID string) ([]oopzChannel, error) {
	snap, err := fetchOopzAreaSnapshot(ctx, auth, areaID)
	if err != nil {
		return nil, err
	}
	channels := snap.VoiceChannels
	sort.SliceStable(channels, func(i, j int) bool {
		if channels[i].Count != channels[j].Count {
			return channels[i].Count > channels[j].Count
		}
		return channels[i].Name < channels[j].Name
	})
	return channels, nil
}

func oopzExtractActivityText(v any) string {
	switch x := v.(type) {
	case string:
		return strings.TrimSpace(x)
	case map[string]any:
		primary := oopzFirstString(x, "name", "title", "gameName", "game_name", "songName", "song_name", "label", "text", "processName", "appName")
		artist := oopzFirstString(x, "artist", "singer", "author", "detail", "subTitle")
		if primary != "" && artist != "" {
			return primary + " · " + artist
		}
		return primary
	default:
		return ""
	}
}

func fetchOopzAreaMembers(ctx context.Context, auth oopzAuth, areaID string, offsetStart, offsetEnd int64) (oopzAreaMembersResult, error) {
	areaID = strings.TrimSpace(areaID)
	if areaID == "" {
		return oopzAreaMembersResult{}, errors.New("缺少 Oopz 域 ID")
	}
	if offsetStart < 0 {
		offsetStart = 0
	}
	if offsetStart > maxOopzAreaMemberOffset {
		offsetStart = maxOopzAreaMemberOffset
	}
	if offsetEnd < offsetStart {
		offsetEnd = offsetStart + maxOopzAreaMemberPageSpan
	}
	if offsetEnd-offsetStart > maxOopzAreaMemberPageSpan {
		offsetEnd = offsetStart + maxOopzAreaMemberPageSpan
	}
	if offsetEnd > maxOopzAreaMemberOffset+maxOopzAreaMemberPageSpan {
		offsetEnd = maxOopzAreaMemberOffset + maxOopzAreaMemberPageSpan
	}

	path := "/area/v3/members?area=" + url.QueryEscape(areaID) +
		"&offsetStart=" + strconv.FormatInt(offsetStart, 10) +
		"&offsetEnd=" + strconv.FormatInt(offsetEnd, 10)
	data, status, _, err := requestOopzAPI(ctx, http.MethodGet, path, "", &auth, auth.DeviceID)
	if err != nil && (status == 404 || status == 405) {
		body := oopzMarshalCompact(map[string]any{
			"area":        areaID,
			"offsetStart": offsetStart,
			"offsetEnd":   offsetEnd,
		})
		data, status, _, err = requestOopzAPI(ctx, http.MethodPost, "/area/v3/members", body, &auth, auth.DeviceID)
	}
	if err != nil && (status == 404 || status == 405) {
		fb := "/client/v1/area/v1/member/v1/list?area=" + url.QueryEscape(areaID) +
			"&offsetStart=" + strconv.FormatInt(offsetStart, 10) +
			"&offsetEnd=" + strconv.FormatInt(offsetEnd, 10)
		data, _, _, err = requestOopzAPI(ctx, http.MethodGet, fb, "", &auth, auth.DeviceID)
	}
	if err != nil {
		return oopzAreaMembersResult{}, err
	}

	out := oopzAreaMembersResult{
		AreaID:  areaID,
		Members: make([]oopzAreaMember, 0),
	}
	indexByUID := make(map[string]int)

	parseArr := func(arr []any) {
		out.RawCount += int64(len(arr))
		for _, item := range arr {
			mobj, _ := item.(map[string]any)
			if mobj == nil {
				continue
			}
			nested := oopzFirstMap(mobj, "person", "user", "member")
			uid := oopzFirstString(mobj, "uid", "user_id", "userId", "personId", "person", "id")
			if uid == "" && nested != nil {
				uid = oopzFirstString(nested, "uid", "user_id", "userId", "personId", "id")
			}
			if uid == "" {
				continue
			}
			cid := oopzFirstString(mobj, "userCommonId", "common_id", "commonId", "agoraUid")
			if cid == "" && nested != nil {
				cid = oopzFirstString(nested, "userCommonId", "common_id", "commonId", "agoraUid")
			}
			nick := oopzFirstString(mobj, "nickname", "nickName", "name", "personName", "displayName")
			if nick == "" && nested != nil {
				nick = oopzFirstString(nested, "nickname", "nickName", "name", "personName", "displayName")
			}
			avatar := oopzAvatarURL(mobj, nested)

			online := false
			hasOnline := false
			for _, k := range []string{"online", "isOnline", "is_online"} {
				if v, ok := oopzFindCI(mobj, k); ok && v != nil {
					online = oopzFirstBool(mobj, false, k)
					hasOnline = true
					break
				}
			}
			if !hasOnline && nested != nil {
				for _, k := range []string{"online", "isOnline", "is_online"} {
					if v, ok := oopzFindCI(nested, k); ok && v != nil {
						online = oopzFirstBool(nested, false, k)
						hasOnline = true
						break
					}
				}
			}
			if !hasOnline {
				st := strings.ToUpper(oopzFirstString(mobj, "onlineStatus", "online_status", "status"))
				if st == "ONLINE" || st == "BUSY" || st == "AWAY" || st == "1" {
					online = true
				}
			}

			displayType := strings.ToUpper(oopzFirstString(mobj, "displayType", "display_type"))
			var gameText, musicText string
			for _, gk := range []string{"playingState", "playing_state", "game"} {
				if v, ok := oopzFindCI(mobj, gk); ok {
					if s := oopzExtractActivityText(v); s != "" {
						gameText = s
						break
					}
				}
			}
			for _, mk := range []string{"musicState", "music_state", "songState", "song_state"} {
				if v, ok := oopzFindCI(mobj, mk); ok {
					if s := oopzExtractActivityText(v); s != "" {
						musicText = s
						break
					}
				}
			}
			actKind := ""
			actLabel := ""
			if displayType == "MUSIC" && musicText != "" {
				actKind, actLabel = "music", musicText
			} else if displayType == "GAME" && gameText != "" {
				actKind, actLabel = "game", gameText
			} else if gameText != "" {
				actKind, actLabel = "game", gameText
			} else if musicText != "" {
				actKind, actLabel = "music", musicText
			}

			if idx, exists := indexByUID[uid]; exists {
				prev := &out.Members[idx]
				if online {
					prev.Online = true
				}
				if prev.CommonID == "" {
					prev.CommonID = cid
				}
				if prev.Nickname == "" {
					prev.Nickname = nick
				}
				if prev.Avatar == "" {
					prev.Avatar = avatar
				}
				if prev.ActivityLabel == "" && actLabel != "" {
					prev.ActivityKind = actKind
					prev.ActivityLabel = actLabel
				}
			} else {
				indexByUID[uid] = len(out.Members)
				out.Members = append(out.Members, oopzAreaMember{
					UserID:        uid,
					CommonID:      cid,
					Nickname:      nick,
					Avatar:        avatar,
					Online:        online,
					ActivityKind:  actKind,
					ActivityLabel: actLabel,
				})
			}
		}
	}

	if arr, ok := data.([]any); ok {
		parseArr(arr)
	} else if obj, ok := data.(map[string]any); ok {
		out.TotalCount = max(int64(0), oopzFirstInt64(obj, 0, "totalCount", "total_count", "total", "memberCount"))
		for _, k := range []string{"members", "list", "items", "records", "users"} {
			if arr := oopzFirstSlice(obj, k); len(arr) > 0 {
				parseArr(arr)
				break
			}
		}
	}

	missingOnline := make([]string, 0)
	missingOffline := make([]string, 0)
	for _, m := range out.Members {
		if m.Nickname == "" || m.Avatar == "" || m.CommonID == "" {
			if m.Online {
				missingOnline = append(missingOnline, m.UserID)
			} else {
				missingOffline = append(missingOffline, m.UserID)
			}
		}
	}
	missing := append(missingOnline, missingOffline...)
	if len(missing) > 0 {
		if profs, err := fetchOopzPersonInfos(ctx, auth, missing); err == nil && len(profs) > 0 {
			for i := range out.Members {
				m := &out.Members[i]
				if p, ok := profs[m.UserID]; ok {
					if m.Nickname == "" {
						m.Nickname = p.Nickname
					}
					if m.Avatar == "" {
						m.Avatar = p.Avatar
					}
					if m.CommonID == "" {
						m.CommonID = p.CommonID
					}
				}
			}
		}
	}
	return out, nil
}

func oopzNormalizeTimestampMS(raw int64) int64 {
	if raw <= 0 {
		return 0
	}
	if raw >= 100000000000000000 {
		return raw / 1000000
	}
	if raw >= 100000000000000 {
		return raw / 1000
	}
	if raw < 100000000000 {
		return raw * 1000
	}
	return raw
}

func oopzIsImageAttachment(attType, name, rawURL string) bool {
	upper := strings.ToUpper(strings.TrimSpace(attType))
	switch upper {
	case "IMAGE", "THUMBIMAGE", "RAWIMAGE", "PREVIEWIMAGE", "STICKER":
		return true
	case "FILE", "DOCUMENT", "VIDEO", "AUDIO":
		return false
	}
	target := strings.ToLower(name)
	if target == "" {
		target = strings.ToLower(rawURL)
	}
	if q := strings.IndexByte(target, '?'); q >= 0 {
		target = target[:q]
	}
	for _, ext := range []string{".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp"} {
		if strings.HasSuffix(target, ext) {
			return true
		}
	}
	return false
}

func oopzIsEphemeralAuthQueryKey(key string) bool {
	switch strings.ToLower(strings.TrimSpace(key)) {
	case "sign", "q-signature", "q-sign-time", "q-key-time", "q-ak",
		"q-sign-algorithm", "q-header-list", "q-url-param-list",
		"x-cos-security-token", "auth_key", "expires", "e", "t":
		return true
	}
	return false
}

func oopzCanonicalMediaIdentity(rawURL string) string {
	s := strings.TrimSpace(rawURL)
	if h := strings.IndexByte(s, '#'); h >= 0 {
		s = s[:h]
	}
	u, err := url.Parse(s)
	if err != nil {
		return s
	}
	out := strings.ToLower(u.Scheme) + "://" + strings.ToLower(u.Hostname()) + u.Path
	if u.RawQuery != "" {
		parts := strings.Split(u.RawQuery, "&")
		kept := make([]string, 0, len(parts))
		for _, p := range parts {
			if p == "" {
				continue
			}
			k := p
			if eq := strings.IndexByte(p, '='); eq >= 0 {
				k = p[:eq]
			}
			if oopzIsEphemeralAuthQueryKey(k) {
				continue
			}
			kept = append(kept, p)
		}
		if len(kept) > 0 {
			out += "?" + strings.Join(kept, "&")
		}
	}
	return out
}

func oopzImagePriority(attType string) int {
	switch strings.ToUpper(strings.TrimSpace(attType)) {
	case "RAWIMAGE":
		return 4
	case "IMAGE", "STICKER":
		return 3
	case "PREVIEWIMAGE":
		return 2
	case "THUMBIMAGE":
		return 1
	default:
		return 2
	}
}

func oopzStripInlineImageMarkdown(text string, imagePaths map[string]bool) string {
	if text == "" || len(imagePaths) == 0 {
		return strings.TrimSpace(text)
	}
	limit := len(text)
	if limit > 65536 {
		limit = 65536
	}
	var out strings.Builder
	out.Grow(len(text))
	for i := 0; i < limit; {
		if text[i] == '!' && i+1 < limit && text[i+1] == '[' {
			br := strings.Index(text[i+2:limit], "](")
			if br >= 0 && br <= 256 {
				alt := text[i+2 : i+2+br]
				if !strings.ContainsAny(alt, "]\r\n") {
					urlStart := i + 2 + br + 2
					endP := strings.IndexByte(text[urlStart:limit], ')')
					if endP >= 0 && endP <= 1024 {
						target := strings.TrimSpace(text[urlStart : urlStart+endP])
						if q := strings.IndexAny(target, "?#"); q >= 0 {
							target = target[:q]
						}
						norm := target
						if norm != "" && norm[0] != '/' &&
							!strings.HasPrefix(norm, "http://") && !strings.HasPrefix(norm, "https://") {
							norm = "/" + norm
						}
						if imagePaths[norm] {
							i = urlStart + endP + 1
							continue
						}
						if u, err := url.Parse(target); err == nil && u.Path != "" && imagePaths[u.Path] {
							i = urlStart + endP + 1
							continue
						}
					}
				}
			}
		}
		out.WriteByte(text[i])
		i++
	}
	if limit < len(text) {
		out.WriteString(text[limit:])
	}
	return strings.TrimSpace(out.String())
}

func parseOopzChatMessage(areaID, channelID string, raw map[string]any) oopzChatMessage {
	m := oopzChatMessage{
		AreaID:    areaID,
		ChannelID: channelID,
	}
	if raw == nil {
		return m
	}
	m.MessageID = oopzFirstString(raw, "messageId", "message_id", "msgId", "msg_id", "id")
	if m.MessageID == "0" {
		m.MessageID = ""
	}
	m.UserID = oopzFirstString(raw, "person", "userId", "user_id", "uid", "senderId")
	if sender := oopzFirstMap(raw, "sender"); sender != nil {
		if m.UserID == "" {
			m.UserID = oopzFirstString(sender, "uid", "userId", "user_id", "id")
		}
		m.Nickname = oopzFirstString(sender, "nickname", "nickName", "name", "displayName")
		m.Avatar = oopzAvatarURL(sender, nil)
	}
	if m.Nickname == "" {
		m.Nickname = oopzFirstString(raw, "nickname", "nickName", "personName", "senderName")
	}
	if m.Avatar == "" {
		m.Avatar = oopzSanitizeURL(oopzFirstString(raw, "avatar", "avatarUrl", "senderAvatar"))
	}
	m.SendTimeMS = oopzNormalizeTimestampMS(oopzFirstInt64(raw, 0, "timestamp", "sendTime", "send_time_ms", "createTime"))
	m.IsRevoke = oopzFirstBool(raw, false, "recall", "recalled", "isRecall", "is_revoke")
	m.ReplyID = oopzFirstString(raw, "referenceMessageId", "reference_message_id", "replyId", "reply_id")
	msgTypeUpper := strings.ToUpper(oopzFirstString(raw, "type", "messageType", "message_type"))
	isSticker := msgTypeUpper == "STICKER"
	content := oopzFirstString(raw, "content", "msg", "text")

	if !m.IsRevoke {
		type imgCandidate struct {
			img  oopzChatImage
			prio int
		}
		deduped := make([]imgCandidate, 0)
		idxByURL := make(map[string]int)
		idxByKey := make(map[string]int)
		idxByHash := make(map[string]int)
		imgPaths := make(map[string]bool)

		handleAtt := func(att map[string]any, defaultType string) {
			if att == nil {
				return
			}
			aType := oopzFirstString(att, "attachmentType", "attachment_type", "type")
			if aType == "" {
				aType = defaultType
			}
			u := oopzSanitizeURL(oopzFirstString(att, "url", "originalUrl", "original_url", "src"))
			if u == "" {
				return
			}
			dispName := oopzFirstString(att, "displayName", "display_name", "fileName", "file_name", "name")
			w := max(int64(0), oopzFirstInt64(att, 0, "width", "w"))
			h := max(int64(0), oopzFirstInt64(att, 0, "height", "h"))
			fsize := max(int64(0), oopzFirstInt64(att, 0, "fileSize", "file_size", "size"))
			fileKey := strings.TrimSpace(oopzFirstString(att, "fileKey", "file_key", "file"))
			if fileKey != "" && fileKey[0] != '/' {
				fileKey = "/" + fileKey
			}
			hashKey := strings.TrimSpace(oopzFirstString(att, "hash", "md5"))

			if oopzIsImageAttachment(aType, dispName, u) {
				if strings.EqualFold(aType, "STICKER") {
					isSticker = true
				}
				if fileKey != "" {
					imgPaths[fileKey] = true
				}
				if parsed, err := url.Parse(u); err == nil && parsed.Path != "" {
					imgPaths[parsed.Path] = true
				}
				urlKey := oopzCanonicalMediaIdentity(u)
				matchIdx := -1
				if urlKey != "" {
					if idx, ok := idxByURL[urlKey]; ok {
						matchIdx = idx
					}
				}
				if matchIdx < 0 && fileKey != "" {
					if idx, ok := idxByKey[fileKey]; ok {
						matchIdx = idx
					}
				}
				if matchIdx < 0 && hashKey != "" {
					if idx, ok := idxByHash[hashKey]; ok {
						matchIdx = idx
					}
				}
				cand := imgCandidate{
					img:  oopzChatImage{URL: u, Width: w, Height: h},
					prio: oopzImagePriority(aType),
				}
				if matchIdx < 0 {
					matchIdx = len(deduped)
					deduped = append(deduped, cand)
				} else {
					prev := deduped[matchIdx]
					prevArea := float64(prev.img.Width) * float64(prev.img.Height)
					candArea := float64(cand.img.Width) * float64(cand.img.Height)
					if cand.prio > prev.prio || (cand.prio == prev.prio && candArea > prevArea) {
						deduped[matchIdx] = cand
					}
				}
				if urlKey != "" {
					idxByURL[urlKey] = matchIdx
				}
				if fileKey != "" {
					idxByKey[fileKey] = matchIdx
				}
				if hashKey != "" {
					idxByHash[hashKey] = matchIdx
				}
			} else if m.FileURL == "" {
				m.FileURL = u
				if dispName == "" {
					dispName = "附件文件"
				}
				m.FileName = dispName
				m.FileSize = fsize
			}
		}
		for _, item := range oopzFirstSlice(raw, "attachments") {
			if att, ok := item.(map[string]any); ok {
				handleAtt(att, "")
			}
		}
		for _, sk := range []string{"rawImage", "previewImage", "file", "audio"} {
			if obj := oopzFirstMap(raw, sk); obj != nil {
				defType := "File"
				if sk == "rawImage" {
					defType = "RAWIMAGE"
				} else if sk == "previewImage" {
					defType = "PREVIEWIMAGE"
				} else if sk == "audio" {
					defType = "AUDIO"
				}
				handleAtt(obj, defType)
			}
		}
		for _, item := range deduped {
			m.Images = append(m.Images, item.img)
		}
		m.Msg = oopzStripInlineImageMarkdown(content, imgPaths)
		m.IsSticker = isSticker && m.Msg == "" && len(m.Images) > 0
	}
	return m
}

func fetchOopzChatMessages(ctx context.Context, auth oopzAuth, areaID, channelID, beforeID string, size int64) (oopzChatMessagesResult, error) {
	areaID = strings.TrimSpace(areaID)
	channelID = strings.TrimSpace(channelID)
	if areaID == "" || channelID == "" {
		return oopzChatMessagesResult{}, errors.New("缺少 Oopz 域或文字频道 ID")
	}
	if size <= 0 {
		size = 40
	}
	if size > 50 {
		size = 50
	}
	path := "/im/session/v2/messageBefore?area=" + url.QueryEscape(areaID) +
		"&channel=" + url.QueryEscape(channelID) +
		"&size=" + strconv.FormatInt(size, 10)
	if b := strings.TrimSpace(beforeID); b != "" {
		path += "&messageId=" + url.QueryEscape(b)
	}
	data, _, _, err := requestOopzAPI(ctx, http.MethodGet, path, "", &auth, auth.DeviceID)
	if err != nil {
		return oopzChatMessagesResult{}, err
	}

	out := oopzChatMessagesResult{
		AreaID:    areaID,
		ChannelID: channelID,
		Messages:  make([]oopzChatMessage, 0),
	}
	refByID := make(map[string]oopzChatMessage)
	seen := make(map[string]bool)

	collectRefs := func(arr []any) {
		for _, item := range arr {
			if obj, ok := item.(map[string]any); ok {
				msg := parseOopzChatMessage(areaID, channelID, obj)
				if msg.MessageID != "" {
					refByID[msg.MessageID] = msg
				}
			}
		}
	}
	collectMsgs := func(arr []any) {
		for _, item := range arr {
			if obj, ok := item.(map[string]any); ok {
				msg := parseOopzChatMessage(areaID, channelID, obj)
				if msg.MessageID == "" || seen[msg.MessageID] {
					continue
				}
				seen[msg.MessageID] = true
				if _, exists := refByID[msg.MessageID]; !exists {
					refByID[msg.MessageID] = msg
				}
				out.Messages = append(out.Messages, msg)
			}
		}
	}

	if arr, ok := data.([]any); ok {
		collectMsgs(arr)
	} else if obj, ok := data.(map[string]any); ok {
		for _, rkey := range []string{"referenceMessages", "reference_messages", "references"} {
			if arr := oopzFirstSlice(obj, rkey); len(arr) > 0 {
				collectRefs(arr)
			}
		}
		for _, mkey := range []string{"messages", "list", "items", "records"} {
			if arr := oopzFirstSlice(obj, mkey); len(arr) > 0 {
				collectMsgs(arr)
				break
			}
		}
	}

	missingUIDs := make([]string, 0)
	for i := range out.Messages {
		m := &out.Messages[i]
		if m.ReplyID != "" {
			if ref, ok := refByID[m.ReplyID]; ok {
				m.ReplyNickname = ref.Nickname
				if ref.IsRevoke {
					m.ReplyMsg = "消息已撤回"
				} else if ref.Msg != "" {
					m.ReplyMsg = ref.Msg
				} else if len(ref.Images) > 0 {
					m.ReplyMsg = "[图片]"
				} else if ref.FileName != "" {
					m.ReplyMsg = "[文件] " + ref.FileName
				}
				if m.ReplyNickname == "" && ref.UserID != "" {
					missingUIDs = append(missingUIDs, ref.UserID)
				}
			}
		}
		if (m.Nickname == "" || m.Avatar == "") && m.UserID != "" {
			missingUIDs = append(missingUIDs, m.UserID)
		}
	}

	if len(missingUIDs) > 0 {
		if profs, err := fetchOopzPersonInfos(ctx, auth, missingUIDs); err == nil && len(profs) > 0 {
			for i := range out.Messages {
				m := &out.Messages[i]
				if p, ok := profs[m.UserID]; ok {
					if m.Nickname == "" {
						m.Nickname = p.Nickname
					}
					if m.Avatar == "" {
						m.Avatar = p.Avatar
					}
				}
				if m.ReplyID != "" && m.ReplyNickname == "" {
					if ref, ok := refByID[m.ReplyID]; ok {
						if p, ok := profs[ref.UserID]; ok {
							m.ReplyNickname = p.Nickname
						}
					}
				}
			}
		}
	}

	sort.SliceStable(out.Messages, func(i, j int) bool {
		if out.Messages[i].SendTimeMS != out.Messages[j].SendTimeMS {
			return out.Messages[i].SendTimeMS < out.Messages[j].SendTimeMS
		}
		return out.Messages[i].MessageID < out.Messages[j].MessageID
	})
	return out, nil
}

func oopzGenerateClientMessageID(nowMS int64) string {
	if nowMS < 0 {
		nowMS = 0
	}
	var b [4]byte
	_, _ = rand.Read(b[:])
	suffix := binary.LittleEndian.Uint32(b[:]) % 100000
	return fmt.Sprintf("%d%05d", nowMS, suffix)
}

func sendOopzChatMessage(ctx context.Context, auth oopzAuth, areaID, channelID, content, replyID string) (oopzSendChatResult, error) {
	areaID = strings.TrimSpace(areaID)
	channelID = strings.TrimSpace(channelID)
	content = strings.TrimSpace(content)
	replyID = strings.TrimSpace(replyID)
	if areaID == "" || channelID == "" {
		return oopzSendChatResult{}, errors.New("缺少 Oopz 域或频道 ID")
	}
	if content == "" {
		return oopzSendChatResult{}, errors.New("消息内容不能为空")
	}
	if len(content) > 8000 {
		return oopzSendChatResult{}, errors.New("消息内容过长")
	}
	nowMS := time.Now().UnixMilli()
	// Upstream POST /im/session/v2/sendGimMessage expects {"message": {...}} where
	// timestamp is a JSON string int64 and clientMessageId is a compact numeric string (<= 18 digits).
	msg := map[string]any{
		"area":            areaID,
		"channel":         channelID,
		"type":            "TEXT",
		"clientMessageId": oopzGenerateClientMessageID(nowMS),
		"timestamp":       strconv.FormatInt(nowMS, 10),
		"content":         content,
	}
	if replyID != "" {
		msg["referenceMessageId"] = replyID
	}
	payload := map[string]any{
		"message": msg,
	}
	data, _, _, err := requestOopzAPI(ctx, http.MethodPost, "/im/session/v2/sendGimMessage", oopzMarshalCompact(payload), &auth, auth.DeviceID)
	if err != nil {
		return oopzSendChatResult{}, err
	}
	out := oopzSendChatResult{TimestampMS: nowMS}
	if obj, ok := data.(map[string]any); ok {
		out.MessageID = oopzFirstString(obj, "messageId", "message_id", "msgId", "msg_id", "id")
		if ts := oopzNormalizeTimestampMS(oopzFirstInt64(obj, 0, "timestamp", "sendTime", "send_time_ms")); ts > 0 {
			out.TimestampMS = ts
		}
	}
	return out, nil
}

func recallOopzChatMessage(ctx context.Context, auth oopzAuth, areaID, channelID, messageID string, timestampMS int64) error {
	areaID = strings.TrimSpace(areaID)
	channelID = strings.TrimSpace(channelID)
	messageID = strings.TrimSpace(messageID)
	if areaID == "" || channelID == "" || messageID == "" {
		return errors.New("缺少撤回消息所需参数")
	}
	if timestampMS <= 0 {
		timestampMS = time.Now().UnixMilli()
	}
	payload := map[string]any{
		"area":      areaID,
		"channel":   channelID,
		"messageId": messageID,
		"timestamp": timestampMS,
	}
	_, _, _, err := requestOopzAPI(ctx, http.MethodPost, "/im/session/v1/recallGim", oopzMarshalCompact(payload), &auth, auth.DeviceID)
	return err
}

// extractAgoraAccessToken2UID extracts the exact RTC uid embedded inside an
// Agora AccessToken2 ("007" + base64(zlib(...))), mirroring desktop OopzJsonParser.
// Returns "" for non-007 tokens, wildcard tokens (uid == ""), or malformed payloads.
func extractAgoraAccessToken2UID(token string) string {
	trimmed := strings.TrimSpace(token)
	if len(trimmed) < 16 || len(trimmed) > 12288 || !strings.HasPrefix(trimmed, "007") {
		return ""
	}
	compressed, err := base64.StdEncoding.DecodeString(trimmed[3:])
	if err != nil || len(compressed) == 0 || len(compressed) > 8192 {
		return ""
	}
	zr, err := zlib.NewReader(bytes.NewReader(compressed))
	if err != nil {
		return ""
	}
	defer zr.Close()

	const maxDecompressed = 4096
	raw, err := io.ReadAll(io.LimitReader(zr, maxDecompressed+1))
	if err != nil || len(raw) == 0 || len(raw) > maxDecompressed {
		return ""
	}

	off := 0
	readU16 := func() (uint16, bool) {
		if off+2 > len(raw) {
			return 0, false
		}
		v := binary.LittleEndian.Uint16(raw[off : off+2])
		off += 2
		return v, true
	}
	skip := func(n int) bool {
		if n < 0 || off+n > len(raw) {
			return false
		}
		off += n
		return true
	}
	readPackString := func() (string, bool) {
		slen, ok := readU16()
		if !ok || off+int(slen) > len(raw) {
			return "", false
		}
		s := string(raw[off : off+int(slen)])
		off += int(slen)
		return s, true
	}

	// AccessToken2 layout: pack_string(signature) + pack_string(appId) + issueTs(u32) + expire(u32) + salt(u32) + serviceCount(u16)
	sigLen, ok := readU16()
	if !ok || !skip(int(sigLen)) {
		return ""
	}
	appLen, ok := readU16()
	if !ok || !skip(int(appLen)) {
		return ""
	}
	if !skip(12) {
		return ""
	}
	serviceCount, ok := readU16()
	if !ok || serviceCount == 0 || serviceCount > 16 {
		return ""
	}

	for i := 0; i < int(serviceCount); i++ {
		serviceType, ok := readU16()
		if !ok {
			return ""
		}
		privCount, ok := readU16()
		if !ok || privCount > 32 || !skip(int(privCount)*6) {
			return ""
		}
		switch serviceType {
		case 1: // kServiceTypeRtc
			if _, ok := readPackString(); !ok { // channelName
				return ""
			}
			uid, ok := readPackString()
			if !ok {
				return ""
			}
			uid = strings.TrimSpace(uid)
			if len(uid) == 0 || len(uid) > 255 {
				return ""
			}
			for j := 0; j < len(uid); j++ {
				if uid[j] < 0x20 || uid[j] == 0x7F {
					return ""
				}
			}
			return uid
		case 2: // kServiceTypeRtm
			if _, ok := readPackString(); !ok {
				return ""
			}
		case 4: // kServiceTypeFpa
			continue
		default:
			return ""
		}
	}
	return ""
}

// resolveOopzRtcJoinIdentity mirrors desktop OopzJsonParser.ResolveOopzRtcJoinIdentity:
// Oopz AGORA_0 channels issue AccessToken2 tokens bound to numeric userCommonId (e.g. "80644274")
// instead of hex auth.uid. Join with the exact token UID while keeping canonical auth.uid for UI.
func resolveOopzRtcJoinIdentity(provider, token, fallbackUserID, fallbackPID string) (joinUserID, canonicalLocalUserID, resolvedPID string) {
	canonical := strings.TrimSpace(fallbackUserID)
	pid := strings.TrimSpace(fallbackPID)
	if strings.EqualFold(strings.TrimSpace(provider), "agora") {
		if tokenUID := extractAgoraAccessToken2UID(token); tokenUID != "" {
			if canonical == "" {
				canonical = tokenUID
			}
			return tokenUID, canonical, tokenUID
		}
	}
	joinID := canonical
	if joinID == "" {
		joinID = pid
	}
	if pid == "" {
		pid = joinID
	}
	return joinID, joinID, pid
}

func enterOopzVoiceChannel(ctx context.Context, auth oopzAuth, areaID, channelID, password string, rtcOnly bool) (oopzEnterVoiceResult, error) {
	areaID = strings.TrimSpace(areaID)
	channelID = strings.TrimSpace(channelID)
	if areaID == "" || channelID == "" {
		return oopzEnterVoiceResult{}, errors.New("缺少 Oopz 域或频道 ID")
	}
	payload := map[string]any{
		"type":        "VOICE",
		"area":        areaID,
		"channel":     channelID,
		"fromChannel": "",
		"fromArea":    "",
		"password":    password,
		"sign":        1,
		"pid":         auth.UID,
	}
	data, _, _, err := requestOopzAPI(ctx, http.MethodPost, "/area/v2/channel/enter", oopzMarshalCompact(payload), &auth, auth.DeviceID)
	if err != nil {
		return oopzEnterVoiceResult{}, err
	}
	// Install compensating quitChannel cleanup immediately after server accepted entry,
	// so invalid credentials or mid-flight cancellation never leave a live Oopz membership behind.
	shouldCompensateQuit := true
	defer func() {
		if shouldCompensateQuit {
			quitCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			_ = quitOopzVoiceChannel(quitCtx, auth, areaID, channelID)
			cancel()
		}
	}()
	obj, _ := data.(map[string]any)
	nowSec := time.Now().Unix()
	out := oopzEnterVoiceResult{
		AreaID:        areaID,
		ChannelID:     channelID,
		RoomID:        channelID,
		UserID:        auth.UID,
		PID:           auth.UID,
		ExpireSeconds: defaultOopzExpireSeconds,
	}
	if room := oopzFirstString(obj, "roomId", "room_id", "room", "channelId", "channel"); room != "" {
		out.RoomID = room
	}
	out.Supplier = oopzFirstString(obj, "supplier", "rtcSupplier", "provider")
	out.Provider = oopzNormalizeProvider(out.Supplier)
	if out.Provider == "" {
		if oopzFirstString(obj, "agoraSign", "agoraAppId") != "" {
			out.Provider = "agora"
			if out.Supplier == "" {
				out.Supplier = "AGORA"
			}
		} else if oopzFirstString(obj, "trtcAppId", "sdkAppId", "userSign") != "" {
			out.Provider = "trtc"
			if out.Supplier == "" {
				out.Supplier = "TRTC"
			}
		}
	}
	out.AppID = oopzFirstString(obj, "appId", "app_id", "sdkAppId", "sdkAppID", "agoraAppId", "trtcAppId")
	if out.AppID == "0" {
		out.AppID = ""
	}
	switch out.Provider {
	case "agora":
		out.Token = oopzFirstString(obj, "agoraSign", "supplierSign", "userSign", "token", "sign")
	case "trtc":
		out.Token = oopzFirstString(obj, "userSign", "supplierSign", "token", "agoraSign", "sign")
	default:
		out.Token = oopzFirstString(obj, "supplierSign", "agoraSign", "userSign", "token", "sign")
	}
	if u := oopzFirstString(obj, "userId", "user_id", "uid", "person"); u != "" {
		out.UserID = u
	}
	if p := oopzFirstString(obj, "pid", "signPid", "sign_pid", "agoraSignPid", "userCommonId", "uid", "userId"); p != "" {
		out.PID = p
	} else {
		out.PID = out.UserID
	}

	expSec, hasExpSec := oopzTryFirstInt64(obj, "expireSeconds", "expire_seconds", "expire", "ttl")
	expAt, hasExpAt := oopzTryFirstInt64(obj, "expireAt", "expire_at", "expireTime")
	if hasExpAt && expAt > 1000000000000 {
		expAt /= 1000
	}
	if hasExpSec && expSec > 1000000000 {
		convertedAt := expSec
		if convertedAt > 1000000000000 {
			convertedAt /= 1000
		}
		if !hasExpAt || convertedAt < expAt {
			expAt = convertedAt
			hasExpAt = true
		}
		hasExpSec = false
		expSec = 0
	}
	switch {
	case hasExpAt && expAt <= nowSec:
		// Explicit absolute expiration (including explicit 0) is already expired:
		// keep expired and do NOT let TTL or the 46h fallback override it.
		out.ExpireAt = expAt
		out.ExpireSeconds = 0
	case hasExpSec && expSec <= 0:
		// Explicit non-positive relative TTL (including explicit 0): treat as expired.
		out.ExpireSeconds = 0
		if expSec < 0 {
			out.ExpireAt = nowSec + expSec
		} else {
			out.ExpireAt = nowSec
		}
	case hasExpAt && hasExpSec:
		ttlExpireAt := nowSec + expSec
		if ttlExpireAt < expAt {
			out.ExpireAt = ttlExpireAt
		} else {
			out.ExpireAt = expAt
		}
		out.ExpireSeconds = out.ExpireAt - nowSec
	case hasExpAt:
		out.ExpireAt = expAt
		out.ExpireSeconds = expAt - nowSec
	case hasExpSec:
		out.ExpireSeconds = expSec
		out.ExpireAt = nowSec + expSec
	default:
		out.ExpireSeconds = defaultOopzExpireSeconds
		out.ExpireAt = nowSec + defaultOopzExpireSeconds
	}

	if out.Provider == "agora" && (out.AppID == "" || out.AppID == "0") {
		out.AppID = fetchOopzSystemSetting(ctx, "agoraAppId", &auth, auth.DeviceID)
	}
	if out.AppID == "" || out.AppID == "0" || out.Token == "" {
		return oopzEnterVoiceResult{}, errors.New("Oopz 进入语音频道响应缺少 app_id 或 token")
	}
	if out.ExpireAt <= nowSec || out.ExpireSeconds <= 0 {
		return oopzEnterVoiceResult{}, errors.New("Oopz 进入语音频道返回的 RTC 凭据已过期")
	}
	out.JoinUserID, out.UserID, out.PID = resolveOopzRtcJoinIdentity(out.Provider, out.Token, out.UserID, out.PID)

	if rtcOnly {
		quitCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		err := quitOopzVoiceChannel(quitCtx, auth, areaID, channelID)
		cancel()
		if err != nil {
			// Keep shouldCompensateQuit = true for one more bounded attempt in defer, and fail stealth entry clearly.
			return oopzEnterVoiceResult{}, fmt.Errorf("Oopz 退出频道信令失败，已中止以保护隐身: %w", err)
		}
		out.ChannelExited = true
		shouldCompensateQuit = false
		return out, nil
	}
	shouldCompensateQuit = false
	return out, nil
}

func quitOopzVoiceChannel(ctx context.Context, auth oopzAuth, areaID, channelID string) error {
	payload := map[string]any{
		"area":    strings.TrimSpace(areaID),
		"channel": strings.TrimSpace(channelID),
		"target":  strings.TrimSpace(auth.UID),
	}
	_, _, _, err := requestOopzAPI(ctx, http.MethodPost, "/client/v1/area/v1/member/v1/quitChannel", oopzMarshalCompact(payload), &auth, auth.DeviceID)
	return err
}

func formatOopzScreenDimensions(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "921600" // 1280 * 720
	}
	if strings.EqualFold(trimmed, "original") {
		return "original"
	}
	allDigits := true
	for i := 0; i < len(trimmed); i++ {
		if trimmed[i] < '0' || trimmed[i] > '9' {
			allDigits = false
			break
		}
	}
	if allDigits {
		return trimmed
	}
	sep := strings.IndexAny(trimmed, "xX*")
	if sep > 0 && sep+1 < len(trimmed) {
		w, err1 := strconv.ParseInt(strings.TrimSpace(trimmed[:sep]), 10, 64)
		h, err2 := strconv.ParseInt(strings.TrimSpace(trimmed[sep+1:]), 10, 64)
		if err1 == nil && err2 == nil && w > 0 && h > 0 {
			return strconv.FormatInt(w*h, 10)
		}
	}
	return trimmed
}

func fetchOopzScreenShareSign(ctx context.Context, auth oopzAuth, optType, channelID, anchor string) (oopzScreenShareSignResult, error) {
	channelID = strings.TrimSpace(channelID)
	if channelID == "" {
		return oopzScreenShareSignResult{}, errors.New("缺少频道 ID")
	}
	if strings.TrimSpace(optType) == "" {
		optType = "RECEIVE"
	}
	// Oopz /screenSharing/v2/sign validates windowMode against enum {MAIN, PIP};
	// sending "SCREEN" causes the server to reject with "服务异常".
	dims := formatOopzScreenDimensions("1920*1080")
	path := "/screenSharing/v2/sign?optType=" + url.QueryEscape(optType) +
		"&windowMode=MAIN" +
		"&channel=" + url.QueryEscape(channelID) +
		"&dimensions=" + url.QueryEscape(dims) +
		"&framerate=60" +
		"&pid=" + url.QueryEscape(auth.UID)
	if a := strings.TrimSpace(anchor); a != "" {
		path += "&anchor=" + url.QueryEscape(a)
	}
	data, _, _, err := requestOopzAPI(ctx, http.MethodGet, path, "", &auth, auth.DeviceID)
	if err != nil {
		return oopzScreenShareSignResult{}, err
	}
	obj, _ := data.(map[string]any)
	out := oopzScreenShareSignResult{
		Sign:    oopzFirstString(obj, "sign", "token", "userSign", "agoraSign", "supplierSign"),
		SignPID: oopzFirstString(obj, "signPid", "sign_pid", "pid", "uid", "userId"),
		RoomID:  oopzFirstString(obj, "roomId", "room_id", "room", "channelId", "channel"),
	}
	if out.RoomID == "" {
		out.RoomID = channelID
	}
	out.SignBoundUID = extractAgoraAccessToken2UID(out.Sign)
	out.SignPIDBoundUID = extractAgoraAccessToken2UID(out.SignPID)
	return out, nil
}
