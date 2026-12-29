package httpapi

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"time"

	"enpix/server/internal/config"
	"enpix/server/internal/storage"
	"enpix/server/internal/store"
)

type Server struct {
	cfg     config.Config
	store   *store.Store
	storage storage.ObjectStore
}

func New(cfg config.Config, st *store.Store, obj storage.ObjectStore) *Server {
	return &Server{cfg: cfg, store: st, storage: obj}
}

func (s *Server) now() time.Time {
	return time.Now().UTC()
}

type requestContextKey string

const requestIDContextKey requestContextKey = "requestId"

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", s.handleHealth)
	mux.HandleFunc("POST /v1/auth/dev", s.handleDevLogin)
	mux.HandleFunc("POST /v1/auth/refresh", s.handleRefresh)
	mux.HandleFunc("POST /v1/auth/logout", s.auth(s.handleLogout))
	mux.HandleFunc("GET /v1/account", s.auth(s.handleGetAccount))
	mux.HandleFunc("GET /v1/account/usage", s.auth(s.handleGetUsage))
	mux.HandleFunc("DELETE /v1/account", s.auth(s.handleDeleteAccount))
	mux.HandleFunc("GET /v1/devices", s.auth(s.handleListDevices))
	mux.HandleFunc("DELETE /v1/devices/{deviceId}", s.auth(s.handleDeleteDevice))
	mux.HandleFunc("GET /v1/vaults", s.auth(s.handleListVaults))
	mux.HandleFunc("GET /v1/vaults/{vaultId}/keystore", s.auth(s.handleGetKeystore))
	mux.HandleFunc("PUT /v1/vaults/{vaultId}/keystore", s.auth(s.handlePutKeystore))
	mux.HandleFunc("POST /v1/vaults/{vaultId}/media", s.auth(s.handleCreateMedia))
	mux.HandleFunc("GET /v1/vaults/{vaultId}/sync", s.auth(s.handleSync))
	mux.HandleFunc("POST /v1/vaults/{vaultId}/urls", s.auth(s.handleDownloadURLs))
	mux.HandleFunc("POST /v1/vaults/{vaultId}/media/{mediaId}/trash", s.auth(s.handleTrashMedia))
	mux.HandleFunc("POST /v1/vaults/{vaultId}/media/{mediaId}/restore", s.auth(s.handleRestoreMedia))
	mux.HandleFunc("DELETE /v1/vaults/{vaultId}/media/{mediaId}", s.auth(s.handleDeleteMedia))
	mux.HandleFunc("POST /v1/vaults/{vaultId}/media/{mediaId}/uploads", s.auth(s.handleCreateUpload))
	mux.HandleFunc("POST /v1/vaults/{vaultId}/uploads/{uploadId}/part-urls", s.auth(s.handlePartURLs))
	mux.HandleFunc("POST /v1/vaults/{vaultId}/uploads/{uploadId}/complete", s.auth(s.handleCompleteUpload))
	mux.HandleFunc("DELETE /v1/vaults/{vaultId}/uploads/{uploadId}", s.auth(s.handleAbortUpload))
	return requestIDMiddleware(recoverMiddleware(mux))
}

func requestIDMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id := store.NewID()
		if incoming := r.Header.Get("X-Request-ID"); incoming != "" && len(incoming) <= 128 {
			id = incoming
		}
		w.Header().Set("X-Request-ID", id)
		ctx := context.WithValue(r.Context(), requestIDContextKey, id)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

func recoverMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() {
			if rec := recover(); rec != nil {
				slog.Error("http handler panic", "requestId", requestIDFrom(r), "panic", rec)
				writeError(w, r, http.StatusInternalServerError, "internal_error", "internal server error")
			}
		}()
		next.ServeHTTP(w, r)
	})
}

func requestIDFrom(r *http.Request) string {
	if r == nil {
		return ""
	}
	if id, ok := r.Context().Value(requestIDContextKey).(string); ok {
		return id
	}
	return ""
}

