package httpapi_test

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"enpix/server/internal/config"
	"enpix/server/internal/httpapi"
	"enpix/server/internal/store"
	"enpix/server/internal/testutil"
)

type testServer struct {
	ts     *httptest.Server
	client *http.Client
	store  *store.Store
	obj    *testutil.FakeObjectStore
}

func newTestServer(t *testing.T, env string, quota int64) *testServer {
	t.Helper()
	cfg := config.Config{
		Env: env, ListenAddr: ":0", DBPath: filepath.Join(t.TempDir(), "http.db"),
		Region: "local", Plan: "free", QuotaBytes: quota,
		AccessTokenTTL: time.Hour, RefreshTokenTTL: 24 * time.Hour,
		PresignTTL: 15 * time.Minute, UploadTTL: time.Hour,
		TrashRetention: 30 * 24 * time.Hour, JobInterval: time.Minute,
		PartSize: 8, MaxUploadBytes: 1024, MaxParts: 100, MaxPresignParts: 10,
		KeystoreMax: 1024,
		S3: config.S3Config{
			Endpoint: "http://localhost:9000", PublicEndpoint: "http://localhost:9000",
			Bucket: "enpix", Region: "us-east-1", AccessKey: "ak", SecretKey: "sk",
		},
	}
	st, err := store.Open(cfg.DBPath)
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	if err := st.Migrate(context.Background()); err != nil {
		t.Fatalf("migrate: %v", err)
	}
	obj := testutil.NewFakeObjectStore()
	srv := httpapi.New(cfg, st, obj)
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(ts.Close)
	return &testServer{ts: ts, client: ts.Client(), store: st, obj: obj}
}

type tokenResp struct {
	AccessToken      string `json:"accessToken"`
	RefreshToken     string `json:"refreshToken"`
	AccessExpiresAt  string `json:"accessExpiresAt"`
	RefreshExpiresAt string `json:"refreshExpiresAt"`
}

type authResp struct {
	Account struct {
		ID         string `json:"id"`
		Email      string `json:"email"`
		QuotaBytes int64  `json:"quotaBytes"`
		UsedBytes  int64  `json:"usedBytes"`
		Vaults     []struct {
			ID string `json:"id"`
		} `json:"vaults"`
	} `json:"account"`
	Device struct {
		ID string `json:"id"`
	} `json:"device"`
	Vault struct {
		ID string `json:"id"`
	} `json:"vault"`
	Tokens tokenResp `json:"tokens"`
}

type errorResp struct {
	Error struct {
		Code      string `json:"code"`
		Message   string `json:"message"`
		RequestID string `json:"requestId"`
	} `json:"error"`
}

func (s *testServer) do(t *testing.T, method, path, token string, body any) (int, []byte, http.Header) {
	t.Helper()
	var rdr io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatalf("marshal body: %v", err)
		}
		rdr = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, s.ts.URL+path, rdr)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := s.client.Do(req)
	if err != nil {
		t.Fatalf("%s %s: %v", method, path, err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatalf("read body: %v", err)
	}
	return resp.StatusCode, raw, resp.Header
}

func (s *testServer) devLogin(t *testing.T, email, deviceName string) authResp {
	t.Helper()
	status, raw, _ := s.do(t, http.MethodPost, "/v1/auth/dev", "", map[string]any{
		"email": email,
		"name":  "Test User",
		"device": map[string]any{
			"name": deviceName, "platform": "ios",
		},
	})
	if status != http.StatusOK {
		t.Fatalf("dev login status %d: %s", status, raw)
	}
	var out authResp
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatalf("decode auth: %v", err)
	}
	if out.Tokens.AccessToken == "" || out.Tokens.RefreshToken == "" || out.Vault.ID == "" {
		t.Fatalf("incomplete auth response: %+v", out)
	}
	return out
}

func decodeMap(t *testing.T, raw []byte) map[string]any {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatalf("decode map: %v raw=%s", err, raw)
	}
	return m
}

func expectError(t *testing.T, status int, raw []byte, wantStatus int, wantCode string) {
	t.Helper()
	if status != wantStatus {
		t.Fatalf("status %d want %d body=%s", status, wantStatus, raw)
	}
	var e errorResp
	if err := json.Unmarshal(raw, &e); err != nil {
		t.Fatalf("decode error: %v raw=%s", err, raw)
	}
	if e.Error.Code != wantCode || e.Error.RequestID == "" {
		t.Fatalf("unexpected error: %+v raw=%s", e.Error, raw)
	}
}

