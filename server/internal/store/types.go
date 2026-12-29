package store

import (
	"encoding/json"
	"time"
)

type Account struct {
	ID            string
	Email         string
	Name          string
	Region        string
	Plan          string
	QuotaBytes    int64
	UsedBytes     int64
	ReservedBytes int64
	Status        string
	CreatedAt     string
	UpdatedAt     string
	DeletedAt     *string
}

type Device struct {
	ID         string
	AccountID  string
	Name       string
	Platform   string
	CreatedAt  string
	LastSeenAt string
	RevokedAt  *string
}

type Session struct {
	ID               string
	AccountID        string
	DeviceID         string
	AccessExpiresAt  string
	RefreshExpiresAt string
	CreatedAt        string
}

type AuthInfo struct {
	AccountID string
	DeviceID  string
	SessionID string
}

type Vault struct {
	ID        string
	AccountID string
	Name      string
	CreatedAt string
}

type KeystoreVersion struct {
	Version   int
	VaultID   string
	Payload   []byte
	UpdatedAt string
}

type Media struct {
	ID            string
	VaultID       string
	AccountID     string
	Version       int
	Status        string
	EncryptedMeta []byte
	ClientRef     string
	SizeBytes     int64
	CreatedAt     string
	UpdatedAt     string
	TrashedAt     *string
	PurgeAfter    *string
	Variants      []MediaVariant
}

type MediaVariant struct {
	Variant   string
	ObjectKey string
	SizeBytes int64
	ETag      string
	UpdatedAt string
}

type MediaVariantView struct {
	Variant   string `json:"variant"`
	SizeBytes int64  `json:"sizeBytes"`
}

type MediaView struct {
	MediaID       string             `json:"mediaId"`
	Version       int                `json:"version"`
	Status        string             `json:"status"`
	EncryptedMeta string             `json:"encryptedMeta"`
	SizeBytes     int64              `json:"sizeBytes"`
	Variants      []MediaVariantView `json:"variants"`
	CreatedAt     string             `json:"createdAt"`
	UpdatedAt     string             `json:"updatedAt"`
	TrashedAt     *string            `json:"trashedAt,omitempty"`
	PurgeAfter    *string            `json:"purgeAfter,omitempty"`
	DeletedAt     *string            `json:"deletedAt,omitempty"`
}

type MediaChange struct {
	Op string `json:"op"`
	MediaView
}

type Change struct {
	Seq      int64
	Snapshot json.RawMessage
}

type UploadSession struct {
	ID              string
	AccountID       string
	VaultID         string
	MediaID         string
	Variant         string
	ObjectKey       string
	Status          string
	ExpectedSize    int64
	ReservedBytes   int64
	BackendUploadID string
	PartSize        int
	PartCount       int
	ExpiresAt       string
	CreatedAt       string
	UpdatedAt       string
	CompletedAt     *string
}

type UploadSessionInput struct {
	ID              string
	AccountID       string
	VaultID         string
	MediaID         string
	Variant         string
	ObjectKey       string
	BackendUploadID string
	ExpectedSize    int64
	PartSize        int
	PartCount       int
	ExpiresAt       time.Time
}
