package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"
)

const usage = `enpixctl — Enpix Media Protocol 调试工具

Usage:
  enpixctl smoke [--base http://localhost:8080] [--email smoke-<ts>@example.com]
`

func main() {
	if len(os.Args) < 2 || os.Args[1] != "smoke" {
		fmt.Fprint(os.Stderr, usage)
		os.Exit(2)
	}
	fs := flag.NewFlagSet("smoke", flag.ExitOnError)
	base := fs.String("base", "http://localhost:8080", "gateway base URL")
	email := fs.String("email", fmt.Sprintf("smoke-%d@example.com", time.Now().UnixNano()), "dev login email")
	name := fs.String("name", "Smoke Test", "account name")
	_ = fs.Parse(os.Args[2:])
	if err := runSmoke(context.Background(), *base, *email, *name); err != nil {
		fmt.Fprintln(os.Stderr, "smoke failed:", err)
		os.Exit(1)
	}
	fmt.Println("smoke: PASS")
}

type apiClient struct {
	base  string
	token string
	http  *http.Client
}

func (c *apiClient) do(ctx context.Context, method, path string, body any) (int, []byte, http.Header, error) {
	var rdr io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return 0, nil, nil, err
		}
		rdr = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.base+path, rdr)
	if err != nil {
		return 0, nil, nil, err
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if c.token != "" {
		req.Header.Set("Authorization", "Bearer "+c.token)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return 0, nil, nil, err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		return resp.StatusCode, nil, resp.Header, err
	}
	return resp.StatusCode, raw, resp.Header, nil
}

func (c *apiClient) mustJSON(ctx context.Context, method, path string, body any, want int, out any) error {
	status, raw, _, err := c.do(ctx, method, path, body)
	if err != nil {
		return fmt.Errorf("%s %s: %w", method, path, err)
	}
	if status != want {
		return fmt.Errorf("%s %s: status %d want %d body=%s", method, path, status, want, strings.TrimSpace(string(raw)))
	}
	if out != nil && len(raw) > 0 {
		if err := json.Unmarshal(raw, out); err != nil {
			return fmt.Errorf("%s %s decode: %w body=%s", method, path, err, raw)
		}
	}
	return nil
}

type authResponse struct {
	Account struct {
		ID string `json:"id"`
	} `json:"account"`
	Vault struct {
		ID string `json:"id"`
	} `json:"vault"`
	Tokens struct {
		AccessToken string `json:"accessToken"`
	} `json:"tokens"`
}

type mediaResponse struct {
	MediaID string `json:"mediaId"`
	Status  string `json:"status"`
	Version int    `json:"version"`
}

type uploadResponse struct {
	UploadID  string `json:"uploadId"`
	PartSize  int64  `json:"partSize"`
	PartCount int    `json:"partCount"`
}

type partURLResponse struct {
	PartNumber int    `json:"partNumber"`
	URL        string `json:"url"`
}

type completedPart struct {
	PartNumber int    `json:"partNumber"`
	ETag       string `json:"etag"`
}