func TestDevAuthAndSessionLifecycle(t *testing.T) {
	s := newTestServer(t, "dev", 100)
	auth := s.devLogin(t, "Alice@Example.com", "iPhone")
	if auth.Account.ID == "" || auth.Device.ID == "" || auth.Account.QuotaBytes != 100 {
		t.Fatalf("unexpected auth: %+v", auth)
	}
	if len(auth.Account.Vaults) != 1 || auth.Account.Vaults[0].ID != auth.Vault.ID {
		t.Fatalf("expected default vault in account payload: %+v", auth.Account)
	}

	status, raw, header := s.do(t, http.MethodGet, "/v1/account", auth.Tokens.AccessToken, nil)
	if status != http.StatusOK {
		t.Fatalf("get account status %d: %s", status, raw)
	}
	if header.Get("X-Request-ID") == "" {
		t.Fatal("missing X-Request-ID header")
	}
	account := decodeMap(t, raw)
	if account["email"] != "alice@example.com" {
		t.Fatalf("unexpected account: %s", raw)
	}

	status, raw, _ = s.do(t, http.MethodGet, "/v1/account/usage", auth.Tokens.AccessToken, nil)
	if status != http.StatusOK {
		t.Fatalf("usage status %d: %s", status, raw)
	}
	usage := decodeMap(t, raw)
	if usage["usedBytes"].(float64) != 0 || usage["reservedBytes"].(float64) != 0 {
		t.Fatalf("unexpected usage: %s", raw)
	}

	status, raw, _ = s.do(t, http.MethodPost, "/v1/auth/refresh", "", map[string]any{
		"refreshToken": auth.Tokens.RefreshToken,
	})
	if status != http.StatusOK {
		t.Fatalf("refresh status %d: %s", status, raw)
	}
	var refreshed struct {
		Tokens tokenResp `json:"tokens"`
	}
	if err := json.Unmarshal(raw, &refreshed); err != nil || refreshed.Tokens.AccessToken == "" {
		t.Fatalf("bad refresh response: %v %s", err, raw)
	}

	status, raw, _ = s.do(t, http.MethodGet, "/v1/account", auth.Tokens.AccessToken, nil)
	expectError(t, status, raw, http.StatusUnauthorized, "unauthorized")

	status, raw, _ = s.do(t, http.MethodGet, "/v1/account", refreshed.Tokens.AccessToken, nil)
	if status != http.StatusOK {
		t.Fatalf("new access token should work: %d %s", status, raw)
	}
	status, _, _ = s.do(t, http.MethodPost, "/v1/auth/logout", refreshed.Tokens.AccessToken, nil)
	if status != http.StatusNoContent {
		t.Fatalf("logout status %d", status)
	}
	status, raw, _ = s.do(t, http.MethodGet, "/v1/account", refreshed.Tokens.AccessToken, nil)
	expectError(t, status, raw, http.StatusUnauthorized, "unauthorized")

	prod := newTestServer(t, "production", 100)
	status, raw, _ = prod.do(t, http.MethodPost, "/v1/auth/dev", "", map[string]any{"email": "a@example.com"})
	expectError(t, status, raw, http.StatusForbidden, "dev_auth_disabled")
}

