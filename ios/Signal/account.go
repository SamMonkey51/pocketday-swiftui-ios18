package main

import (
	"context"
	"crypto/md5"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const (
	baseHTTP  = "https://chat.xiaoheihe.cn"
	baseWS    = "wss://chat.xiaoheihe.cn"
	userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/154.0.0.0 Safari/537.36"
)

func cookieValue(cookie, name string) string {
	for _, part := range strings.Split(cookie, ";") {
		kv := strings.SplitN(strings.TrimSpace(part), "=", 2)
		if len(kv) == 2 && kv[0] == name {
			return kv[1]
		}
	}
	return ""
}

func commonQuery(userID string) url.Values {
	q := url.Values{}
	if userID != "" {
		q.Set("heybox_id", userID)
	}
	q.Set("client_type", "heybox_chat")
	q.Set("x_client_type", "web")
	q.Set("os_type", "web")
	q.Set("x_os_type", "Windows")
	q.Set("device_info", "Chrome")
	q.Set("x_app", "heybox_chat")
	q.Set("version", "999.0.4")
	q.Set("web_version", "1.0.0")
	q.Set("chat_os_type", "web")
	q.Set("chat_version", "1.58.0")
	q.Set("chat_exe_version", "")
	return q
}

func fetchWSID(ctx context.Context, cookie, userID, roomID string) (string, error) {
	path := "/chatroom/v2/account/ws_id"
	q := commonQuery(userID)
	signQuery(path, q)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, baseHTTP+path+"?"+q.Encode(), nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("Accept", "application/json, text/plain, */*")
	req.Header.Set("Cookie", cookie)
	req.Header.Set("Referer", baseHTTP+"/app/room/"+roomID)
	req.Header.Set("User-Agent", userAgent)
	resp, err := accountHTTP.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return "", err
	}
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	var env map[string]any
	if err := json.Unmarshal(body, &env); err != nil {
		return "", err
	}
	if stringValue(env, "status") != "ok" {
		return "", errors.New(stringValue(env, "msg"))
	}
	wsID := stringValue(mapValue(env, "result"), "ws_id")
	if wsID == "" {
		return "", errors.New("empty ws_id")
	}
	return wsID, nil
}

func signedWebSocketURL(wsID string) string {
	path := "/chatroom/ws/connect"
	q := commonQuery("")
	q.Set("ws_id", wsID)
	q.Set("ws_session", fmt.Sprintf("%d%08d", time.Now().Unix(), randomUint32()%100000000))
	signQuery(path, q)
	return baseWS + path + "?" + q.Encode()
}

func signQuery(path string, q url.Values) {
	ts := time.Now().Unix()
	nonce := randomHex(16)
	q.Set("_time", strconv.FormatInt(ts, 10))
	q.Set("nonce", nonce)
	q.Set("hkey", hkey(path, ts, nonce))
}

func hkey(path string, timestamp int64, nonce string) string {
	parts := strings.FieldsFunc(path, func(r rune) bool { return r == '/' })
	path = "/" + strings.Join(parts, "/") + "/"
	alphabet := "AB45STUVWZEFGJ6CH01D237IXYPQRKLMN89"
	a := mapChars(strconv.FormatInt(timestamp, 10), alphabet[:len(alphabet)-2])
	b := mapChars(path, alphabet)
	c := mapChars(nonce, alphabet)
	mixed := interleave(a, b, c)
	if len(mixed) > 20 {
		mixed = mixed[:20]
	}
	digest := fmt.Sprintf("%x", md5.Sum([]byte(mixed)))
	v := []byte(digest[len(digest)-6:])
	original := append([]byte(nil), v...)
	v[0] = sbox(original[0]) ^ abox(original[1]) ^ obox(original[2]) ^ rbox(original[3])
	v[1] = rbox(original[0]) ^ sbox(original[1]) ^ abox(original[2]) ^ obox(original[3])
	v[2] = obox(original[0]) ^ rbox(original[1]) ^ sbox(original[2]) ^ abox(original[3])
	v[3] = abox(original[0]) ^ obox(original[1]) ^ rbox(original[2]) ^ sbox(original[3])
	sum := 0
	for _, x := range v {
		sum += int(x)
	}
	return mapChars(digest[:5], alphabet[:len(alphabet)-4]) + fmt.Sprintf("%02d", sum%100)
}

func mapChars(s, alphabet string) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		b.WriteByte(alphabet[int(s[i])%len(alphabet)])
	}
	return b.String()
}

func interleave(parts ...string) string {
	max := 0
	for _, p := range parts {
		if len(p) > max {
			max = len(p)
		}
	}
	var b strings.Builder
	for i := 0; i < max; i++ {
		for _, p := range parts {
			if i < len(p) {
				b.WriteByte(p[i])
			}
		}
	}
	return b.String()
}

func nbox(x byte) byte {
	if x&128 != 0 {
		return byte((int(x)<<1 ^ 27) & 255)
	}
	return x << 1
}
func rbox(x byte) byte { return nbox(x) ^ x }
func obox(x byte) byte { return rbox(nbox(x)) }
func abox(x byte) byte { return obox(rbox(nbox(x))) }
func sbox(x byte) byte { return abox(x) ^ obox(x) ^ rbox(x) }

func randomHex(n int) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return strings.ToUpper(hex.EncodeToString(b))
}

func randomUint32() uint32 {
	var b [4]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic(err)
	}
	return binary.BigEndian.Uint32(b[:])
}

func mapValue(m map[string]any, key string) map[string]any {
	v, _ := m[key].(map[string]any)
	return v
}

func stringValue(m map[string]any, key string) string {
	switch value := m[key].(type) {
	case string:
		return value
	case json.Number:
		return value.String()
	default:
		return ""
	}
}

func intValue(m map[string]any, key string) int {
	switch v := m[key].(type) {
	case float64:
		return int(v)
	case int:
		return v
	case json.Number:
		n, _ := v.Int64()
		return int(n)
	}
	return 0
}

var accountHTTP = &http.Client{Timeout: 15 * time.Second, CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}
