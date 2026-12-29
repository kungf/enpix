package httpapi

import (
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"sort"
	"time"

	"enpix/server/internal/storage"
	"enpix/server/internal/store"
)

type uploadSessionResponse struct {
	UploadID  string `json:"uploadId"`
	PartSize  int64  `json:"partSize"`
	PartCount int    `json:"partCount"`
	ExpiresAt string `json:"expiresAt"`
}

type partURLResponse struct {
	PartNumber int    `json:"partNumber"`
	URL        string `json:"url"`
	ExpiresAt  string `json:"expiresAt"`
}

type completedPartInput struct {
	PartNumber int    `json:"partNumber"`
	ETag       string `json:"etag"`
}

func (s *Server) handleCreateUpload(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	var req struct {
		Variant   string `json:"variant"`
		SizeBytes int64  `json:"sizeBytes"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "invalid json body")
		return
	}
	if !validVariant(req.Variant) || req.SizeBytes <= 0 || req.SizeBytes > s.cfg.MaxUploadBytes {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "invalid variant or sizeBytes")
		return
	}
	partCount64 := (req.SizeBytes + s.cfg.PartSize - 1) / s.cfg.PartSize
	if partCount64 <= 0 || partCount64 > int64(s.cfg.MaxParts) {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "too many upload parts")
		return
	}
	vaultID := r.PathValue("vaultId")
	mediaID := r.PathValue("mediaId")
	media, err := s.store.GetMedia(r.Context(), auth.AccountID, vaultID, mediaID)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	if media.Status != "pending" && media.Status != "active" {
		writeError(w, r, http.StatusConflict, "invalid_state", "media is not uploadable")
		return
	}
	for _, v := range media.Variants {
		if v.Variant == req.Variant {
			writeError(w, r, http.StatusConflict, "variant_exists", "variant already exists")
			return
		}
	}

	uploadID := store.NewID()
	objectKey := fmt.Sprintf("accounts/%s/vaults/%s/media/%s/%s/%s",
		auth.AccountID, vaultID, mediaID, req.Variant, uploadID)
	backendUploadID, err := s.storage.CreateMultipart(r.Context(), objectKey)
	if err != nil {
		logStorageError(r, "create_multipart", err, "mediaId", mediaID, "variant", req.Variant)
		writeError(w, r, http.StatusBadGateway, "storage_error", "failed to create multipart upload")
		return
	}
	expiresAt := s.now().Add(s.cfg.UploadTTL)
	sess, err := s.store.CreateUploadSession(r.Context(), store.UploadSessionInput{
		ID: uploadID, AccountID: auth.AccountID, VaultID: vaultID, MediaID: mediaID,
		Variant: req.Variant, ObjectKey: objectKey, BackendUploadID: backendUploadID,
		ExpectedSize: req.SizeBytes, PartSize: int(s.cfg.PartSize), PartCount: int(partCount64),
		ExpiresAt: expiresAt,
	})
	if err != nil {
		if abortErr := s.storage.AbortMultipart(r.Context(), objectKey, backendUploadID); abortErr != nil {
			slog.Error("abort multipart after reserve failure", "requestId", requestIDFrom(r), "uploadId", uploadID, "error", abortErr)
		}
		writeStoreError(w, r, err, "")
		return
	}
	writeJSON(w, http.StatusCreated, uploadSessionResponse{
		UploadID: sess.ID, PartSize: int64(sess.PartSize), PartCount: sess.PartCount, ExpiresAt: apiTime(expiresAt),
	})
}

func (s *Server) handlePartURLs(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	var req struct {
		PartNumbers []int `json:"partNumbers"`
	}
	if err := decodeJSON(r, &req); err != nil || len(req.PartNumbers) == 0 || len(req.PartNumbers) > s.cfg.MaxPresignParts {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "invalid partNumbers")
		return
	}
	vaultID := r.PathValue("vaultId")
	uploadID := r.PathValue("uploadId")
	sess, err := s.store.GetUploadSession(r.Context(), auth.AccountID, vaultID, uploadID)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	if sess.Status == "expired" {
		writeError(w, r, http.StatusGone, "upload_expired", "upload session expired")
		return
	}
	if sess.Status != "active" {
		writeError(w, r, http.StatusConflict, "upload_not_active", "upload session is not active")
		return
	}
	sessionExpiry, err := time.Parse(time.RFC3339Nano, sess.ExpiresAt)
	if err != nil {
		writeError(w, r, http.StatusInternalServerError, "internal_error", "invalid upload expiry")
		return
	}
	now := s.now()
	if !now.Before(sessionExpiry) {
		writeError(w, r, http.StatusGone, "upload_expired", "upload session expired")
		return
	}
	ttl := s.cfg.PresignTTL
	if remaining := sessionExpiry.Sub(now); remaining < ttl {
		ttl = remaining
	}
	if ttl <= 0 {
		writeError(w, r, http.StatusGone, "upload_expired", "upload session expired")
		return
	}
	seen := make(map[int]bool, len(req.PartNumbers))
	for _, n := range req.PartNumbers {
		if n < 1 || n > sess.PartCount || seen[n] {
			writeError(w, r, http.StatusBadRequest, "invalid_request", "part number out of range or duplicated")
			return
		}
		seen[n] = true
	}
	out := make([]partURLResponse, 0, len(req.PartNumbers))
	for _, n := range req.PartNumbers {
		url, expiresAt, err := s.storage.PresignUploadPart(r.Context(), sess.ObjectKey, sess.BackendUploadID, n, ttl)
		if err != nil {
			logStorageError(r, "presign_upload_part", err, "uploadId", uploadID, "partNumber", n)
			writeError(w, r, http.StatusBadGateway, "storage_error", "failed to presign upload part")
			return
		}
		if expiresAt.After(sessionExpiry) {
			expiresAt = sessionExpiry
		}
		out = append(out, partURLResponse{PartNumber: n, URL: url, ExpiresAt: apiTime(expiresAt)})
	}
	writeJSON(w, http.StatusOK, map[string]any{"urls": out})
}

func (s *Server) handleCompleteUpload(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	var req struct {
		Parts []completedPartInput `json:"parts"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "invalid json body")
		return
	}
	vaultID := r.PathValue("vaultId")
	uploadID := r.PathValue("uploadId")
	sess, err := s.store.GetUploadSession(r.Context(), auth.AccountID, vaultID, uploadID)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	if sess.Status == "completed" {
		s.writeCompletedUpload(w, r, auth, vaultID, sess.MediaID)
		return
	}
	if sess.Status == "expired" {
		writeError(w, r, http.StatusGone, "upload_expired", "upload session expired")
		return
	}
	if sess.Status != "active" {
		writeError(w, r, http.StatusConflict, "upload_not_active", "upload session is not active")
		return
	}
	sessionExpiry, err := time.Parse(time.RFC3339Nano, sess.ExpiresAt)
	if err != nil {
		writeError(w, r, http.StatusInternalServerError, "internal_error", "invalid upload expiry")
		return
	}
	now := s.now()
	if !now.Before(sessionExpiry) {
		writeError(w, r, http.StatusGone, "upload_expired", "upload session expired")
		return
	}
	if len(req.Parts) != sess.PartCount {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "parts must cover all upload parts")
		return
	}
	seen := make(map[int]bool, len(req.Parts))
	parts := make([]storage.CompletedPart, 0, len(req.Parts))
	for _, p := range req.Parts {
		if p.PartNumber < 1 || p.PartNumber > sess.PartCount || p.ETag == "" || seen[p.PartNumber] {
			writeError(w, r, http.StatusBadRequest, "invalid_request", "invalid or duplicate part")
			return
		}
		seen[p.PartNumber] = true
		parts = append(parts, storage.CompletedPart{PartNumber: p.PartNumber, ETag: p.ETag})
	}
	sort.Slice(parts, func(i, j int) bool { return parts[i].PartNumber < parts[j].PartNumber })

	info, ok := s.completeAndHeadUpload(r, sess, parts)
	if !ok {
		writeError(w, r, http.StatusBadGateway, "storage_error", "failed to complete or verify multipart upload")
		return
	}
	if info.Size != sess.ExpectedSize {
		s.cleanupFailedUpload(r, auth, vaultID, uploadID, sess.ObjectKey)
		writeError(w, r, http.StatusUnprocessableEntity, "size_mismatch", "uploaded object size does not match")
		return
	}
	media, err := s.store.CompleteUploadSession(r.Context(), auth.AccountID, vaultID, uploadID, info.ETag, info.Size, now)
	if err != nil {
		if current, getErr := s.store.GetUploadSession(r.Context(), auth.AccountID, vaultID, uploadID); getErr == nil && current.Status == "completed" {
			s.writeCompletedUpload(w, r, auth, vaultID, sess.MediaID)
			return
		}
		s.cleanupFailedUpload(r, auth, vaultID, uploadID, sess.ObjectKey)
		writeStoreError(w, r, err, "")
		return
	}
	writeJSON(w, http.StatusOK, store.ToMediaView(media))
}