func TestKeystoreDevicesAndCrossAccountIsolation(t *testing.T) {
	s := newTestServer(t, "dev", 100)
	alice := s.devLogin(t, "alice@example.com", "iPhone")
	bob := s.devLogin(t, "bob@example.com", "iPad")

	status, raw, _ := s.do(t, http.MethodGet, "/v1/vaults/"+alice.Vault.ID+"/keystore", alice.Tokens.AccessToken, nil)
	expectError(t, status, raw, http.StatusNotFound, "keystore_not_found")

	payload1 := base64.StdEncoding.EncodeToString([]byte(`{"v":1}`))
	status, raw, _ = s.do(t, http.MethodPut, "/v1/vaults/"+alice.Vault.ID+"/keystore", alice.Tokens.AccessToken, map[string]any{
		"baseVersion": 0, "payloadBase64": payload1,
	})
	if status != http.StatusOK {
		t.Fatalf("put keystore v1 status %d: %s", status, raw)
	}
	if decodeMap(t, raw)["version"].(float64) != 1 {
		t.Fatalf("unexpected put response: %s", raw)
	}
	status, raw, _ = s.do(t, http.MethodPut, "/v1/vaults/"+alice.Vault.ID+"/keystore", alice.Tokens.AccessToken, map[string]any{
		"baseVersion": 0, "payloadBase64": payload1,
	})
	expectError(t, status, raw, http.StatusConflict, "keystore_version_conflict")

	payload2 := base64.StdEncoding.EncodeToString([]byte(`{"v":2}`))
	status, raw, _ = s.do(t, http.MethodPut, "/v1/vaults/"+alice.Vault.ID+"/keystore", alice.Tokens.AccessToken, map[string]any{
		"baseVersion": 1, "payloadBase64": payload2,
	})
	if status != http.StatusOK {
		t.Fatalf("put keystore v2 status %d: %s", status, raw)
	}
	status, raw, _ = s.do(t, http.MethodGet, "/v1/vaults/"+alice.Vault.ID+"/keystore", alice.Tokens.AccessToken, nil)
	if status != http.StatusOK {
		t.Fatalf("get keystore status %d: %s", status, raw)
	}
	ks := decodeMap(t, raw)
	if ks["version"].(float64) != 2 || ks["payloadBase64"] != payload2 {
		t.Fatalf("unexpected keystore: %s", raw)
	}

	// Bob cannot read or write Alice's vault.
	status, raw, _ = s.do(t, http.MethodGet, "/v1/vaults/"+alice.Vault.ID+"/keystore", bob.Tokens.AccessToken, nil)
	expectError(t, status, raw, http.StatusNotFound, "keystore_not_found")
	status, raw, _ = s.do(t, http.MethodPut, "/v1/vaults/"+alice.Vault.ID+"/keystore", bob.Tokens.AccessToken, map[string]any{
		"baseVersion": 2, "payloadBase64": payload2,
	})
	expectError(t, status, raw, http.StatusNotFound, "keystore_not_found")

	status, raw, _ = s.do(t, http.MethodGet, "/v1/devices", alice.Tokens.AccessToken, nil)
	if status != http.StatusOK {
		t.Fatalf("list devices status %d: %s", status, raw)
	}
	devices := decodeMap(t, raw)["devices"].([]any)
	if len(devices) != 1 {
		t.Fatalf("expected one device, got %s", raw)
	}
	status, _, _ = s.do(t, http.MethodDelete, "/v1/devices/"+bob.Device.ID, bob.Tokens.AccessToken, nil)
	if status != http.StatusNoContent {
		t.Fatalf("delete device status %d", status)
	}
	status, raw, _ = s.do(t, http.MethodGet, "/v1/account", bob.Tokens.AccessToken, nil)
	expectError(t, status, raw, http.StatusUnauthorized, "unauthorized")

	// Invalid payloads.
	status, raw, _ = s.do(t, http.MethodPut, "/v1/vaults/"+alice.Vault.ID+"/keystore", alice.Tokens.AccessToken, map[string]any{
		"baseVersion": 2, "payloadBase64": "!!!not-base64!!!",
	})
	expectError(t, status, raw, http.StatusBadRequest, "invalid_request")
}

