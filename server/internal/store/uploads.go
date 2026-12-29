package store

import (
	"context"
	"database/sql"
	"errors"
	"time"
)

const uploadSessionColumns = `id, account_id, vault_id, media_id, variant, object_key, status,
	expected_size, reserved_bytes, backend_upload_id, part_size, part_count,
	expires_at, created_at, updated_at, completed_at`

func scanUploadSession(scanner interface{ Scan(dest ...any) error }) (UploadSession, error) {
	var u UploadSession
	var completedAt sql.NullString
	if err := scanner.Scan(
		&u.ID, &u.AccountID, &u.VaultID, &u.MediaID, &u.Variant, &u.ObjectKey, &u.Status,
		&u.ExpectedSize, &u.ReservedBytes, &u.BackendUploadID, &u.PartSize, &u.PartCount,
		&u.ExpiresAt, &u.CreatedAt, &u.UpdatedAt, &completedAt,
	); err != nil {
		return UploadSession{}, err
	}
	u.CompletedAt = nullableString(completedAt)
	return u, nil
}

func getUploadSessionQ(ctx context.Context, q dbtx, accountID, vaultID, uploadID string) (UploadSession, error) {
	u, err := scanUploadSession(q.QueryRowContext(ctx,
		`SELECT `+uploadSessionColumns+` FROM upload_sessions
		  WHERE id = ? AND account_id = ? AND vault_id = ?`, uploadID, accountID, vaultID))
	if errors.Is(err, sql.ErrNoRows) {
		return UploadSession{}, ErrNotFound
	}
	return u, err
}

func (s *Store) CreateUploadSession(ctx context.Context, in UploadSessionInput) (UploadSession, error) {
	if in.ID == "" || in.AccountID == "" || in.VaultID == "" || in.MediaID == "" ||
		in.Variant == "" || in.ObjectKey == "" || in.BackendUploadID == "" ||
		in.ExpectedSize <= 0 || in.PartSize <= 0 || in.PartCount <= 0 || in.ExpiresAt.IsZero() {
		return UploadSession{}, ErrValidation
	}
	now := formatTime(time.Now())
	u := UploadSession{
		ID: in.ID, AccountID: in.AccountID, VaultID: in.VaultID, MediaID: in.MediaID,
		Variant: in.Variant, ObjectKey: in.ObjectKey, Status: "active",
		ExpectedSize: in.ExpectedSize, ReservedBytes: in.ExpectedSize,
		BackendUploadID: in.BackendUploadID, PartSize: in.PartSize, PartCount: in.PartCount,
		ExpiresAt: formatTime(in.ExpiresAt), CreatedAt: now, UpdatedAt: now,
	}
	err := s.withTx(ctx, func(tx *sql.Tx) error {
		if err := s.vaultBelongs(ctx, tx, in.AccountID, in.VaultID); err != nil {
			return err
		}
		media, err := loadMediaQ(ctx, tx, in.AccountID, in.VaultID, in.MediaID)
		if err != nil {
			return err
		}
		if media.Status != "pending" && media.Status != "active" {
			return ErrInvalidState
		}
		for _, v := range media.Variants {
			if v.Variant == in.Variant {
				return ErrVariantExists
			}
		}
		var activeCount int
		if err := tx.QueryRowContext(ctx,
			`SELECT COUNT(*) FROM upload_sessions
			  WHERE media_id = ? AND variant = ? AND status = 'active' AND expires_at > ?`,
			in.MediaID, in.Variant, now).Scan(&activeCount); err != nil {
			return err
		}
		if activeCount > 0 {
			return ErrUploadInProgress
		}
		res, err := tx.ExecContext(ctx,
			`UPDATE accounts
			    SET reserved_bytes = reserved_bytes + ?, updated_at = ?
			  WHERE id = ? AND status = 'active' AND deleted_at IS NULL
			    AND used_bytes + reserved_bytes + ? <= quota_bytes`,
			in.ExpectedSize, now, in.AccountID, in.ExpectedSize)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			var status string
			statusErr := tx.QueryRowContext(ctx,
				`SELECT status FROM accounts WHERE id = ? AND deleted_at IS NULL`, in.AccountID).Scan(&status)
			if errors.Is(statusErr, sql.ErrNoRows) || (statusErr == nil && status != "active") {
				return ErrInvalidState
			}
			if statusErr != nil && !errors.Is(statusErr, sql.ErrNoRows) {
				return statusErr
			}
			return ErrQuotaExceeded
		}
		if _, err := tx.ExecContext(ctx,
			`INSERT INTO upload_sessions
			 (id, account_id, vault_id, media_id, variant, object_key, status,
			  expected_size, reserved_bytes, backend_upload_id, part_size, part_count,
			  expires_at, created_at, updated_at)
			 VALUES (?, ?, ?, ?, ?, ?, 'active', ?, ?, ?, ?, ?, ?, ?, ?)`,
			u.ID, u.AccountID, u.VaultID, u.MediaID, u.Variant, u.ObjectKey,
			u.ExpectedSize, u.ReservedBytes, u.BackendUploadID, u.PartSize, u.PartCount,
			u.ExpiresAt, u.CreatedAt, u.UpdatedAt); err != nil {
			return err
		}
		return nil
	})
	return u, err
}