func (s *Server) writeCompletedUpload(w http.ResponseWriter, r *http.Request, auth store.AuthInfo, vaultID, mediaID string) {
	media, err := s.store.GetMedia(r.Context(), auth.AccountID, vaultID, mediaID)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	writeJSON(w, http.StatusOK, store.ToMediaView(media))
}

func (s *Server) completeAndHeadUpload(r *http.Request, sess store.UploadSession, parts []storage.CompletedPart) (storage.ObjectInfo, bool) {
	info, headErr := s.storage.HeadObject(r.Context(), sess.ObjectKey)
	if headErr == nil {
		return info, true
	}
	if !errors.Is(headErr, storage.ErrNotFound) {
		logStorageError(r, "head_upload_object", headErr, "uploadId", sess.ID)
		return storage.ObjectInfo{}, false
	}
	if err := s.storage.CompleteMultipart(r.Context(), sess.ObjectKey, sess.BackendUploadID, parts); err != nil {
		logStorageError(r, "complete_multipart", err, "uploadId", sess.ID)
		// A retried complete may see NoSuchUpload because a previous attempt merged the object.
		if info, retryErr := s.storage.HeadObject(r.Context(), sess.ObjectKey); retryErr == nil {
			return info, true
		}
		return storage.ObjectInfo{}, false
	}
	info, err := s.storage.HeadObject(r.Context(), sess.ObjectKey)
	if err != nil {
		logStorageError(r, "head_completed_object", err, "uploadId", sess.ID)
		return storage.ObjectInfo{}, false
	}
	return info, true
}