func TestMediaUploadSyncQuotaAndTrash(t *testing.T) {
	s := newTestServer(t, "dev", 20)
	alice := s.devLogin(t, "alice@example.com", "iPhone")
	base := "/v1/vaults/" + alice.Vault.ID

	meta := base64.StdEncoding.EncodeToString([]byte("encrypted-meta"))
	status, raw, _ := s.do(t, http.MethodPost, base+"/media", alice.Tokens.AccessToken, map[string]any{
		"encryptedMeta": meta, "clientRef": "client-ref-1",
	})
	if status != http.StatusCreated {
		t.Fatalf("create media status %d: %s", status, raw)
	}
	mediaID := decodeMap(t, raw)["mediaId"].(string)
	status, raw, _ = s.do(t, http.MethodPost, base+"/media", alice.Tokens.AccessToken, map[string]any{
		"encryptedMeta": meta, "clientRef": "client-ref-1",
	})
	if status != http.StatusOK || decodeMap(t, raw)["mediaId"] != mediaID {
		t.Fatalf("idempotent create media failed: %d %s", status, raw)
	}

	status, raw, _ = s.do(t, http.MethodGet, base+"/sync", alice.Tokens.AccessToken, nil)
	if status != http.StatusOK || len(decodeMap(t, raw)["changes"].([]any)) != 0 {
		t.Fatalf("pending media should not be synced: %d %s", status, raw)
	}

	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/uploads", alice.Tokens.AccessToken, map[string]any{
		"variant": "original", "sizeBytes": 10,
	})
	if status != http.StatusCreated {
		t.Fatalf("create upload status %d: %s", status, raw)
	}
	upload := decodeMap(t, raw)
	uploadID := upload["uploadId"].(string)
	if upload["partSize"].(float64) != 8 || upload["partCount"].(float64) != 2 {
		t.Fatalf("unexpected upload session: %s", raw)
	}
	status, raw, _ = s.do(t, http.MethodPost, base+"/uploads/"+uploadID+"/part-urls", alice.Tokens.AccessToken, map[string]any{
		"partNumbers": []int{1, 2},
	})
	if status != http.StatusOK {
		t.Fatalf("part urls status %d: %s", status, raw)
	}
	if len(decodeMap(t, raw)["urls"].([]any)) != 2 {
		t.Fatalf("expected two part urls: %s", raw)
	}

	s.obj.HeadSize = 10
	status, raw, _ = s.do(t, http.MethodPost, base+"/uploads/"+uploadID+"/complete", alice.Tokens.AccessToken, map[string]any{
		"parts": []map[string]any{
			{"partNumber": 2, "etag": "etag-2"},
			{"partNumber": 1, "etag": "etag-1"},
		},
	})
	if status != http.StatusOK {
		t.Fatalf("complete upload status %d: %s", status, raw)
	}
	completed := decodeMap(t, raw)
	if completed["status"] != "active" || completed["version"].(float64) != 2 || completed["sizeBytes"].(float64) != 10 {
		t.Fatalf("unexpected media after complete: %s", raw)
	}
	if len(s.obj.Completes) != 1 || len(s.obj.Completes[0].Parts) != 2 {
		t.Fatalf("fake complete not recorded: %+v", s.obj.Completes)
	}
	if s.obj.Completes[0].Parts[0].PartNumber != 1 || s.obj.Completes[0].Parts[1].PartNumber != 2 {
		t.Fatalf("parts were not sorted before CompleteMultipart: %+v", s.obj.Completes[0].Parts)
	}

	status, raw, _ = s.do(t, http.MethodGet, base+"/sync", alice.Tokens.AccessToken, nil)
	syncMap := decodeMap(t, raw)
	changes := syncMap["changes"].([]any)
	if status != http.StatusOK || len(changes) != 1 || changes[0].(map[string]any)["op"] != "upsert" {
		t.Fatalf("unexpected sync: %d %s", status, raw)
	}
	cursor := syncMap["nextCursor"].(string)

	// Quota: used 10 + new 15 > 20 -> 403 and backend multipart cleaned up.
	status, raw, _ = s.do(t, http.MethodPost, base+"/media", alice.Tokens.AccessToken, map[string]any{
		"encryptedMeta": meta,
	})
	media2 := decodeMap(t, raw)["mediaId"].(string)
	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+media2+"/uploads", alice.Tokens.AccessToken, map[string]any{
		"variant": "original", "sizeBytes": 15,
	})
	expectError(t, status, raw, http.StatusForbidden, "quota_exceeded")
	if s.obj.AbortCalls != 1 {
		t.Fatalf("expected failed reserve to abort multipart, got %d", s.obj.AbortCalls)
	}

	// Thumb upload on media1.
	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/uploads", alice.Tokens.AccessToken, map[string]any{
		"variant": "thumb", "sizeBytes": 5,
	})
	if status != http.StatusCreated {
		t.Fatalf("create thumb upload status %d: %s", status, raw)
	}
	thumbID := decodeMap(t, raw)["uploadId"].(string)
	s.obj.HeadSize = 5
	status, raw, _ = s.do(t, http.MethodPost, base+"/uploads/"+thumbID+"/complete", alice.Tokens.AccessToken, map[string]any{
		"parts": []map[string]any{{"partNumber": 1, "etag": "etag-thumb"}},
	})
	if status != http.StatusOK {
		t.Fatalf("complete thumb status %d: %s", status, raw)
	}
	if decodeMap(t, raw)["version"].(float64) != 3 {
		t.Fatalf("expected version 3: %s", raw)
	}

	status, raw, _ = s.do(t, http.MethodGet, base+"/sync?cursor="+cursor, alice.Tokens.AccessToken, nil)
	if status != http.StatusOK || len(decodeMap(t, raw)["changes"].([]any)) != 1 {
		t.Fatalf("incremental sync failed: %d %s", status, raw)
	}

	status, raw, _ = s.do(t, http.MethodPost, base+"/urls", alice.Tokens.AccessToken, map[string]any{
		"items": []map[string]any{{"mediaId": mediaID, "variant": "original"}},
	})
	if status != http.StatusOK || len(decodeMap(t, raw)["urls"].([]any)) != 1 {
		t.Fatalf("download urls failed: %d %s", status, raw)
	}
	status, raw, _ = s.do(t, http.MethodPost, base+"/urls", alice.Tokens.AccessToken, map[string]any{
		"items": []map[string]any{{"mediaId": mediaID, "variant": "preview"}},
	})
	expectError(t, status, raw, http.StatusNotFound, "variant_not_found")

	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/trash", alice.Tokens.AccessToken, nil)
	if status != http.StatusOK || decodeMap(t, raw)["status"] != "trashed" {
		t.Fatalf("trash media failed: %d %s", status, raw)
	}
	status, raw, _ = s.do(t, http.MethodGet, "/v1/account/usage", alice.Tokens.AccessToken, nil)
	usage := decodeMap(t, raw)
	if usage["usedBytes"].(float64) != 15 || usage["trashBytes"].(float64) != 15 {
		t.Fatalf("unexpected usage after trash: %s", raw)
	}
	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/restore", alice.Tokens.AccessToken, nil)
	if status != http.StatusOK || decodeMap(t, raw)["status"] != "active" {
		t.Fatalf("restore media failed: %d %s", status, raw)
	}
	status, _, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/trash", alice.Tokens.AccessToken, nil)
	if status != http.StatusOK {
		t.Fatalf("trash again status %d", status)
	}
	status, _, _ = s.do(t, http.MethodDelete, base+"/media/"+mediaID, alice.Tokens.AccessToken, nil)
	if status != http.StatusNoContent {
		t.Fatalf("delete media status %d", status)
	}
	if len(s.obj.Deleted) != 2 {
		t.Fatalf("expected both variant objects deleted, got %+v", s.obj.Deleted)
	}
	status, raw, _ = s.do(t, http.MethodGet, "/v1/account/usage", alice.Tokens.AccessToken, nil)
	if decodeMap(t, raw)["usedBytes"].(float64) != 0 {
		t.Fatalf("expected usage released: %s", raw)
	}
	status, raw, _ = s.do(t, http.MethodGet, base+"/sync", alice.Tokens.AccessToken, nil)
	all := decodeMap(t, raw)["changes"].([]any)
	if len(all) != 6 {
		t.Fatalf("expected 6 changes, got %d: %s", len(all), raw)
	}
	last := all[len(all)-1].(map[string]any)
	if last["op"] != "delete" || last["mediaId"] != mediaID {
		t.Fatalf("expected delete tombstone: %s", raw)
	}

	bob := s.devLogin(t, "bob@example.com", "iPad")
	status, raw, _ = s.do(t, http.MethodGet, base+"/sync", bob.Tokens.AccessToken, nil)
	expectError(t, status, raw, http.StatusNotFound, "not_found")
	status, raw, _ = s.do(t, http.MethodPost, base+"/urls", bob.Tokens.AccessToken, map[string]any{
		"items": []map[string]any{{"mediaId": mediaID, "variant": "original"}},
	})
	expectError(t, status, raw, http.StatusNotFound, "media_not_found")
}

