package store

import (
	"context"
	"database/sql"
)

func (s *Store) ListDeletedAccounts(ctx context.Context, limit int) ([]Account, error) {
	if limit <= 0 {
		limit = 100
	}
	rows, err := s.db.QueryContext(ctx,
		`SELECT id FROM accounts
		  WHERE status = 'deleted' AND deleted_at IS NOT NULL
		  ORDER BY deleted_at ASC, id ASC LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Account
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, Account{ID: id})
	}
	return out, rows.Err()
}

func (s *Store) ListAccountObjectKeys(ctx context.Context, accountID string) ([]string, error) {
	rows, err := s.db.QueryContext(ctx,
		`SELECT mv.object_key
		   FROM media_variants mv
		   JOIN media m ON m.id = mv.media_id
		  WHERE m.account_id = ?
		  ORDER BY mv.object_key ASC`, accountID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var key string
		if err := rows.Scan(&key); err != nil {
			return nil, err
		}
		out = append(out, key)
	}
	return out, rows.Err()
}

func (s *Store) PurgeDeletedAccount(ctx context.Context, accountID string) error {
	return s.withTx(ctx, func(tx *sql.Tx) error {
		if _, err := tx.ExecContext(ctx, `DELETE FROM vault_changes WHERE account_id = ?`, accountID); err != nil {
			return err
		}
		res, err := tx.ExecContext(ctx,
			`DELETE FROM accounts WHERE id = ? AND status = 'deleted'`, accountID)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return ErrNotFound
		}
		return nil
	})
}
