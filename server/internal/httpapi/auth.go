package httpapi

import (
	"errors"
	"net/http"
	"net/mail"
	"strings"
	"time"

	"enpix/server/internal/store"
)

type vaultView struct {
	ID        string `json:"id"`
	Name      string `json:"name,omitempty"`
	CreatedAt string `json:"createdAt,omitempty"`
}

type accountResponse struct {
	ID            string      `json:"id"`
	Email         string      `json:"email"`
	Name          string      `json:"name"`
	Region        string      `json:"region"`
	Plan          string      `json:"plan"`
	QuotaBytes    int64       `json:"quotaBytes"`
	UsedBytes     int64       `json:"usedBytes"`
	ReservedBytes int64       `json:"reservedBytes"`
	VaultExists   bool        `json:"vaultExists"`
	Vaults        []vaultView `json:"vaults"`
}

type deviceResponse struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Platform   string `json:"platform"`
	CreatedAt  string `json:"createdAt"`
	LastSeenAt string `json:"lastSeenAt"`
}

type tokenResponse struct {
	AccessToken      string `json:"accessToken"`
	RefreshToken     string `json:"refreshToken"`
	AccessExpiresAt  string `json:"accessExpiresAt"`
	RefreshExpiresAt string `json:"refreshExpiresAt"`
}

type authResponse struct {
	Account accountResponse `json:"account"`
	Device  deviceResponse  `json:"device"`
	Vault   vaultView       `json:"vault"`
	Tokens  tokenResponse   `json:"tokens"`
}

type devLoginRequest struct {
	Email  string `json:"email"`
	Name   string `json:"name"`
	Device struct {
		Name     string `json:"name"`
		Platform string `json:"platform"`
	} `json:"device"`
}

func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func normalizeEmail(email string) (string, bool) {
	trimmed := strings.ToLower(strings.TrimSpace(email))
	if trimmed == "" || len(trimmed) > 254 {
		return "", false
	}
	addr, err := mail.ParseAddress(trimmed)
	if err != nil || strings.ToLower(addr.Address) != trimmed {
		return "", false
	}
	return trimmed, true
}

func (s *Server) issueTokens(now time.Time) (tokenResponse, string, string, error) {
	access, accessHash, err := newToken()
	if err != nil {
		return tokenResponse{}, "", "", err
	}
	refresh, refreshHash, err := newToken()
	if err != nil {
		return tokenResponse{}, "", "", err
	}
	out := tokenResponse{
		AccessToken:      access,
		RefreshToken:     refresh,
		AccessExpiresAt:  apiTime(now.Add(s.cfg.AccessTokenTTL)),
		RefreshExpiresAt: apiTime(now.Add(s.cfg.RefreshTokenTTL)),
	}
	return out, accessHash, refreshHash, nil
}

func (s *Server) handleDevLogin(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Env != "dev" {
		writeError(w, r, http.StatusForbidden, "dev_auth_disabled", "dev auth is disabled")
		return
	}
	var req devLoginRequest
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "invalid json body")
		return
	}
	email, ok := normalizeEmail(req.Email)
	if !ok {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "valid email is required")
		return
	}
	name := strings.TrimSpace(req.Name)
	if name == "" {
		name = email
	}
	deviceName := strings.TrimSpace(req.Device.Name)
	if deviceName == "" {
		deviceName = "Device"
	}
	platform := strings.TrimSpace(req.Device.Platform)
	if platform == "" {
		platform = "unknown"
	}
	if len(name) > 100 || len(deviceName) > 100 || len(platform) > 32 {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "field too long")
		return
	}

	now := time.Now().UTC()
	acc, vault, err := s.store.EnsureAccountAndVault(r.Context(), email, name, s.cfg.Region, s.cfg.Plan, s.cfg.QuotaBytes)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	tokens, accessHash, refreshHash, err := s.issueTokens(now)
	if err != nil {
		writeError(w, r, http.StatusInternalServerError, "internal_error", "failed to issue token")
		return
	}
	device, _, err := s.store.CreateDeviceAndSession(
		r.Context(), acc.ID, deviceName, platform, accessHash, refreshHash,
		now.Add(s.cfg.AccessTokenTTL), now.Add(s.cfg.RefreshTokenTTL),
	)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	vv := vaultView{ID: vault.ID, Name: vault.Name, CreatedAt: vault.CreatedAt}
	writeJSON(w, http.StatusOK, authResponse{
		Account: accountResponse{
			ID: acc.ID, Email: acc.Email, Name: acc.Name, Region: acc.Region, Plan: acc.Plan,
			QuotaBytes: acc.QuotaBytes, UsedBytes: acc.UsedBytes, ReservedBytes: acc.ReservedBytes,
			VaultExists: true, Vaults: []vaultView{vv},
		},
		Device: deviceResponse{ID: device.ID, Name: device.Name, Platform: device.Platform, CreatedAt: device.CreatedAt, LastSeenAt: device.LastSeenAt},
		Vault:  vv,
		Tokens: tokens,
	})
}