func TestUploadValidationAbortAndSizeMismatch(t *testing.T) {
	s := newTestServer(t, "dev", 100)
	auth := s.devLogin(t, "alice@example.com", "iPhone")
	base := "/v1/vaults/" + auth.Vault.ID
	meta := base64.StdEncoding.EncodeToString([]byte("meta"))

	status, raw, _ := s.do(t, http.MethodPost, base+"/media", auth.Tokens.AccessToken, map[string]any{
		"encryptedMeta": "not-base64!!!",
	})
	expectError(t, status, raw, http.StatusBadRequest, "invalid_request")
	status, raw, _ = s.do(t, http.MethodPost, base+"/media", auth.Tokens.AccessToken, map[string]any{
		"encryptedMeta": meta,
	})
	if status != http.StatusCreated {
		t.Fatalf("create media: %d %s", status, raw)
	}
	mediaID := decodeMap(t, raw)["mediaId"].(string)

	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/uploads", auth.Tokens.AccessToken, map[string]any{
		"variant": "bogus", "sizeBytes": 10,
	})
	expectError(t, status, raw, http.StatusBadRequest, "invalid_request")
	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/uploads", auth.Tokens.AccessToken, map[string]any{
		"variant": "original", "sizeBytes": 0,
	})
	expectError(t, status, raw, http.StatusBadRequest, "invalid_request")

	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/uploads", auth.Tokens.AccessToken, map[string]any{
		"variant": "original", "sizeBytes": 10,
	})
	if status != http.StatusCreated {
		t.Fatalf("create upload: %d %s", status, raw)
	}
	uploadID := decodeMap(t, raw)["uploadId"].(string)
	status, raw, _ = s.do(t, http.MethodPost, base+"/uploads/"+uploadID+"/part-urls", auth.Tokens.AccessToken, map[string]any{
		"partNumbers": []int{3},
	})
	expectError(t, status, raw, http.StatusBadRequest, "invalid_request")
	status, _, _ = s.do(t, http.MethodDelete, base+"/uploads/"+uploadID, auth.Tokens.AccessToken, nil)
	if status != http.StatusNoContent {
		t.Fatalf("abort status %d", status)
	}
	if s.obj.AbortCalls != 1 {
		t.Fatalf("expected fake abort, got %d", s.obj.AbortCalls)
	}
	status, raw, _ = s.do(t, http.MethodGet, "/v1/account/usage", auth.Tokens.AccessToken, nil)
	if decodeMap(t, raw)["reservedBytes"].(float64) != 0 {
		t.Fatalf("expected reserved released: %s", raw)
	}

	status, raw, _ = s.do(t, http.MethodPost, base+"/uploads/"+uploadID+"/complete", auth.Tokens.AccessToken, map[string]any{
		"parts": []map[string]any{{"partNumber": 1, "etag": "e1"}, {"partNumber": 2, "etag": "e2"}},
	})
	expectError(t, status, raw, http.StatusConflict, "upload_not_active")

	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/uploads", auth.Tokens.AccessToken, map[string]any{
		"variant": "original", "sizeBytes": 10,
	})
	if status != http.StatusCreated {
		t.Fatalf("create second upload: %d %s", status, raw)
	}
	upload2 := decodeMap(t, raw)["uploadId"].(string)
	s.obj.HeadSize = 9
	status, raw, _ = s.do(t, http.MethodPost, base+"/uploads/"+upload2+"/complete", auth.Tokens.AccessToken, map[string]any{
		"parts": []map[string]any{{"partNumber": 1, "etag": "e1"}, {"partNumber": 2, "etag": "e2"}},
	})
	expectError(t, status, raw, http.StatusUnprocessableEntity, "size_mismatch")
	if s.obj.DeleteCalls != 1 {
		t.Fatalf("expected mismatched object delete, got %d", s.obj.DeleteCalls)
	}
	status, raw, _ = s.do(t, http.MethodGet, "/v1/account/usage", auth.Tokens.AccessToken, nil)
	if decodeMap(t, raw)["reservedBytes"].(float64) != 0 {
		t.Fatalf("expected reserved released after mismatch: %s", raw)
	}
}

