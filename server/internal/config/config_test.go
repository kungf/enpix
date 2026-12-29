package config

import (
	"strings"
	"testing"
	"time"
)

func validConfig() Config {
	return Config{
		Env: "dev", ListenAddr: ":8080", DBPath: "test.db", Region: "local", Plan: "free",
		QuotaBytes: 100, AccessTokenTTL: time.Hour, RefreshTokenTTL: 24 * time.Hour,
		PresignTTL: 15 * time.Minute, UploadTTL: time.Hour, TrashRetention: 24 * time.Hour,
		JobInterval: time.Minute, PartSize: 8, MaxUploadBytes: 100, MaxParts: 10,
		MaxPresignParts: 4, KeystoreMax: 1024,
		S3: S3Config{Endpoint: "http://localhost:9000", PublicEndpoint: "http://localhost:9000",
			Bucket: "enpix", Region: "us-east-1", AccessKey: "ak", SecretKey: "sk"},
	}
}

func TestValidateAcceptsValidConfig(t *testing.T) {
	if err := validConfig().Validate(); err != nil {
		t.Fatalf("expected valid config, got %v", err)
	}
}

func TestValidateRejectsMissingS3Credentials(t *testing.T) {
	cfg := validConfig()
	cfg.S3.SecretKey = ""
	err := cfg.Validate()
	if err == nil || !strings.Contains(err.Error(), "ENPIX_S3_ACCESS_KEY") {
		t.Fatalf("expected s3 credential error, got %v", err)
	}
}

func TestLoadDefaultsToProduction(t *testing.T) {
	t.Setenv("ENPIX_ENV", "")
	t.Setenv("ENPIX_S3_ACCESS_KEY", "ak")
	t.Setenv("ENPIX_S3_SECRET_KEY", "sk")
	cfg, err := Load()
	if err != nil {
		t.Fatalf("load defaults: %v", err)
	}
	if cfg.Env != "production" {
		t.Fatalf("expected production default, got %q", cfg.Env)
	}
}

func TestValidateRejectsBadDurationsAndSizes(t *testing.T) {
	cfg := validConfig()
	cfg.PartSize = cfg.MaxUploadBytes + 1
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected part size error")
	}
	cfg = validConfig()
	cfg.AccessTokenTTL = 0
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected duration error")
	}
	cfg = validConfig()
	cfg.Env = "staging"
	if err := cfg.Validate(); err == nil {
		t.Fatal("expected env error")
	}
}