func (s *Server) cleanupFailedUpload(r *http.Request, auth store.AuthInfo, vaultID, uploadID, objectKey string) {
	if err := s.storage.DeleteObject(r.Context(), objectKey); err != nil {
		logStorageError(r, "delete_failed_upload_object", err, "uploadId", uploadID, "key", objectKey)
	}
	if err := s.store.AbortUploadSession(r.Context(), auth.AccountID, vaultID, uploadID); err != nil {
		slog.Error("abort failed upload session", "requestId", requestIDFrom(r), "uploadId", uploadID, "error", err)
	}
}

func (s *Server) handleAbortUpload(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	vaultID := r.PathValue("vaultId")
	uploadID := r.PathValue("uploadId")
	sess, err := s.store.GetUploadSession(r.Context(), auth.AccountID, vaultID, uploadID)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	switch sess.Status {
	case "aborted":
		w.WriteHeader(http.StatusNoContent)
		return
	case "completed":
		writeError(w, r, http.StatusConflict, "upload_completed", "upload session already completed")
		return
	case "expired":
		writeError(w, r, http.StatusGone, "upload_expired", "upload session expired")
		return
	case "active":
	default:
		writeError(w, r, http.StatusConflict, "upload_not_active", "upload session is not active")
		return
	}
	if expiry, parseErr := time.Parse(time.RFC3339Nano, sess.ExpiresAt); parseErr == nil && !s.now().Before(expiry) {
		writeError(w, r, http.StatusGone, "upload_expired", "upload session expired")
		return
	}
	if err := s.storage.AbortMultipart(r.Context(), sess.ObjectKey, sess.BackendUploadID); err != nil {
		logStorageError(r, "abort_multipart", err, "uploadId", uploadID)
		writeError(w, r, http.StatusBadGateway, "storage_error", "failed to abort multipart upload")
		return
	}
	if err := s.store.AbortUploadSession(r.Context(), auth.AccountID, vaultID, uploadID); err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
