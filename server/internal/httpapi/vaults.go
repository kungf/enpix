package httpapi

import (
	"encoding/base64"
	"errors"
	"net/http"

	"enpix/server/internal/store"
)

func (s *Server) handleListVaults(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	vaults, err := s.store.ListVaults(r.Context(), auth.AccountID)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	out := make([]vaultView, 0, len(vaults))
	for _, v := range vaults {
		out = append(out, vaultView{ID: v.ID, Name: v.Name, CreatedAt: v.CreatedAt})
	}
	writeJSON(w, http.StatusOK, map[string]any{"vaults": out})
}

func (s *Server) handleGetKeystore(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	vaultID := r.PathValue("vaultId")
	ks, err := s.store.GetKeystore(r.Context(), auth.AccountID, vaultID)
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, r, http.StatusNotFound, "keystore_not_found", "keystore not found")
		return
	}
	if err != nil {
		writeStoreError(w, r, err, "keystore_not_found")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"version":       ks.Version,
		"vaultId":       vaultID,
		"payloadBase64": base64.StdEncoding.EncodeToString(ks.Payload),
		"updatedAt":     ks.UpdatedAt,
	})
}

func (s *Server) handlePutKeystore(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	var req struct {
		BaseVersion   int    `json:"baseVersion"`
		PayloadBase64 string `json:"payloadBase64"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "invalid json body")
		return
	}
	if req.BaseVersion < 0 || req.PayloadBase64 == "" {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "baseVersion and payloadBase64 are required")
		return
	}
	payload, err := base64.StdEncoding.DecodeString(req.PayloadBase64)
	if err != nil || len(payload) == 0 || len(payload) > s.cfg.KeystoreMax {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "invalid keystore payload")
		return
	}
	vaultID := r.PathValue("vaultId")
	ks, err := s.store.PutKeystore(r.Context(), auth.AccountID, vaultID, auth.DeviceID, req.BaseVersion, payload)
	if errors.Is(err, store.ErrConflict) {
		writeError(w, r, http.StatusConflict, "keystore_version_conflict", "keystore baseVersion is stale")
		return
	}
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, r, http.StatusNotFound, "keystore_not_found", "vault not found")
		return
	}
	if err != nil {
		writeStoreError(w, r, err, "keystore_not_found")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"version": ks.Version, "updatedAt": ks.UpdatedAt})
}