func TestDeleteBlockedByActiveUploadDoesNotDeleteObjects(t *testing.T) {
	s := newTestServer(t, "dev", 100)
	auth := s.devLogin(t, "alice@example.com", "iPhone")
	base := "/v1/vaults/" + auth.Vault.ID
	meta := base64.StdEncoding.EncodeToString([]byte("meta"))

	status, raw, _ := s.do(t, http.MethodPost, base+"/media", auth.Tokens.AccessToken, map[string]any{"encryptedMeta": meta})
	if status != http.StatusCreated {
		t.Fatalf("create media: %d %s", status, raw)
	}
	mediaID := decodeMap(t, raw)["mediaId"].(string)
	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/uploads", auth.Tokens.AccessToken, map[string]any{
		"variant": "original", "sizeBytes": 10,
	})
	if status != http.StatusCreated {
		t.Fatalf("create original upload: %d %s", status, raw)
	}
	uploadID := decodeMap(t, raw)["uploadId"].(string)
	s.obj.HeadSize = 10
	status, raw, _ = s.do(t, http.MethodPost, base+"/uploads/"+uploadID+"/complete", auth.Tokens.AccessToken, map[string]any{
		"parts": []map[string]any{{"partNumber": 1, "etag": "e1"}, {"partNumber": 2, "etag": "e2"}},
	})
	if status != http.StatusOK {
		t.Fatalf("complete original: %d %s", status, raw)
	}
	// Start an active thumb upload; delete must now be rejected without deleting existing objects.
	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/uploads", auth.Tokens.AccessToken, map[string]any{
		"variant": "thumb", "sizeBytes": 5,
	})
	if status != http.StatusCreated {
		t.Fatalf("create thumb upload: %d %s", status, raw)
	}
	status, raw, _ = s.do(t, http.MethodDelete, base+"/media/"+mediaID, auth.Tokens.AccessToken, nil)
	expectError(t, status, raw, http.StatusConflict, "upload_in_progress")
	if s.obj.DeleteCalls != 0 {
		t.Fatalf("delete must not touch storage when upload is active, calls=%d", s.obj.DeleteCalls)
	}
	if _, err := s.store.GetMedia(context.Background(), auth.Account.ID, auth.Vault.ID, mediaID); err != nil {
		t.Fatalf("media must remain intact after rejected delete: %v", err)
	}
}