type errorEnvelope struct {
	Error errorBody `json:"error"`
}

type errorBody struct {
	Code      string `json:"code"`
	Message   string `json:"message"`
	RequestID string `json:"requestId"`
}

func writeError(w http.ResponseWriter, r *http.Request, status int, code, message string) {
	if status >= 500 {
		slog.Error("http request failed", "requestId", requestIDFrom(r), "code", code, "status", status)
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(errorEnvelope{Error: errorBody{
		Code: code, Message: message, RequestID: requestIDFrom(r),
	}})
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Pragma", "no-cache")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func logStorageError(r *http.Request, op string, err error, attrs ...any) {
	args := []any{"requestId", requestIDFrom(r), "op", op, "error", err}
	args = append(args, attrs...)
	slog.Error("storage operation failed", args...)
}

func decodeJSON(r *http.Request, dst any) error {
	defer r.Body.Close()
	limited := http.MaxBytesReader(nil, r.Body, 1<<20)
	dec := json.NewDecoder(limited)
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return err
	}
	var trailing any
	if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
		if err == nil {
			return errors.New("multiple json values")
		}
		return err
	}
	return nil
}

func writeStoreError(w http.ResponseWriter, r *http.Request, err error, notFoundCode string) {
	switch {
	case errors.Is(err, store.ErrNotFound):
		if notFoundCode == "" {
			notFoundCode = "not_found"
		}
		writeError(w, r, http.StatusNotFound, notFoundCode, "resource not found")
	case errors.Is(err, store.ErrValidation):
		writeError(w, r, http.StatusBadRequest, "invalid_request", "invalid request")
	case errors.Is(err, store.ErrConflict):
		writeError(w, r, http.StatusConflict, "conflict", "conflict")
	case errors.Is(err, store.ErrQuotaExceeded):
		writeError(w, r, http.StatusForbidden, "quota_exceeded", "storage quota exceeded")
	case errors.Is(err, store.ErrVariantExists):
		writeError(w, r, http.StatusConflict, "variant_exists", "variant already exists")
	case errors.Is(err, store.ErrUploadInProgress):
		writeError(w, r, http.StatusConflict, "upload_in_progress", "media has an active upload")
	case errors.Is(err, store.ErrInvalidState):
		writeError(w, r, http.StatusConflict, "invalid_state", "invalid state")
	default:
		slog.Error("store error", "requestId", requestIDFrom(r), "error", err)
		writeError(w, r, http.StatusInternalServerError, "internal_error", "internal server error")
	}
}

type authFunc func(http.ResponseWriter, *http.Request, store.AuthInfo)

func (s *Server) auth(next authFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		token, ok := bearerToken(r)
		if !ok {
			writeError(w, r, http.StatusUnauthorized, "unauthorized", "missing bearer token")
			return
		}
		info, err := s.store.GetAuth(r.Context(), hashToken(token))
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, r, http.StatusUnauthorized, "unauthorized", "invalid or expired token")
			return
		}
		if err != nil {
			slog.Error("get auth", "requestId", requestIDFrom(r), "error", err)
			writeError(w, r, http.StatusInternalServerError, "internal_error", "internal server error")
			return
		}
		next(w, r, info)
	}
}

func hashToken(raw string) string {
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:])
}

func newToken() (raw, hash string, err error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", "", err
	}
	raw = base64.RawURLEncoding.EncodeToString(b)
	return raw, hashToken(raw), nil
}

func bearerToken(r *http.Request) (string, bool) {
	header := r.Header.Get("Authorization")
	const prefix = "Bearer "
	if len(header) <= len(prefix) || header[:len(prefix)] != prefix {
		return "", false
	}
	token := header[len(prefix):]
	return token, token != ""
}

func apiTime(t time.Time) string {
	return t.UTC().Format(time.RFC3339Nano)
}
