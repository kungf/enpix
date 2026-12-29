package httpapi

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"strconv"
	"strings"

	"enpix/server/internal/store"
)

func validVariant(v string) bool {
	switch v {
	case "original", "preview", "thumb":
		return true
	}
	return false
}

func (s *Server) handleCreateMedia(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	var req struct {
		EncryptedMeta string `json:"encryptedMeta"`
		ClientRef     string `json:"clientRef"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "invalid json body")
		return
	}
	meta, err := base64.StdEncoding.DecodeString(req.EncryptedMeta)
	if err != nil || len(meta) == 0 || len(meta) > s.cfg.KeystoreMax {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "invalid encryptedMeta")
		return
	}
	if len(req.ClientRef) > 128 {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "clientRef too long")
		return
	}
	vaultID := r.PathValue("vaultId")
	media, created, err := s.store.CreateMedia(r.Context(), auth.AccountID, vaultID, meta, req.ClientRef)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	status := http.StatusOK
	if created {
		status = http.StatusCreated
	}
	writeJSON(w, status, store.ToMediaView(media))
}

func (s *Server) handleTrashMedia(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	vaultID := r.PathValue("vaultId")
	mediaID := r.PathValue("mediaId")
	now := s.now()
	media, err := s.store.TrashMedia(r.Context(), auth.AccountID, vaultID, mediaID, now, now.Add(s.cfg.TrashRetention))
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	writeJSON(w, http.StatusOK, store.ToMediaView(media))
}

func (s *Server) handleRestoreMedia(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	vaultID := r.PathValue("vaultId")
	mediaID := r.PathValue("mediaId")
	media, err := s.store.RestoreMedia(r.Context(), auth.AccountID, vaultID, mediaID, s.now())
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	writeJSON(w, http.StatusOK, store.ToMediaView(media))
}

func (s *Server) handleDeleteMedia(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	vaultID := r.PathValue("vaultId")
	mediaID := r.PathValue("mediaId")
	media, err := s.store.BeginMediaDelete(r.Context(), auth.AccountID, vaultID, mediaID, s.now())
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	for _, v := range media.Variants {
		if err := s.storage.DeleteObject(r.Context(), v.ObjectKey); err != nil {
			logStorageError(r, "delete_media_object", err, "mediaId", mediaID, "key", v.ObjectKey)
			writeError(w, r, http.StatusBadGateway, "storage_error", "failed to delete media object")
			return
		}
	}
	if err := s.store.CompletePurgeMedia(r.Context(), mediaID, s.now()); err != nil {
		slog.Error("complete media delete failed", "requestId", requestIDFrom(r), "mediaId", mediaID, "error", err)
		writeStoreError(w, r, err, "")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) handleSync(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	vaultID := r.PathValue("vaultId")
	cursor := r.URL.Query().Get("cursor")
	afterSeq, err := decodeCursor(cursor, vaultID)
	if err != nil {
		writeError(w, r, http.StatusBadRequest, "invalid_cursor", "invalid cursor")
		return
	}
	limit := 100
	if raw := r.URL.Query().Get("limit"); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n <= 0 || n > 500 {
			writeError(w, r, http.StatusBadRequest, "invalid_request", "invalid limit")
			return
		}
		limit = n
	}
	changes, nextSeq, hasMore, err := s.store.SyncChanges(r.Context(), auth.AccountID, vaultID, afterSeq, limit)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	out := make([]json.RawMessage, 0, len(changes))
	for _, c := range changes {
		out = append(out, c.Snapshot)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"vaultId":    vaultID,
		"changes":    out,
		"nextCursor": encodeCursor(vaultID, nextSeq),
		"hasMore":    hasMore,
	})
}

func encodeCursor(vaultID string, seq int64) string {
	return base64.RawURLEncoding.EncodeToString([]byte(vaultID + ":" + strconv.FormatInt(seq, 10)))
}

func decodeCursor(raw, vaultID string) (int64, error) {
	if raw == "" {
		return 0, nil
	}
	decoded, err := base64.RawURLEncoding.DecodeString(raw)
	if err != nil {
		return 0, err
	}
	s := string(decoded)
	idx := strings.LastIndex(s, ":")
	if idx <= 0 {
		return 0, errors.New("bad cursor")
	}
	if s[:idx] != vaultID {
		return 0, errors.New("cursor vault mismatch")
	}
	seq, err := strconv.ParseInt(s[idx+1:], 10, 64)
	if err != nil || seq < 0 {
		return 0, errors.New("bad cursor seq")
	}
	return seq, nil
}

type urlItem struct {
	MediaID string `json:"mediaId"`
	Variant string `json:"variant"`
}

type urlItemResponse struct {
	MediaID   string `json:"mediaId"`
	Variant   string `json:"variant"`
	URL       string `json:"url"`
	ExpiresAt string `json:"expiresAt"`
}

func (s *Server) handleDownloadURLs(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	var req struct {
		Items []urlItem `json:"items"`
	}
	if err := decodeJSON(r, &req); err != nil || len(req.Items) == 0 || len(req.Items) > 100 {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "items must contain 1..100 entries")
		return
	}
	vaultID := r.PathValue("vaultId")
	out := make([]urlItemResponse, 0, len(req.Items))
	for _, item := range req.Items {
		if item.MediaID == "" || !validVariant(item.Variant) {
			writeError(w, r, http.StatusBadRequest, "invalid_request", "invalid mediaId or variant")
			return
		}
		media, err := s.store.GetMedia(r.Context(), auth.AccountID, vaultID, item.MediaID)
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, r, http.StatusNotFound, "media_not_found", "media not found")
			return
		}
		if err != nil {
			writeStoreError(w, r, err, "")
			return
		}
		if media.Status == "purging" || media.Status == "deleting" {
			writeError(w, r, http.StatusNotFound, "media_not_found", "media is being deleted")
			return
		}
		var objectKey string
		for _, v := range media.Variants {
			if v.Variant == item.Variant {
				objectKey = v.ObjectKey
				break
			}
		}
		if objectKey == "" {
			writeError(w, r, http.StatusNotFound, "variant_not_found", "variant not found")
			return
		}
		url, expiresAt, err := s.storage.PresignGet(r.Context(), objectKey, s.cfg.PresignTTL)
		if err != nil {
			logStorageError(r, "presign_download", err, "mediaId", item.MediaID, "variant", item.Variant)
			writeError(w, r, http.StatusBadGateway, "storage_error", "failed to presign download")
			return
		}
		out = append(out, urlItemResponse{MediaID: item.MediaID, Variant: item.Variant, URL: url, ExpiresAt: apiTime(expiresAt)})
	}
	writeJSON(w, http.StatusOK, map[string]any{"urls": out})
}