func TestExpiredUploadReturns410(t *testing.T) {
	s := newTestServer(t, "dev", 100)
	auth := s.devLogin(t, "alice@example.com", "iPhone")
	base := "/v1/vaults/" + auth.Vault.ID
	meta := base64.StdEncoding.EncodeToString([]byte("meta"))
	status, raw, _ := s.do(t, http.MethodPost, base+"/media", auth.Tokens.AccessToken, map[string]any{"encryptedMeta": meta})
	if status != http.StatusCreated {
		t.Fatalf("create media: %d %s", status, raw)
	}
	mediaID := decodeMap(t, raw)["mediaId"].(string)
	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/uploads", auth.Tokens.AccessToken, map[string]any{
		"variant": "original", "sizeBytes": 10,
	})
	if status != http.StatusCreated {
		t.Fatalf("create upload: %d %s", status, raw)
	}
	uploadID := decodeMap(t, raw)["uploadId"].(string)
	if err := s.store.ExpireUploadSession(context.Background(), uploadID, time.Now().UTC()); err != nil {
		t.Fatalf("expire session: %v", err)
	}
	status, raw, _ = s.do(t, http.MethodPost, base+"/uploads/"+uploadID+"/part-urls", auth.Tokens.AccessToken, map[string]any{"partNumbers": []int{1}})
	expectError(t, status, raw, http.StatusGone, "upload_expired")
	status, raw, _ = s.do(t, http.MethodPost, base+"/uploads/"+uploadID+"/complete", auth.Tokens.AccessToken, map[string]any{
		"parts": []map[string]any{{"partNumber": 1, "etag": "e1"}, {"partNumber": 2, "etag": "e2"}},
	})
	expectError(t, status, raw, http.StatusGone, "upload_expired")
	status, raw, _ = s.do(t, http.MethodDelete, base+"/uploads/"+uploadID, auth.Tokens.AccessToken, nil)
	expectError(t, status, raw, http.StatusGone, "upload_expired")
}

