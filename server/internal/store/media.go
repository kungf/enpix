package store

import (
	"context"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"sort"
	"time"
)

const mediaColumns = `id, vault_id, account_id, version, status, encrypted_meta, client_ref,
	created_at, updated_at, trashed_at, purge_after`

func scanMedia(scanner interface{ Scan(dest ...any) error }) (Media, error) {
	var m Media
	var clientRef, trashedAt, purgeAfter sql.NullString
	if err := scanner.Scan(
		&m.ID, &m.VaultID, &m.AccountID, &m.Version, &m.Status, &m.EncryptedMeta,
		&clientRef, &m.CreatedAt, &m.UpdatedAt, &trashedAt, &purgeAfter,
	); err != nil {
		return Media{}, err
	}
	m.EncryptedMeta = append([]byte(nil), m.EncryptedMeta...)
	m.ClientRef = clientRef.String
	m.TrashedAt = nullableString(trashedAt)
	m.PurgeAfter = nullableString(purgeAfter)
	return m, nil
}

func loadVariants(ctx context.Context, q dbtx, mediaID string) ([]MediaVariant, error) {
	rows, err := q.QueryContext(ctx,
		`SELECT variant, object_key, size_bytes, etag, updated_at
		   FROM media_variants
		  WHERE media_id = ?
		  ORDER BY CASE variant WHEN 'original' THEN 0 WHEN 'preview' THEN 1 ELSE 2 END, variant`, mediaID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []MediaVariant
	for rows.Next() {
		var v MediaVariant
		if err := rows.Scan(&v.Variant, &v.ObjectKey, &v.SizeBytes, &v.ETag, &v.UpdatedAt); err != nil {
			return nil, err
		}
		out = append(out, v)
	}
	return out, rows.Err()
}

func loadMediaByIDQ(ctx context.Context, q dbtx, mediaID string) (Media, error) {
	m, err := scanMedia(q.QueryRowContext(ctx,
		`SELECT `+mediaColumns+` FROM media WHERE id = ?`, mediaID))
	if errors.Is(err, sql.ErrNoRows) {
		return Media{}, ErrNotFound
	}
	if err != nil {
		return Media{}, err
	}
	variants, err := loadVariants(ctx, q, mediaID)
	if err != nil {
		return Media{}, err
	}
	m.Variants = variants
	var total int64
	for _, v := range variants {
		total += v.SizeBytes
	}
	m.SizeBytes = total
	return m, nil
}

func loadMediaQ(ctx context.Context, q dbtx, accountID, vaultID, mediaID string) (Media, error) {
	m, err := loadMediaByIDQ(ctx, q, mediaID)
	if err != nil {
		return Media{}, err
	}
	if m.AccountID != accountID || m.VaultID != vaultID {
		return Media{}, ErrNotFound
	}
	return m, nil
}

func ToMediaView(m Media) MediaView {
	return mediaView(m)
}

func mediaView(m Media) MediaView {
	variants := make([]MediaVariantView, 0, len(m.Variants))
	sorted := append([]MediaVariant(nil), m.Variants...)
	sort.SliceStable(sorted, func(i, j int) bool {
		order := func(v string) int {
			switch v {
			case "original":
				return 0
			case "preview":
				return 1
			default:
				return 2
			}
		}
		return order(sorted[i].Variant) < order(sorted[j].Variant)
	})
	for _, v := range sorted {
		variants = append(variants, MediaVariantView{Variant: v.Variant, SizeBytes: v.SizeBytes})
	}
	return MediaView{
		MediaID:       m.ID,
		Version:       m.Version,
		Status:        m.Status,
		EncryptedMeta: base64.StdEncoding.EncodeToString(m.EncryptedMeta),
		SizeBytes:     m.SizeBytes,
		Variants:      variants,
		CreatedAt:     m.CreatedAt,
		UpdatedAt:     m.UpdatedAt,
		TrashedAt:     m.TrashedAt,
		PurgeAfter:    m.PurgeAfter,
	}
}

func appendChangeTx(ctx context.Context, tx *sql.Tx, m Media, op string, now string, deleted bool) error {
	view := mediaView(m)
	change := MediaChange{Op: op, MediaView: view}
	if deleted {
		change.Status = "deleted"
		change.EncryptedMeta = ""
		change.Variants = []MediaVariantView{}
		change.SizeBytes = 0
		change.DeletedAt = &now
	}
	raw, err := json.Marshal(change)
	if err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx,
		`INSERT INTO vault_changes (vault_id, account_id, media_id, op, snapshot, created_at)
		 VALUES (?, ?, ?, ?, ?, ?)`,
		m.VaultID, m.AccountID, m.ID, op, string(raw), now)
	return err
}

