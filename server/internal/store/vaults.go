package store

import (
	"context"
	"database/sql"
	"errors"
	"time"
)

func (s *Store) GetKeystore(ctx context.Context, accountID, vaultID string) (KeystoreVersion, error) {
	if err := s.vaultBelongs(ctx, s.db, accountID, vaultID); err != nil {
		return KeystoreVersion{}, err
	}
	var k KeystoreVersion
	err := s.db.QueryRowContext(ctx,
		`SELECT version, vault_id, payload, created_at
		   FROM keystore_versions
		  WHERE vault_id = ? AND account_id = ?
		  ORDER BY version DESC LIMIT 1`, vaultID, accountID).
		Scan(&k.Version, &k.VaultID, &k.Payload, &k.UpdatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return KeystoreVersion{}, ErrNotFound
	}
	if err != nil {
		return KeystoreVersion{}, err
	}
	k.Payload = append([]byte(nil), k.Payload...)
	return k, nil
}

func (s *Store) PutKeystore(ctx context.Context, accountID, vaultID, deviceID string, baseVersion int, payload []byte) (KeystoreVersion, error) {
	if baseVersion < 0 || len(payload) == 0 {
		return KeystoreVersion{}, ErrValidation
	}
	now := formatTime(time.Now())
	stored := append([]byte(nil), payload...)
	var out KeystoreVersion
	err := s.withTx(ctx, func(tx *sql.Tx) error {
		if err := s.vaultBelongs(ctx, tx, accountID, vaultID); err != nil {
			return err
		}
		var latest int
		if err := tx.QueryRowContext(ctx,
			`SELECT COALESCE(MAX(version), 0) FROM keystore_versions WHERE vault_id = ?`, vaultID).
			Scan(&latest); err != nil {
			return err
		}
		if latest != baseVersion {
			return ErrConflict
		}
		version := latest + 1
		if _, err := tx.ExecContext(ctx,
			`INSERT INTO keystore_versions (id, vault_id, account_id, version, payload, device_id, created_at)
			 VALUES (?, ?, ?, ?, ?, ?, ?)`,
			NewID(), vaultID, accountID, version, stored, deviceID, now); err != nil {
			return err
		}
		// Keep the most recent 10 versions.
		if version > 10 {
			if _, err := tx.ExecContext(ctx,
				`DELETE FROM keystore_versions WHERE vault_id = ? AND version <= ?`,
				vaultID, version-10); err != nil {
				return err
			}
		}
		out = KeystoreVersion{Version: version, VaultID: vaultID, Payload: stored, UpdatedAt: now}
		return nil
	})
	return out, err
}