func runSmoke(ctx context.Context, base, email, name string) error {
	client := &apiClient{base: strings.TrimRight(base, "/"), http: &http.Client{Timeout: 60 * time.Second}}

	// 1. Health.
	status, raw, _, err := client.do(ctx, http.MethodGet, "/healthz", nil)
	if err != nil {
		return fmt.Errorf("health: %w", err)
	}
	if status != http.StatusOK {
		return fmt.Errorf("health: status %d body=%s", status, raw)
	}

	// 2. Dev login.
	var auth authResponse
	if err := client.mustJSON(ctx, http.MethodPost, "/v1/auth/dev", map[string]any{
		"email": email, "name": name,
		"device": map[string]any{"name": "enpixctl", "platform": "cli"},
	}, http.StatusOK, &auth); err != nil {
		return err
	}
	if auth.Tokens.AccessToken == "" || auth.Vault.ID == "" {
		return errors.New("login response missing token or vault")
	}
	client.token = auth.Tokens.AccessToken
	baseVault := "/v1/vaults/" + auth.Vault.ID
	fmt.Println("1/8 logged in, vault", auth.Vault.ID)

	// 3. Keystore.
	status, _, _, err = client.do(ctx, http.MethodGet, baseVault+"/keystore", nil)
	if err != nil {
		return err
	}
	if status != http.StatusNotFound {
		return fmt.Errorf("keystore initial get: status %d want 404", status)
	}
	payload := base64.StdEncoding.EncodeToString([]byte(`{"v":1,"vault_id":"smoke"}`))
	var ksPut struct {
		Version int `json:"version"`
	}
	if err := client.mustJSON(ctx, http.MethodPut, baseVault+"/keystore", map[string]any{
		"baseVersion": 0, "payloadBase64": payload,
	}, http.StatusOK, &ksPut); err != nil {
		return err
	}
	if ksPut.Version != 1 {
		return fmt.Errorf("keystore version %d want 1", ksPut.Version)
	}
	fmt.Println("2/8 keystore v1 stored")

	var initialUsage struct {
		UsedBytes int64 `json:"usedBytes"`
	}
	if err := client.mustJSON(ctx, http.MethodGet, "/v1/account/usage", nil, http.StatusOK, &initialUsage); err != nil {
		return err
	}

	// 4. Create media.
	meta := base64.StdEncoding.EncodeToString([]byte("smoke-meta"))
	var media mediaResponse
	if err := client.mustJSON(ctx, http.MethodPost, baseVault+"/media", map[string]any{
		"encryptedMeta": meta, "clientRef": "smoke-ref",
	}, http.StatusCreated, &media); err != nil {
		return err
	}
	fmt.Println("3/8 media created", media.MediaID)

	// 5. Upload original via presigned multipart (9MiB so default 8MiB part size yields 2 parts).
	const smokeSize = 9 * 1024 * 1024
	pattern := []byte("enpix-smoke-ciphertext-")
	data := bytes.Repeat(pattern, smokeSize/len(pattern)+1)[:smokeSize]
	var upload uploadResponse
	if err := client.mustJSON(ctx, http.MethodPost, baseVault+"/media/"+media.MediaID+"/uploads", map[string]any{
		"variant": "original", "sizeBytes": len(data),
	}, http.StatusCreated, &upload); err != nil {
		return err
	}
	urlByPart := make(map[int]string, upload.PartCount)
	for i := 1; i <= upload.PartCount; i++ {
		var partURLs struct {
			URLs []partURLResponse `json:"urls"`
		}
		if err := client.mustJSON(ctx, http.MethodPost, baseVault+"/uploads/"+upload.UploadID+"/part-urls", map[string]any{
			"partNumbers": []int{i},
		}, http.StatusOK, &partURLs); err != nil {
			return err
		}
		if len(partURLs.URLs) != 1 {
			return fmt.Errorf("expected one url for part %d, got %d", i, len(partURLs.URLs))
		}
		urlByPart[i] = partURLs.URLs[0].URL
	}
	parts := make([]completedPart, 0, upload.PartCount)
	for i := 1; i <= upload.PartCount; i++ {
		start := int64(i-1) * upload.PartSize
		end := start + upload.PartSize
		if end > int64(len(data)) {
			end = int64(len(data))
		}
		chunk := data[start:end]
		req, err := http.NewRequestWithContext(ctx, http.MethodPut, urlByPart[i], bytes.NewReader(chunk))
		if err != nil {
			return err
		}
		req.ContentLength = int64(len(chunk))
		resp, err := client.http.Do(req)
		if err != nil {
			return fmt.Errorf("upload part %d: %w", i, err)
		}
		body, _ := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		if resp.StatusCode/100 != 2 {
			return fmt.Errorf("upload part %d: status %d body=%s", i, resp.StatusCode, body)
		}
		etag := resp.Header.Get("ETag")
		if etag == "" {
			return fmt.Errorf("upload part %d: missing ETag", i)
		}
		parts = append(parts, completedPart{PartNumber: i, ETag: etag})
	}
	var completed mediaResponse
	if upload.PartCount < 2 {
		return fmt.Errorf("smoke expected multipart upload, got partCount=%d (partSize=%d)", upload.PartCount, upload.PartSize)
	}
	reversed := make([]completedPart, 0, len(parts))
	for i := len(parts) - 1; i >= 0; i-- {
		reversed = append(reversed, parts[i])
	}
	if err := client.mustJSON(ctx, http.MethodPost, baseVault+"/uploads/"+upload.UploadID+"/complete", map[string]any{
		"parts": reversed,
	}, http.StatusOK, &completed); err != nil {
		return err
	}
	if completed.Status != "active" {
		return fmt.Errorf("media status %q want active", completed.Status)
	}
	fmt.Println("4/8 multipart upload completed")

	// 6. Usage + sync.
	var usage struct {
		UsedBytes int64 `json:"usedBytes"`
	}
	if err := client.mustJSON(ctx, http.MethodGet, "/v1/account/usage", nil, http.StatusOK, &usage); err != nil {
		return err
	}
	if usage.UsedBytes < int64(len(data)) {
		return fmt.Errorf("usage usedBytes=%d want >= %d", usage.UsedBytes, len(data))
	}
	var syncResp struct {
		Changes    []json.RawMessage `json:"changes"`
		NextCursor string            `json:"nextCursor"`
	}
	if err := client.mustJSON(ctx, http.MethodGet, baseVault+"/sync", nil, http.StatusOK, &syncResp); err != nil {
		return err
	}
	found := false
	for _, change := range syncResp.Changes {
		var item struct {
			MediaID string `json:"mediaId"`
			Op      string `json:"op"`
		}
		if json.Unmarshal(change, &item) == nil && item.MediaID == media.MediaID && item.Op == "upsert" {
			found = true
		}
	}
	if !found {
		return errors.New("sync did not return uploaded media")
	}
	fmt.Println("5/8 usage and sync verified")

	// 7. Download via presigned GET.
	var urlsResp struct {
		URLs []struct {
			URL string `json:"url"`
		} `json:"urls"`
	}
	if err := client.mustJSON(ctx, http.MethodPost, baseVault+"/urls", map[string]any{
		"items": []map[string]any{{"mediaId": media.MediaID, "variant": "original"}},
	}, http.StatusOK, &urlsResp); err != nil {
		return err
	}
	if len(urlsResp.URLs) != 1 {
		return fmt.Errorf("expected one download url, got %d", len(urlsResp.URLs))
	}
	resp, err := client.http.Get(urlsResp.URLs[0].URL)
	if err != nil {
		return fmt.Errorf("download object: %w", err)
	}
	downloaded, err := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if err != nil {
		return err
	}
	if resp.StatusCode != http.StatusOK || !bytes.Equal(downloaded, data) {
		return fmt.Errorf("downloaded object mismatch: status=%d len=%d want=%d", resp.StatusCode, len(downloaded), len(data))
	}
	fmt.Println("6/8 presigned download verified")

	// 8. Trash, restore, delete.
	if err := client.mustJSON(ctx, http.MethodPost, baseVault+"/media/"+media.MediaID+"/trash", nil, http.StatusOK, nil); err != nil {
		return err
	}
	if err := client.mustJSON(ctx, http.MethodPost, baseVault+"/media/"+media.MediaID+"/restore", nil, http.StatusOK, nil); err != nil {
		return err
	}
	if err := client.mustJSON(ctx, http.MethodPost, baseVault+"/media/"+media.MediaID+"/trash", nil, http.StatusOK, nil); err != nil {
		return err
	}
	fmt.Println("7/8 trash and restore verified")
	status, raw, _, err = client.do(ctx, http.MethodDelete, baseVault+"/media/"+media.MediaID, nil)
	if err != nil {
		return err
	}
	if status != http.StatusNoContent {
		return fmt.Errorf("delete media: status %d body=%s", status, raw)
	}
	if err := client.mustJSON(ctx, http.MethodGet, "/v1/account/usage", nil, http.StatusOK, &usage); err != nil {
		return err
	}
	if usage.UsedBytes != initialUsage.UsedBytes {
		return fmt.Errorf("usage after delete usedBytes=%d want initial %d", usage.UsedBytes, initialUsage.UsedBytes)
	}
	fmt.Println("8/8 delete and quota release verified")
	return nil
}
