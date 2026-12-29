package store

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"time"
)

func (s *Store) EnsureAccountAndVault(ctx context.Context, email, name, region, plan string, quotaBytes int64) (Account, Vault, error) {
	email = strings.ToLower(strings.TrimSpace(email))
	if email == "" || region == "" || plan == "" || quotaBytes <= 0 {
		return Account{}, Vault{}, ErrValidation
	}
	if strings.TrimSpace(name) == "" {
		name = email
	}
	now := formatTime(time.Now())
	var acc Account
	var vault Vault
	err := s.withTx(ctx, func(tx *sql.Tx) error {
		var deletedAt sql.NullString
		err := tx.QueryRowContext(ctx,
			`SELECT id, email, name, region, plan, quota_bytes, used_bytes, reserved_bytes,
			        status, created_at, updated_at, deleted_at
			   FROM accounts WHERE email = ?`, email).
			Scan(&acc.ID, &acc.Email, &acc.Name, &acc.Region, &acc.Plan, &acc.QuotaBytes,
				&acc.UsedBytes, &acc.ReservedBytes, &acc.Status, &acc.CreatedAt, &acc.UpdatedAt, &deletedAt)
		switch {
		case errors.Is(err, sql.ErrNoRows):
			acc = Account{
				ID: NewID(), Email: email, Name: name, Region: region, Plan: plan,
				QuotaBytes: quotaBytes, Status: "active", CreatedAt: now, UpdatedAt: now,
			}
			if _, err := tx.ExecContext(ctx,
				`INSERT INTO accounts (id, email, name, region, plan, quota_bytes, used_bytes, reserved_bytes, status, created_at, updated_at)
				 VALUES (?, ?, ?, ?, ?, ?, 0, 0, 'active', ?, ?)`,
				acc.ID, acc.Email, acc.Name, acc.Region, acc.Plan, acc.QuotaBytes, now, now); err != nil {
				return err
			}
		case err != nil:
			return err
		default:
			acc.DeletedAt = nullableString(deletedAt)
			if acc.Status != "active" || acc.DeletedAt != nil {
				return ErrInvalidState
			}
		}

		var vaultDeleted sql.NullString
		err = tx.QueryRowContext(ctx,
			`SELECT id, account_id, name, created_at, deleted_at
			   FROM vaults WHERE account_id = ? AND deleted_at IS NULL
			  ORDER BY created_at ASC, id ASC LIMIT 1`, acc.ID).
			Scan(&vault.ID, &vault.AccountID, &vault.Name, &vault.CreatedAt, &vaultDeleted)
		if errors.Is(err, sql.ErrNoRows) {
			vault = Vault{ID: NewID(), AccountID: acc.ID, Name: "Default", CreatedAt: now}
			if _, err := tx.ExecContext(ctx,
				`INSERT INTO vaults (id, account_id, name, created_at) VALUES (?, ?, ?, ?)`,
				vault.ID, vault.AccountID, vault.Name, vault.CreatedAt); err != nil {
				return err
			}
		} else if err != nil {
			return err
		}
		return nil
	})
	return acc, vault, err
}

