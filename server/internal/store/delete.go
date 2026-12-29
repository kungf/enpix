package store

import (
	"context"
	"database/sql"
	"time"
)

func (s *Store) BeginMediaDelete(ctx context.Context, accountID, vaultID, mediaID string, now time.Time) (Media, error) {
	nowStr := formatTime(now)
	var out Media
	err := s.withTx(ctx, func(tx *sql.Tx) error {
		if err := s.vaultBelongs(ctx, tx, accountID, vaultID); err != nil {
			return err
		}
		m, err := loadMediaQ(ctx, tx, accountID, vaultID, mediaID)
		if err != nil {
			return err
		}
		switch m.Status {
		case "pending", "active", "trashed":
		default:
			return ErrInvalidState
		}
		busy, err := hasActiveUploads(ctx, tx, mediaID, nowStr)
		if err != nil {
			return err
		}
		if busy {
			return ErrUploadInProgress
		}
		if _, err := tx.ExecContext(ctx,
			`UPDATE media SET status = 'deleting', updated_at = ? WHERE id = ? AND status = ?`,
			nowStr, mediaID, m.Status); err != nil {
			return err
		}
		out = m
		return nil
	})
	return out, err
}

func (s *Store) RevertMediaDelete(ctx context.Context, mediaID, previousStatus string) error {
	switch previousStatus {
	case "pending", "active", "trashed":
	default:
		return ErrValidation
	}
	res, err := s.db.ExecContext(ctx,
		`UPDATE media SET status = ? WHERE id = ? AND status = 'deleting'`, previousStatus, mediaID)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrInvalidState
	}
	return nil
}

func (s *Store) listMediaByStatus(ctx context.Context, status string, limit int) ([]Media, error) {
	if limit <= 0 {
		limit = 100
	}
	rows, err := s.db.QueryContext(ctx,
		`SELECT id FROM media WHERE status = ? ORDER BY updated_at ASC, id ASC LIMIT ?`, status, limit)
	if err != nil {
		return nil, err
	}
	var ids []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			rows.Close()
			return nil, err
		}
		ids = append(ids, id)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, err
	}
	rows.Close()
	out := make([]Media, 0, len(ids))
	for _, id := range ids {
		m, err := loadMediaByIDQ(ctx, s.db, id)
		if err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, nil
}

func (s *Store) ListPurgingMedia(ctx context.Context, limit int) ([]Media, error) {
	return s.listMediaByStatus(ctx, "purging", limit)
}

func (s *Store) ListDeletingMedia(ctx context.Context, limit int) ([]Media, error) {
	return s.listMediaByStatus(ctx, "deleting", limit)
}

func (s *Store) ListAccountActiveUploads(ctx context.Context, accountID string) ([]UploadSession, error) {
	rows, err := s.db.QueryContext(ctx,
		`SELECT `+uploadSessionColumns+` FROM upload_sessions
		  WHERE account_id = ? AND status = 'active'
		  ORDER BY created_at ASC, id ASC`, accountID)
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