func TestPendingMediaOnlyActivatesAfterOriginal(t *testing.T) {
	s := newTestServer(t, "dev", 100)
	auth := s.devLogin(t, "alice@example.com", "iPhone")
	base := "/v1/vaults/" + auth.Vault.ID
	meta := base64.StdEncoding.EncodeToString([]byte("meta"))
	status, raw, _ := s.do(t, http.MethodPost, base+"/media", auth.Tokens.AccessToken, map[string]any{"encryptedMeta": meta})
	if status != http.StatusCreated {
		t.Fatalf("create media: %d %s", status, raw)
	}
	mediaID := decodeMap(t, raw)["mediaId"].(string)

	// Thumb first: media stays pending and is not synced.
	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/uploads", auth.Tokens.AccessToken, map[string]any{
		"variant": "thumb", "sizeBytes": 5,
	})
	if status != http.StatusCreated {
		t.Fatalf("create thumb upload: %d %s", status, raw)
	}
	thumbUpload := decodeMap(t, raw)["uploadId"].(string)
	s.obj.HeadSize = 5
	status, raw, _ = s.do(t, http.MethodPost, base+"/uploads/"+thumbUpload+"/complete", auth.Tokens.AccessToken, map[string]any{
		"parts": []map[string]any{{"partNumber": 1, "etag": "e1"}},
	})
	if status != http.StatusOK || decodeMap(t, raw)["status"] != "pending" {
		t.Fatalf("thumb completion must keep pending media: %d %s", status, raw)
	}
	status, raw, _ = s.do(t, http.MethodGet, base+"/sync", auth.Tokens.AccessToken, nil)
	if status != http.StatusOK || len(decodeMap(t, raw)["changes"].([]any)) != 0 {
		t.Fatalf("pending media must not sync: %d %s", status, raw)
	}

	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/uploads", auth.Tokens.AccessToken, map[string]any{
		"variant": "original", "sizeBytes": 10,
	})
	if status != http.StatusCreated {
		t.Fatalf("create original upload: %d %s", status, raw)
	}
	originalUpload := decodeMap(t, raw)["uploadId"].(string)
	s.obj.HeadSize = 10
	status, raw, _ = s.do(t, http.MethodPost, base+"/uploads/"+originalUpload+"/complete", auth.Tokens.AccessToken, map[string]any{
		"parts": []map[string]any{{"partNumber": 1, "etag": "e1"}, {"partNumber": 2, "etag": "e2"}},
	})
	if status != http.StatusOK || decodeMap(t, raw)["status"] != "active" {
		t.Fatalf("original completion must activate media: %d %s", status, raw)
	}
	status, raw, _ = s.do(t, http.MethodGet, base+"/sync", auth.Tokens.AccessToken, nil)
	changes := decodeMap(t, raw)["changes"].([]any)
	if status != http.StatusOK || len(changes) != 1 {
		t.Fatalf("expected one change after activation: %d %s", status, raw)
	}
	if len(changes[0].(map[string]any)["variants"].([]any)) != 2 {
		t.Fatalf("activated media should include both variants: %s", raw)
	}
}

func TestDuplicateActiveUploadRejected(t *testing.T) {
	s := newTestServer(t, "dev", 100)
	auth := s.devLogin(t, "alice@example.com", "iPhone")
	base := "/v1/vaults/" + auth.Vault.ID
	meta := base64.StdEncoding.EncodeToString([]byte("meta"))
	status, raw, _ := s.do(t, http.MethodPost, base+"/media", auth.Tokens.AccessToken, map[string]any{"encryptedMeta": meta})
	if status != http.StatusCreated {
		t.Fatalf("create media: %d %s", status, raw)
	}
	mediaID := decodeMap(t, raw)["mediaId"].(string)
	body := map[string]any{"variant": "original", "sizeBytes": 10}
	status, _, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/uploads", auth.Tokens.AccessToken, body)
	if status != http.StatusCreated {
		t.Fatalf("first upload status %d", status)
	}
	status, raw, _ = s.do(t, http.MethodPost, base+"/media/"+mediaID+"/uploads", auth.Tokens.AccessToken, body)
	expectError(t, status, raw, http.StatusConflict, "upload_in_progress")
	if s.obj.AbortCalls != 1 {
		t.Fatalf("rejected duplicate should abort its multipart, got %d", s.obj.AbortCalls)
	}
}

func TestAccountDeleteAndRequestID(t *testing.T) {
	s := newTestServer(t, "dev", 100)
	auth := s.devLogin(t, "alice@example.com", "iPhone")
	status, raw, header := s.do(t, http.MethodDelete, "/v1/account", auth.Tokens.AccessToken, nil)
	if status != http.StatusAccepted {
		t.Fatalf("delete account status %d: %s", status, raw)
	}
	if header.Get("X-Request-ID") == "" {
		t.Fatal("missing request id")
	}
	status, raw, _ = s.do(t, http.MethodGet, "/v1/account", auth.Tokens.AccessToken, nil)
	expectError(t, status, raw, http.StatusUnauthorized, "unauthorized")
}