func (s *Store) CreateDeviceAndSession(ctx context.Context, accountID, name, platform, accessHash, refreshHash string, accessExp, refreshExp time.Time) (Device, Session, error) {
	if accountID == "" || name == "" || platform == "" || accessHash == "" || refreshHash == "" {
		return Device{}, Session{}, ErrValidation
	}
	now := formatTime(time.Now())
	dev := Device{
		ID: NewID(), AccountID: accountID, Name: name, Platform: platform,
		CreatedAt: now, LastSeenAt: now,
	}
	sess := Session{
		ID: NewID(), AccountID: accountID, DeviceID: dev.ID,
		AccessExpiresAt: formatTime(accessExp), RefreshExpiresAt: formatTime(refreshExp),
		CreatedAt: now,
	}
	err := s.withTx(ctx, func(tx *sql.Tx) error {
		var status string
		if err := tx.QueryRowContext(ctx,
			`SELECT status FROM accounts WHERE id = ? AND deleted_at IS NULL`, accountID).Scan(&status); err != nil {
			if errors.Is(err, sql.ErrNoRows) {
				return ErrNotFound
			}
			return err
		}
		if status != "active" {
			return ErrInvalidState
		}
		if _, err := tx.ExecContext(ctx,
			`INSERT INTO devices (id, account_id, name, platform, created_at, last_seen_at)
			 VALUES (?, ?, ?, ?, ?, ?)`,
			dev.ID, dev.AccountID, dev.Name, dev.Platform, dev.CreatedAt, dev.LastSeenAt); err != nil {
			return err
		}
		_, err := tx.ExecContext(ctx,
			`INSERT INTO sessions (id, account_id, device_id, access_token_hash, refresh_token_hash,
			                       access_expires_at, refresh_expires_at, created_at)
			 VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
			sess.ID, sess.AccountID, sess.DeviceID, accessHash, refreshHash,
			sess.AccessExpiresAt, sess.RefreshExpiresAt, sess.CreatedAt)
		return err
	})
	return dev, sess, err
}

func (s *Store) GetAuth(ctx context.Context, accessHash string) (AuthInfo, error) {
	var info AuthInfo
	var accessExp string
	err := s.db.QueryRowContext(ctx,
		`SELECT s.id, s.account_id, s.device_id, s.access_expires_at
		   FROM sessions s
		   JOIN devices d ON d.id = s.device_id
		   JOIN accounts a ON a.id = s.account_id
		  WHERE s.access_token_hash = ?
		    AND s.revoked_at IS NULL
		    AND d.revoked_at IS NULL
		    AND a.status = 'active'
		    AND a.deleted_at IS NULL`, accessHash).
		Scan(&info.SessionID, &info.AccountID, &info.DeviceID, &accessExp)
	if errors.Is(err, sql.ErrNoRows) {
		return AuthInfo{}, ErrNotFound
	}
	if err != nil {
		return AuthInfo{}, err
	}
	exp, err := parseTime(accessExp)
	if err != nil || !time.Now().UTC().Before(exp) {
		return AuthInfo{}, ErrNotFound
	}
	return info, nil
}

func (s *Store) RotateSession(ctx context.Context, refreshHash, newAccessHash, newRefreshHash string, accessExp, refreshExp time.Time) (Session, error) {
	if refreshHash == "" || newAccessHash == "" || newRefreshHash == "" {
		return Session{}, ErrValidation
	}
	var sess Session
	err := s.withTx(ctx, func(tx *sql.Tx) error {
		var oldRefreshExpiry string
		err := tx.QueryRowContext(ctx,
			`SELECT s.id, s.account_id, s.device_id, s.created_at, s.refresh_expires_at
			   FROM sessions s
			   JOIN devices d ON d.id = s.device_id
			   JOIN accounts a ON a.id = s.account_id
			  WHERE s.refresh_token_hash = ?
			    AND s.revoked_at IS NULL
			    AND d.revoked_at IS NULL
			    AND a.status = 'active'
			    AND a.deleted_at IS NULL`, refreshHash).
			Scan(&sess.ID, &sess.AccountID, &sess.DeviceID, &sess.CreatedAt, &oldRefreshExpiry)
		if errors.Is(err, sql.ErrNoRows) {
			return ErrNotFound
		}
		if err != nil {
			return err
		}
		oldExp, err := parseTime(oldRefreshExpiry)
		if err != nil || !time.Now().UTC().Before(oldExp) {
			return ErrNotFound
		}
		sess.AccessExpiresAt = formatTime(accessExp)
		sess.RefreshExpiresAt = formatTime(refreshExp)
		res, err := tx.ExecContext(ctx,
			`UPDATE sessions
			    SET access_token_hash = ?, refresh_token_hash = ?,
			        access_expires_at = ?, refresh_expires_at = ?
			  WHERE id = ?`,
			newAccessHash, newRefreshHash, sess.AccessExpiresAt, sess.RefreshExpiresAt, sess.ID)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return ErrNotFound
		}
		return nil
	})
	return sess, err
}

func (s *Store) RevokeSession(ctx context.Context, sessionID string) error {
	_, err := s.db.ExecContext(ctx,
		`UPDATE sessions SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL`,
		formatTime(time.Now()), sessionID)
	return err
}

func (s *Store) RevokeDevice(ctx context.Context, accountID, deviceID string) error {
	now := formatTime(time.Now())
	return s.withTx(ctx, func(tx *sql.Tx) error {
		res, err := tx.ExecContext(ctx,
			`UPDATE devices SET revoked_at = ? WHERE id = ? AND account_id = ? AND revoked_at IS NULL`,
			now, deviceID, accountID)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return ErrNotFound
		}
		_, err = tx.ExecContext(ctx,
			`UPDATE sessions SET revoked_at = ? WHERE device_id = ? AND account_id = ? AND revoked_at IS NULL`,
			now, deviceID, accountID)
		return err
	})
}

func (s *Store) ListDevices(ctx context.Context, accountID string) ([]Device, error) {
	rows, err := s.db.QueryContext(ctx,
		`SELECT id, account_id, name, platform, created_at, last_seen_at
		   FROM devices
		  WHERE account_id = ? AND revoked_at IS NULL
		  ORDER BY created_at ASC, id ASC`, accountID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Device
	for rows.Next() {
		var d Device
		if err := rows.Scan(&d.ID, &d.AccountID, &d.Name, &d.Platform, &d.CreatedAt, &d.LastSeenAt); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

func (s *Store) GetAccount(ctx context.Context, accountID string) (Account, error) {
	var acc Account
	var deletedAt sql.NullString
	err := s.db.QueryRowContext(ctx,
		`SELECT id, email, name, region, plan, quota_bytes, used_bytes, reserved_bytes,
		        status, created_at, updated_at, deleted_at
		   FROM accounts WHERE id = ? AND deleted_at IS NULL`, accountID).
		Scan(&acc.ID, &acc.Email, &acc.Name, &acc.Region, &acc.Plan, &acc.QuotaBytes,
			&acc.UsedBytes, &acc.ReservedBytes, &acc.Status, &acc.CreatedAt, &acc.UpdatedAt, &deletedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return Account{}, ErrNotFound
	}
	if err != nil {
		return Account{}, err
	}
	acc.DeletedAt = nullableString(deletedAt)
	return acc, nil
}

func (s *Store) ListVaults(ctx context.Context, accountID string) ([]Vault, error) {
	rows, err := s.db.QueryContext(ctx,
		`SELECT id, account_id, name, created_at
		   FROM vaults WHERE account_id = ? AND deleted_at IS NULL
		  ORDER BY created_at ASC, id ASC`, accountID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Vault
	for rows.Next() {
		var v Vault
		if err := rows.Scan(&v.ID, &v.AccountID, &v.Name, &v.CreatedAt); err != nil {
			return nil, err
		}
		out = append(out, v)
	}
	return out, rows.Err()
}

type Usage struct {
	UsedBytes     int64
	ReservedBytes int64
	TrashBytes    int64
	QuotaBytes    int64
	OverQuota     bool
	Plan          string
}

func (s *Store) GetUsage(ctx context.Context, accountID string) (Usage, error) {
	var u Usage
	var used, reserved, quota int64
	err := s.db.QueryRowContext(ctx,
		`SELECT used_bytes, reserved_bytes, quota_bytes, plan FROM accounts WHERE id = ? AND deleted_at IS NULL`,
		accountID).Scan(&used, &reserved, &quota, &u.Plan)
	if errors.Is(err, sql.ErrNoRows) {
		return Usage{}, ErrNotFound
	}
	if err != nil {
		return Usage{}, err
	}
	var trash int64
	err = s.db.QueryRowContext(ctx,
		`SELECT COALESCE(SUM(mv.size_bytes), 0)
		   FROM media_variants mv
		   JOIN media m ON m.id = mv.media_id
		  WHERE m.account_id = ? AND m.status = 'trashed'`, accountID).Scan(&trash)
	if err != nil {
		return Usage{}, err
	}
	u.UsedBytes = used
	u.ReservedBytes = reserved
	u.TrashBytes = trash
	u.QuotaBytes = quota
	u.OverQuota = used > quota
	return u, nil
}

func (s *Store) DeleteAccount(ctx context.Context, accountID string) error {
	now := formatTime(time.Now())
	return s.withTx(ctx, func(tx *sql.Tx) error {
		res, err := tx.ExecContext(ctx,
			`UPDATE accounts SET status = 'deleted', deleted_at = ?, updated_at = ?
			  WHERE id = ? AND deleted_at IS NULL`, now, now, accountID)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return ErrNotFound
		}
		if _, err := tx.ExecContext(ctx,
			`UPDATE devices SET revoked_at = ? WHERE account_id = ? AND revoked_at IS NULL`,
			now, accountID); err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx,
			`UPDATE sessions SET revoked_at = ? WHERE account_id = ? AND revoked_at IS NULL`,
			now, accountID)
		return err
	})
}
