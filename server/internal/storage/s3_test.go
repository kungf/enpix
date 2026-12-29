package storage

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"
)

func TestNewS3StoreRequiresOptions(t *testing.T) {
	if _, err := NewS3Store(Options{}); err == nil {
		t.Fatal("expected error for empty options")
	}
}

func integrationOptions(t *testing.T) Options {
	t.Helper()
	if os.Getenv("ENPIX_S3_INTEGRATION") != "1" {
		t.Skip("set ENPIX_S3_INTEGRATION=1 to run MinIO integration tests")
	}
	opts := Options{
		Endpoint:       os.Getenv("ENPIX_S3_ENDPOINT"),
		PublicEndpoint: os.Getenv("ENPIX_S3_PUBLIC_ENDPOINT"),
		Bucket:         os.Getenv("ENPIX_S3_BUCKET"),
		Region:         os.Getenv("ENPIX_S3_REGION"),
		AccessKey:      os.Getenv("ENPIX_S3_ACCESS_KEY"),
		SecretKey:      os.Getenv("ENPIX_S3_SECRET_KEY"),
	}
	if opts.Endpoint == "" {
		opts.Endpoint = "http://localhost:9000"
	}
	if opts.PublicEndpoint == "" {
		opts.PublicEndpoint = opts.Endpoint
	}
	if opts.Bucket == "" {
		opts.Bucket = "enpix-managed-test"
	}
	if opts.Region == "" {
		opts.Region = "us-east-1"
	}
	if opts.AccessKey == "" || opts.SecretKey == "" {
		t.Fatal("ENPIX_S3_ACCESS_KEY and ENPIX_S3_SECRET_KEY are required")
	}
	return opts
}

func TestS3StorePresignedMultipartRoundTrip(t *testing.T) {
	opts := integrationOptions(t)
	ctx := context.Background()
	store, err := NewS3Store(opts)
	if err != nil {
		t.Fatalf("new store: %v", err)
	}
	if err := store.EnsureBucket(ctx); err != nil {
		t.Fatalf("ensure bucket: %v", err)
	}

	key := "tests/" + strings.ReplaceAll(time.Now().Format("20060102T150405.000"), ".", "") + "/object.bin"
	uploadID, err := store.CreateMultipart(ctx, key)
	if err != nil {
		t.Fatalf("create multipart: %v", err)
	}
	part1 := bytes.Repeat([]byte("a"), 5*1024*1024)
	part2 := bytes.Repeat([]byte("b"), 1024)
	parts := [][]byte{part1, part2}
	completed := make([]CompletedPart, 0, len(parts))
	client := &http.Client{Timeout: 30 * time.Second}
	for i, data := range parts {
		url, _, err := store.PresignUploadPart(ctx, key, uploadID, i+1, 5*time.Minute)
		if err != nil {
			t.Fatalf("presign part %d: %v", i+1, err)
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodPut, url, bytes.NewReader(data))
		if err != nil {
			t.Fatalf("new put request: %v", err)
		}
		req.ContentLength = int64(len(data))
		resp, err := client.Do(req)
		if err != nil {
			t.Fatalf("put part %d: %v", i+1, err)
		}
		_ = resp.Body.Close()
		if resp.StatusCode/100 != 2 {
			t.Fatalf("put part %d status: %d", i+1, resp.StatusCode)
		}
		etag := resp.Header.Get("ETag")
		if etag == "" {
			t.Fatalf("missing ETag for part %d", i+1)
		}
		completed = append(completed, CompletedPart{PartNumber: i + 1, ETag: etag})
	}
	if err := store.CompleteMultipart(ctx, key, uploadID, completed); err != nil {
		t.Fatalf("complete multipart: %v", err)
	}
	info, err := store.HeadObject(ctx, key)
	if err != nil {
		t.Fatalf("head object: %v", err)
	}
	wantSize := int64(len(part1) + len(part2))
	if info.Size != wantSize || info.ETag == "" {
		t.Fatalf("unexpected object info: %+v want size %d", info, wantSize)
	}

	url, _, err := store.PresignGet(ctx, key, 5*time.Minute)
	if err != nil {
		t.Fatalf("presign get: %v", err)
	}
	resp, err := client.Get(url)
	if err != nil {
		t.Fatalf("get object: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("get status: %d", resp.StatusCode)
	}
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatalf("read body: %v", err)
	}
	if len(body) != int(wantSize) {
		t.Fatalf("body size %d want %d", len(body), wantSize)
	}

	if err := store.DeleteObject(ctx, key); err != nil {
		t.Fatalf("delete object: %v", err)
	}
	if _, err := store.HeadObject(ctx, key); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound after delete, got %v", err)
	}
}

func TestS3StoreAbortMultipart(t *testing.T) {
	opts := integrationOptions(t)
	ctx := context.Background()
	store, err := NewS3Store(opts)
	if err != nil {
		t.Fatalf("new store: %v", err)
	}
	if err := store.EnsureBucket(ctx); err != nil {
		t.Fatalf("ensure bucket: %v", err)
	}
	key := "tests/abort-" + strings.ReplaceAll(time.Now().Format("20060102T150405.000"), ".", "")
	uploadID, err := store.CreateMultipart(ctx, key)
	if err != nil {
		t.Fatalf("create multipart: %v", err)
	}
	if err := store.AbortMultipart(ctx, key, uploadID); err != nil {
		t.Fatalf("abort multipart: %v", err)
	}
	// Aborting an already-aborted upload is idempotent for our adapter.
	if err := store.AbortMultipart(ctx, key, uploadID); err != nil {
		t.Fatalf("abort multipart twice: %v", err)
	}
}
