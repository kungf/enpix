package storage

import (
	"context"
	"errors"
	"time"
)

var ErrNotFound = errors.New("object not found")

type ObjectInfo struct {
	Size int64
	ETag string
}

type CompletedPart struct {
	PartNumber int
	ETag       string
}

type ObjectStore interface {
	CreateMultipart(ctx context.Context, key string) (uploadID string, err error)
	PresignUploadPart(ctx context.Context, key, uploadID string, partNumber int, expires time.Duration) (url string, expiresAt time.Time, err error)
	CompleteMultipart(ctx context.Context, key, uploadID string, parts []CompletedPart) error
	AbortMultipart(ctx context.Context, key, uploadID string) error
	HeadObject(ctx context.Context, key string) (ObjectInfo, error)
	DeleteObject(ctx context.Context, key string) error
	PresignGet(ctx context.Context, key string, expires time.Duration) (url string, expiresAt time.Time, err error)
}

type Options struct {
	Endpoint       string
	PublicEndpoint string
	Bucket         string
	Region         string
	AccessKey      string
	SecretKey      string
}