func (s *Store) GetUploadSession(ctx context.Context, accountID, vaultID, uploadID string) (UploadSession, error) {
	return getUploadSessionQ(ctx, s.db, accountID, vaultID, uploadID)
}

func (s *Store) CompleteUploadSession(ctx context.Context, accountID, vaultID, uploadID, etag string, actualSize int64, now time.Time) (Media, error) {
	if etag == "" || actualSize <= 0 {
		return Media{}, ErrValidation
	}
	nowStr := formatTime(now)
	var out Media
	err := s.withTx(ctx, func(tx *sql.Tx) error {
		sess, err := getUploadSessionQ(ctx, tx, accountID, vaultID, uploadID)
		if err != nil {
			return err
		}
		if sess.Status == "completed" {
			m, err := loadMediaQ(ctx, tx, accountID, vaultID, sess.MediaID)
			if err != nil {
				return err
			}
			out = m
			return nil
		}
		if sess.Status != "active" {
			return ErrInvalidState
		}
		var accountStatus string
		if err := tx.QueryRowContext(ctx,
			`SELECT status FROM accounts WHERE id = ? AND deleted_at IS NULL`, accountID).Scan(&accountStatus); err != nil {
			if errors.Is(err, sql.ErrNoRows) {
				return ErrInvalidState
			}
			return err
		}
		if accountStatus != "active" {
			return ErrInvalidState
		}
		if actualSize != sess.ExpectedSize {
			return ErrValidation
		}
		media, err := loadMediaQ(ctx, tx, accountID, vaultID, sess.MediaID)
		if err != nil {
			return err
		}
		if media.Status != "pending" && media.Status != "active" {
			return ErrInvalidState
		}
		for _, v := range media.Variants {
			if v.Variant == sess.Variant {
				return ErrVariantExists
			}
		}
		if _, err := tx.ExecContext(ctx,
			`INSERT INTO media_variants (media_id, variant, object_key, size_bytes, etag, updated_at)
			 VALUES (?, ?, ?, ?, ?, ?)`,
			sess.MediaID, sess.Variant, sess.ObjectKey, actualSize, etag, nowStr); err != nil {
			return err
		}
		res, err := tx.ExecContext(ctx,
			`UPDATE accounts
			    SET reserved_bytes = CASE WHEN reserved_bytes >= ? THEN reserved_bytes - ? ELSE 0 END,
			        used_bytes = used_bytes + ?, updated_at = ?
			  WHERE id = ? AND status = 'active' AND deleted_at IS NULL`,
			sess.ReservedBytes, sess.ReservedBytes, actualSize, nowStr, accountID)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return ErrInvalidState
		}
		if media.Status == "pending" && sess.Variant == "original" {
			if _, err := tx.ExecContext(ctx,
				`UPDATE media SET status = 'active', version = version + 1, updated_at = ? WHERE id = ?`,
				nowStr, sess.MediaID); err != nil {
				return err
			}
		} else {
			if _, err := tx.ExecContext(ctx,
				`UPDATE media SET version = version + 1, updated_at = ? WHERE id = ?`,
				nowStr, sess.MediaID); err != nil {
				return err
			}
		}
		res, err = tx.ExecContext(ctx,
			`UPDATE upload_sessions SET status = 'completed', completed_at = ?, updated_at = ?
			  WHERE id = ? AND status = 'active'`, nowStr, nowStr, sess.ID)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return ErrInvalidState
		}
		updated, err := loadMediaByIDQ(ctx, tx, sess.MediaID)
		if err != nil {
			return err
		}
		if updated.Status != "pending" {
			if err := appendChangeTx(ctx, tx, updated, "upsert", nowStr, false); err != nil {
				return err
			}
		}
		out = updated
		return nil
	})
	return out, err
}