func (s *Store) CreateMedia(ctx context.Context, accountID, vaultID string, encryptedMeta []byte, clientRef string) (Media, bool, error) {
	if len(encryptedMeta) == 0 {
		return Media{}, false, ErrValidation
	}
	stored := append([]byte(nil), encryptedMeta...)
	now := formatTime(time.Now())
	var out Media
	created := false
	err := s.withTx(ctx, func(tx *sql.Tx) error {
		if err := s.vaultBelongs(ctx, tx, accountID, vaultID); err != nil {
			return err
		}
		if clientRef != "" {
			var existingID string
			err := tx.QueryRowContext(ctx,
				`SELECT id FROM media WHERE vault_id = ? AND client_ref = ?`, vaultID, clientRef).
				Scan(&existingID)
			if err == nil {
				m, err := loadMediaByIDQ(ctx, tx, existingID)
				if err != nil {
					return err
				}
				out = m
				created = false
				return nil
			}
			if !errors.Is(err, sql.ErrNoRows) {
				return err
			}
		}
		id := NewID()
		var ref any
		if clientRef != "" {
			ref = clientRef
		}
		if _, err := tx.ExecContext(ctx,
			`INSERT INTO media (id, vault_id, account_id, version, status, encrypted_meta, client_ref, created_at, updated_at)
			 VALUES (?, ?, ?, 1, 'pending', ?, ?, ?, ?)`,
			id, vaultID, accountID, stored, ref, now, now); err != nil {
			return err
		}
		m, err := loadMediaByIDQ(ctx, tx, id)
		if err != nil {
			return err
		}
		out = m
		created = true
		return nil
	})
	return out, created, err
}

func (s *Store) GetMedia(ctx context.Context, accountID, vaultID, mediaID string) (Media, error) {
	if err := s.vaultBelongs(ctx, s.db, accountID, vaultID); err != nil {
		return Media{}, err
	}
	return loadMediaQ(ctx, s.db, accountID, vaultID, mediaID)
}

