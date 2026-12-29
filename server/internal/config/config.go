package config

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
)

const (
	defaultQuotaBytes   = int64(5) * 1024 * 1024 * 1024
	defaultPartSize     = int64(8) * 1024 * 1024
	defaultMaxUpload    = int64(5) * 1024 * 1024 * 1024
	defaultKeystoreMax  = 64 * 1024
	defaultMaxParts     = 10000
	defaultPresignParts = 64
)

type S3Config struct {
	Endpoint       string
	PublicEndpoint string
	Bucket         string
	Region         string
	AccessKey      string
	SecretKey      string
}

type Config struct {
	Env             string
	ListenAddr      string
	DBPath          string
	Region          string
	Plan            string
	QuotaBytes      int64
	AccessTokenTTL  time.Duration
	RefreshTokenTTL time.Duration
	PresignTTL      time.Duration
	UploadTTL       time.Duration
	TrashRetention  time.Duration
	JobInterval     time.Duration
	PartSize        int64
	MaxUploadBytes  int64
	MaxParts        int
	MaxPresignParts int
	KeystoreMax     int
	S3              S3Config
}

func Load() (Config, error) {
	cfg := Config{
		Env:             getEnv("ENPIX_ENV", "production"),
		ListenAddr:      getEnv("ENPIX_LISTEN", ":8080"),
		DBPath:          getEnv("ENPIX_DB_PATH", "enpix.db"),
		Region:          getEnv("ENPIX_REGION", "local"),
		Plan:            getEnv("ENPIX_PLAN", "free"),
		QuotaBytes:      getInt64("ENPIX_QUOTA_BYTES", defaultQuotaBytes),
		AccessTokenTTL:  getDuration("ENPIX_ACCESS_TOKEN_TTL", time.Hour),
		RefreshTokenTTL: getDuration("ENPIX_REFRESH_TOKEN_TTL", 30*24*time.Hour),
		PresignTTL:      getDuration("ENPIX_PRESIGN_TTL", 15*time.Minute),
		UploadTTL:       getDuration("ENPIX_UPLOAD_TTL", 24*time.Hour),
		TrashRetention:  getDuration("ENPIX_TRASH_RETENTION", 30*24*time.Hour),
		JobInterval:     getDuration("ENPIX_JOB_INTERVAL", time.Minute),
		PartSize:        getInt64("ENPIX_PART_SIZE", defaultPartSize),
		MaxUploadBytes:  getInt64("ENPIX_MAX_UPLOAD_BYTES", defaultMaxUpload),
		MaxParts:        int(getInt64("ENPIX_MAX_PARTS", defaultMaxParts)),
		MaxPresignParts: int(getInt64("ENPIX_MAX_PRESIGN_PARTS", defaultPresignParts)),
		KeystoreMax:     int(getInt64("ENPIX_KEYSTORE_MAX_BYTES", defaultKeystoreMax)),
	}
	cfg.S3 = S3Config{
		Endpoint:       strings.TrimRight(getEnv("ENPIX_S3_ENDPOINT", "http://localhost:9000"), "/"),
		PublicEndpoint: strings.TrimRight(getEnv("ENPIX_S3_PUBLIC_ENDPOINT", ""), "/"),
		Bucket:         getEnv("ENPIX_S3_BUCKET", "enpix"),
		Region:         getEnv("ENPIX_S3_REGION", "us-east-1"),
		AccessKey:      os.Getenv("ENPIX_S3_ACCESS_KEY"),
		SecretKey:      os.Getenv("ENPIX_S3_SECRET_KEY"),
	}
	if cfg.S3.PublicEndpoint == "" {
		cfg.S3.PublicEndpoint = cfg.S3.Endpoint
	}
	if err := cfg.Validate(); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

func (c Config) Validate() error {
	switch c.Env {
	case "dev", "production":
	default:
		return fmt.Errorf("invalid ENPIX_ENV %q", c.Env)
	}
	if c.ListenAddr == "" || c.DBPath == "" || c.Region == "" || c.Plan == "" {
		return errors.New("listen, db path, region, plan are required")
	}
	if c.QuotaBytes <= 0 || c.PartSize <= 0 || c.MaxUploadBytes <= 0 || c.MaxParts <= 0 || c.MaxPresignParts <= 0 || c.KeystoreMax <= 0 {
		return errors.New("size limits must be positive")
	}
	if c.AccessTokenTTL <= 0 || c.RefreshTokenTTL <= 0 || c.PresignTTL <= 0 || c.UploadTTL <= 0 || c.TrashRetention <= 0 || c.JobInterval <= 0 {
		return errors.New("durations must be positive")
	}
	if c.PartSize > c.MaxUploadBytes {
		return errors.New("part size exceeds max upload size")
	}
	if c.S3.Endpoint == "" || c.S3.PublicEndpoint == "" || c.S3.Bucket == "" || c.S3.Region == "" {
		return errors.New("s3 endpoint, public endpoint, bucket and region are required")
	}
	if c.S3.AccessKey == "" || c.S3.SecretKey == "" {
		return errors.New("ENPIX_S3_ACCESS_KEY and ENPIX_S3_SECRET_KEY are required")
	}
	return nil
}

func getEnv(key, def string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return def
}

func getInt64(key string, def int64) int64 {
	v := strings.TrimSpace(os.Getenv(key))
	if v == "" {
		return def
	}
	n, err := strconv.ParseInt(v, 10, 64)
	if err != nil {
		return def
	}
	return n
}

func getDuration(key string, def time.Duration) time.Duration {
	v := strings.TrimSpace(os.Getenv(key))
	if v == "" {
		return def
	}
	d, err := time.ParseDuration(v)
	if err != nil {
		return def
	}
	return d
}