func (s *Store) AbortUploadSession(ctx context.Context, accountID, vaultID, uploadID string) error {
	now := formatTime(time.Now())
	return s.withTx(ctx, func(tx *sql.Tx) error {
		sess, err := getUploadSessionQ(ctx, tx, accountID, vaultID, uploadID)
		if err != nil {
			return err
		}
		switch sess.Status {
		case "aborted":
			return nil
		case "active":
		default:
			return ErrInvalidState
		}
		if _, err := tx.ExecContext(ctx,
			`UPDATE upload_sessions SET status = 'aborted', updated_at = ?
			  WHERE id = ? AND status = 'active'`, now, uploadID); err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx,
			`UPDATE accounts
			    SET reserved_bytes = CASE WHEN reserved_bytes >= ? THEN reserved_bytes - ? ELSE 0 END,
			        updated_at = ?
			  WHERE id = ?`, sess.ReservedBytes, sess.ReservedBytes, now, accountID)
		return err
	})
}

func (s *Store) ListExpiredUploadSessions(ctx context.Context, now time.Time, limit int) ([]UploadSession, error) {
	if limit <= 0 {
		limit = 100
	}
	rows, err := s.db.QueryContext(ctx,
		`SELECT `+uploadSessionColumns+` FROM upload_sessions
		  WHERE status = 'active' AND expires_at <= ?
		  ORDER BY expires_at ASC LIMIT ?`, formatTime(now), limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []UploadSession
	for rows.Next() {
		u, err := scanUploadSession(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, u)
	}
	return out, rows.Err()
}

func (s *Store) ExpireUploadSession(ctx context.Context, uploadID string, now time.Time) error {
	nowStr := formatTime(now)
	return s.withTx(ctx, func(tx *sql.Tx) error {
		sess, err := scanUploadSession(tx.QueryRowContext(ctx,
			`SELECT `+uploadSessionColumns+` FROM upload_sessions WHERE id = ?`, uploadID))
		if errors.Is(err, sql.ErrNoRows) {
			return ErrNotFound
		}
		if err != nil {
			return err
		}
		if sess.Status != "active" {
			return nil
		}
		if _, err := tx.ExecContext(ctx,
			`UPDATE upload_sessions SET status = 'expired', updated_at = ?
			  WHERE id = ? AND status = 'active'`, nowStr, uploadID); err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx,
			`UPDATE accounts
			    SET reserved_bytes = CASE WHEN reserved_bytes >= ? THEN reserved_bytes - ? ELSE 0 END,
			        updated_at = ?
			  WHERE id = ?`, sess.ReservedBytes, sess.ReservedBytes, nowStr, sess.AccountID)
		return err
	})
}