func hasActiveUploads(ctx context.Context, q dbtx, mediaID, nowStr string) (bool, error) {
	var n int
	if err := q.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM upload_sessions
		  WHERE media_id = ? AND status = 'active' AND expires_at > ?`, mediaID, nowStr).
		Scan(&n); err != nil {
		return false, err
	}
	return n > 0, nil
}

func (s *Store) TrashMedia(ctx context.Context, accountID, vaultID, mediaID string, now, purgeAfter time.Time) (Media, error) {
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
		if m.Status == "trashed" {
			out = m
			return nil
		}
		if m.Status != "active" {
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
			`UPDATE media SET status = 'trashed', version = version + 1, updated_at = ?,
			        trashed_at = ?, purge_after = ? WHERE id = ?`,
			nowStr, nowStr, formatTime(purgeAfter), mediaID); err != nil {
			return err
		}
		updated, err := loadMediaByIDQ(ctx, tx, mediaID)
		if err != nil {
			return err
		}
		if err := appendChangeTx(ctx, tx, updated, "upsert", nowStr, false); err != nil {
			return err
		}
		out = updated
		return nil
	})
	return out, err
}

func (s *Store) RestoreMedia(ctx context.Context, accountID, vaultID, mediaID string, now time.Time) (Media, error) {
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
		if m.Status != "trashed" {
			return ErrInvalidState
		}
		if _, err := tx.ExecContext(ctx,
			`UPDATE media SET status = 'active', version = version + 1, updated_at = ?,
			        trashed_at = NULL, purge_after = NULL WHERE id = ?`,
			nowStr, mediaID); err != nil {
			return err
		}
		updated, err := loadMediaByIDQ(ctx, tx, mediaID)
		if err != nil {
			return err
		}
		if err := appendChangeTx(ctx, tx, updated, "upsert", nowStr, false); err != nil {
			return err
		}
		out = updated
		return nil
	})
	return out, err
}

func (s *Store) DeleteMedia(ctx context.Context, accountID, vaultID, mediaID string, now time.Time) error {
	nowStr := formatTime(now)
	return s.withTx(ctx, func(tx *sql.Tx) error {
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
			`UPDATE accounts
			    SET used_bytes = CASE WHEN used_bytes >= ? THEN used_bytes - ? ELSE 0 END,
			        updated_at = ?
			  WHERE id = ?`, m.SizeBytes, m.SizeBytes, nowStr, accountID); err != nil {
			return err
		}
		m.Version++
		m.UpdatedAt = nowStr
		if err := appendChangeTx(ctx, tx, m, "delete", nowStr, true); err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx, `DELETE FROM media WHERE id = ?`, mediaID)
		return err
	})
}

func (s *Store) SyncChanges(ctx context.Context, accountID, vaultID string, afterSeq int64, limit int) ([]Change, int64, bool, error) {
	if limit <= 0 {
		limit = 100
	}
	if err := s.vaultBelongs(ctx, s.db, accountID, vaultID); err != nil {
		return nil, 0, false, err
	}
	rows, err := s.db.QueryContext(ctx,
		`SELECT seq, snapshot FROM vault_changes
		  WHERE vault_id = ? AND seq > ?
		  ORDER BY seq ASC LIMIT ?`, vaultID, afterSeq, limit+1)
	if err != nil {
		return nil, 0, false, err
	}
	defer rows.Close()
	var out []Change
	for rows.Next() {
		var c Change
		var snapshot string
		if err := rows.Scan(&c.Seq, &snapshot); err != nil {
			return nil, 0, false, err
		}
		c.Snapshot = json.RawMessage(snapshot)
		out = append(out, c)
	}
	if err := rows.Err(); err != nil {
		return nil, 0, false, err
	}
	hasMore := len(out) > limit
	if hasMore {
		out = out[:limit]
	}
	nextSeq := afterSeq
	if len(out) > 0 {
		nextSeq = out[len(out)-1].Seq
	}
	return out, nextSeq, hasMore, nil
}

func (s *Store) ListTrashDue(ctx context.Context, now time.Time, limit int) ([]Media, error) {
	if limit <= 0 {
		limit = 100
	}
	rows, err := s.db.QueryContext(ctx,
		`SELECT id FROM media
		  WHERE status = 'trashed' AND purge_after IS NOT NULL AND purge_after <= ?
		  ORDER BY purge_after ASC LIMIT ?`, formatTime(now), limit)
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

func (s *Store) BeginPurgeMedia(ctx context.Context, mediaID string) error {
	res, err := s.db.ExecContext(ctx,
		`UPDATE media SET status = 'purging' WHERE id = ? AND status = 'trashed'`, mediaID)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrInvalidState
	}
	return nil
}

func (s *Store) RevertPurgeMedia(ctx context.Context, mediaID string) error {
	res, err := s.db.ExecContext(ctx,
		`UPDATE media SET status = 'trashed' WHERE id = ? AND status = 'purging'`, mediaID)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrInvalidState
	}
	return nil
}

func (s *Store) CompletePurgeMedia(ctx context.Context, mediaID string, now time.Time) error {
	nowStr := formatTime(now)
	return s.withTx(ctx, func(tx *sql.Tx) error {
		m, err := loadMediaByIDQ(ctx, tx, mediaID)
		if err != nil {
			return err
		}
		if m.Status != "purging" && m.Status != "deleting" {
			return ErrInvalidState
		}
		if _, err := tx.ExecContext(ctx,
			`UPDATE accounts
			    SET used_bytes = CASE WHEN used_bytes >= ? THEN used_bytes - ? ELSE 0 END,
			        updated_at = ?
			  WHERE id = ?`, m.SizeBytes, m.SizeBytes, nowStr, m.AccountID); err != nil {
			return err
		}
		m.Version++
		m.UpdatedAt = nowStr
		if err := appendChangeTx(ctx, tx, m, "delete", nowStr, true); err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx, `DELETE FROM media WHERE id = ?`, mediaID)
		return err
	})
}