func (s *Server) handleRefresh(w http.ResponseWriter, r *http.Request) {
	var req struct {
		RefreshToken string `json:"refreshToken"`
	}
	if err := decodeJSON(r, &req); err != nil || req.RefreshToken == "" {
		writeError(w, r, http.StatusBadRequest, "invalid_request", "refreshToken is required")
		return
	}
	now := time.Now().UTC()
	tokens, accessHash, refreshHash, err := s.issueTokens(now)
	if err != nil {
		writeError(w, r, http.StatusInternalServerError, "internal_error", "failed to issue token")
		return
	}
	_, err = s.store.RotateSession(
		r.Context(), hashToken(req.RefreshToken), accessHash, refreshHash,
		now.Add(s.cfg.AccessTokenTTL), now.Add(s.cfg.RefreshTokenTTL),
	)
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, r, http.StatusUnauthorized, "invalid_refresh_token", "invalid or expired refresh token")
		return
	}
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"tokens": tokens})
}

func (s *Server) handleLogout(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	if err := s.store.RevokeSession(r.Context(), auth.SessionID); err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) handleGetAccount(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	acc, err := s.store.GetAccount(r.Context(), auth.AccountID)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	vaults, err := s.store.ListVaults(r.Context(), auth.AccountID)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	views := make([]vaultView, 0, len(vaults))
	for _, v := range vaults {
		views = append(views, vaultView{ID: v.ID, Name: v.Name, CreatedAt: v.CreatedAt})
	}
	writeJSON(w, http.StatusOK, accountResponse{
		ID: acc.ID, Email: acc.Email, Name: acc.Name, Region: acc.Region, Plan: acc.Plan,
		QuotaBytes: acc.QuotaBytes, UsedBytes: acc.UsedBytes, ReservedBytes: acc.ReservedBytes,
		VaultExists: len(views) > 0, Vaults: views,
	})
}

func (s *Server) handleGetUsage(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	u, err := s.store.GetUsage(r.Context(), auth.AccountID)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"usedBytes": u.UsedBytes, "reservedBytes": u.ReservedBytes, "trashBytes": u.TrashBytes,
		"quotaBytes": u.QuotaBytes, "overQuota": u.OverQuota, "plan": u.Plan,
	})
}

func (s *Server) handleDeleteAccount(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	if err := s.store.DeleteAccount(r.Context(), auth.AccountID); err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	writeJSON(w, http.StatusAccepted, map[string]string{"status": "pending_deletion"})
}

func (s *Server) handleListDevices(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	devices, err := s.store.ListDevices(r.Context(), auth.AccountID)
	if err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	out := make([]deviceResponse, 0, len(devices))
	for _, d := range devices {
		out = append(out, deviceResponse{ID: d.ID, Name: d.Name, Platform: d.Platform, CreatedAt: d.CreatedAt, LastSeenAt: d.LastSeenAt})
	}
	writeJSON(w, http.StatusOK, map[string]any{"devices": out})
}

func (s *Server) handleDeleteDevice(w http.ResponseWriter, r *http.Request, auth store.AuthInfo) {
	deviceID := r.PathValue("deviceId")
	if err := s.store.RevokeDevice(r.Context(), auth.AccountID, deviceID); err != nil {
		writeStoreError(w, r, err, "")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
