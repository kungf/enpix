package store_test

import (
	"context"
	"errors"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"enpix/server/internal/store"
)

const testQuota = int64(100)

func newTestStore(t *testing.T) *store.Store {
	t.Helper()
	dbPath := filepath.Join(t.TempDir(), "enpix-test.db")
	st, err := store.Open(dbPath)
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	if err := st.Migrate(context.Background()); err != nil {
		t.Fatalf("migrate: %v", err)
	}
	return st
}

func authAccount(t *testing.T, st *store.Store) (store.Account, store.Vault, store.Device) {
	t.Helper()
	ctx := context.Background()
	acc, vault, err := st.EnsureAccountAndVault(ctx, "Alice@Example.com", "Alice", "local", "free", testQuota)
	if err != nil {
		t.Fatalf("ensure account: %v", err)
	}
	now := time.Now().UTC()
	dev, _, err := st.CreateDeviceAndSession(
		ctx, acc.ID, "iPhone", "ios",
		"access-hash-1", "refresh-hash-1",
		now.Add(time.Hour), now.Add(24*time.Hour),
	)
	if err != nil {
		t.Fatalf("create device/session: %v", err)
	}
	return acc, vault, dev
}

func startUpload(t *testing.T, st *store.Store, accID, vaultID, mediaID, variant string, size int64) store.UploadSession {
	t.Helper()
	now := time.Now().UTC()
	sess, err := st.CreateUploadSession(context.Background(), store.UploadSessionInput{
		ID:              "upload-" + variant + "-" + mediaID,
		AccountID:       accID,
		VaultID:         vaultID,
		MediaID:         mediaID,
		Variant:         variant,
		ObjectKey:       "accounts/" + accID + "/vaults/" + vaultID + "/media/" + mediaID + "/" + variant,
		BackendUploadID: "backend-" + variant,
		ExpectedSize:    size,
		PartSize:        8,
		PartCount:       int((size + 7) / 8),
		ExpiresAt:       now.Add(time.Hour),
	})
	if err != nil {
		t.Fatalf("create upload session: %v", err)
	}
	return sess
}

func TestEnsureAccountAndVaultIsIdempotent(t *testing.T) {
	st := newTestStore(t)
	ctx := context.Background()

	acc1, vault1, err := st.EnsureAccountAndVault(ctx, "Alice@Example.com", "Alice", "local", "free", testQuota)
	if err != nil {
		t.Fatalf("first ensure: %v", err)
	}
	acc2, vault2, err := st.EnsureAccountAndVault(ctx, "alice@example.com", "Alice 2", "local", "free", testQuota)
	if err != nil {
		t.Fatalf("second ensure: %v", err)
	}
	if acc1.ID != acc2.ID {
		t.Fatalf("expected same account, got %s and %s", acc1.ID, acc2.ID)
	}
	if acc1.Email != "alice@example.com" {
		t.Fatalf("expected normalized email, got %q", acc1.Email)
	}
	if vault1.ID != vault2.ID {
		t.Fatalf("expected same vault, got %s and %s", vault1.ID, vault2.ID)
	}
	if acc1.QuotaBytes != testQuota || acc1.UsedBytes != 0 || acc1.ReservedBytes != 0 {
		t.Fatalf("unexpected account quota: %+v", acc1)
	}

	devices, err := st.ListDevices(ctx, acc1.ID)
	if err != nil {
		t.Fatalf("list devices: %v", err)
	}
	if len(devices) != 0 {
		t.Fatalf("expected no devices, got %d", len(devices))
	}
}

func TestSessionsAuthRotateRevoke(t *testing.T) {
	st := newTestStore(t)
	ctx := context.Background()
	acc, _, dev := authAccount(t, st)

	info, err := st.GetAuth(ctx, "access-hash-1")
	if err != nil {
		t.Fatalf("get auth: %v", err)
	}
	if info.AccountID != acc.ID || info.DeviceID != dev.ID {
		t.Fatalf("unexpected auth info: %+v", info)
	}
	if _, err := st.GetAuth(ctx, "wrong-hash"); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("expected ErrNotFound for wrong access hash, got %v", err)
	}

	now := time.Now().UTC()
	rotated, err := st.RotateSession(ctx, "refresh-hash-1", "access-hash-2", "refresh-hash-2",
		now.Add(time.Hour), now.Add(48*time.Hour))
	if err != nil {
		t.Fatalf("rotate session: %v", err)
	}
	if rotated.ID == "" {
		t.Fatal("expected rotated session id")
	}
	if _, err := st.GetAuth(ctx, "access-hash-1"); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("old access token should be invalid, got %v", err)
	}
	if _, err := st.GetAuth(ctx, "access-hash-2"); err != nil {
		t.Fatalf("new access token should work: %v", err)
	}
	if _, err := st.RotateSession(ctx, "refresh-hash-1", "a3", "r3",
		now.Add(time.Hour), now.Add(48*time.Hour)); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("old refresh token should be invalid, got %v", err)
	}

	if err := st.RevokeSession(ctx, rotated.ID); err != nil {
		t.Fatalf("revoke session: %v", err)
	}
	if _, err := st.GetAuth(ctx, "access-hash-2"); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("revoked access token should be invalid, got %v", err)
	}

	now = time.Now().UTC()
	_, _, err = st.CreateDeviceAndSession(ctx, acc.ID, "iPad", "ios", "access-hash-3", "refresh-hash-3",
		now.Add(time.Hour), now.Add(24*time.Hour))
	if err != nil {
		t.Fatalf("create second session: %v", err)
	}
	if err := st.RevokeDevice(ctx, acc.ID, dev.ID); err != nil {
		t.Fatalf("revoke device: %v", err)
	}
	if _, err := st.GetAuth(ctx, "access-hash-3"); err != nil {
		t.Fatalf("revoking original device should not affect new device: %v", err)
	}
	devices, err := st.ListDevices(ctx, acc.ID)
	if err != nil {
		t.Fatalf("list devices: %v", err)
	}
	if len(devices) != 1 || devices[0].Name != "iPad" {
		t.Fatalf("expected only iPad active device, got %+v", devices)
	}
	if err := st.RevokeDevice(ctx, acc.ID, "missing-device"); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("expected ErrNotFound for missing device, got %v", err)
	}
}

func TestKeystoreVersionsConflict(t *testing.T) {
	st := newTestStore(t)
	ctx := context.Background()
	acc, vault, dev := authAccount(t, st)

	if _, err := st.GetKeystore(ctx, acc.ID, vault.ID); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("expected ErrNotFound for empty keystore, got %v", err)
	}
	v1, err := st.PutKeystore(ctx, acc.ID, vault.ID, dev.ID, 0, []byte(`{"v":1}`))
	if err != nil {
		t.Fatalf("put keystore v1: %v", err)
	}
	if v1.Version != 1 {
		t.Fatalf("expected version 1, got %d", v1.Version)
	}
	if _, err := st.PutKeystore(ctx, acc.ID, vault.ID, dev.ID, 0, []byte(`{"v":2}`)); !errors.Is(err, store.ErrConflict) {
		t.Fatalf("expected conflict for stale baseVersion, got %v", err)
	}
	v2, err := st.PutKeystore(ctx, acc.ID, vault.ID, dev.ID, 1, []byte(`{"v":2}`))
	if err != nil {
		t.Fatalf("put keystore v2: %v", err)
	}
	if v2.Version != 2 {
		t.Fatalf("expected version 2, got %d", v2.Version)
	}
	latest, err := st.GetKeystore(ctx, acc.ID, vault.ID)
	if err != nil {
		t.Fatalf("get keystore: %v", err)
	}
	if latest.Version != 2 || string(latest.Payload) != `{"v":2}` {
		t.Fatalf("unexpected latest keystore: %+v", latest)
	}

	otherAcc, _, err := st.EnsureAccountAndVault(ctx, "bob@example.com", "Bob", "local", "free", testQuota)
	if err != nil {
		t.Fatalf("create other account: %v", err)
	}
	if _, err := st.GetKeystore(ctx, otherAcc.ID, vault.ID); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("cross-account keystore access should be not found, got %v", err)
	}
	if _, err := st.PutKeystore(ctx, otherAcc.ID, vault.ID, dev.ID, 2, []byte(`x`)); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("cross-account keystore write should be not found, got %v", err)
	}
}

func TestMediaUploadQuotaAndSync(t *testing.T) {
	st := newTestStore(t)
	ctx := context.Background()
	acc, vault, _ := authAccount(t, st)

	media1, created, err := st.CreateMedia(ctx, acc.ID, vault.ID, []byte("enc-meta-1"), "client-ref-1")
	if err != nil || !created {
		t.Fatalf("create media1: created=%v err=%v", created, err)
	}
	if media1.Status != "pending" || media1.Version != 1 {
		t.Fatalf("unexpected pending media: %+v", media1)
	}
	dup, created, err := st.CreateMedia(ctx, acc.ID, vault.ID, []byte("enc-meta-1"), "client-ref-1")
	if err != nil {
		t.Fatalf("idempotent create media: %v", err)
	}
	if created || dup.ID != media1.ID {
		t.Fatalf("expected idempotent media return, got created=%v id=%s", created, dup.ID)
	}

	sess1 := startUpload(t, st, acc.ID, vault.ID, media1.ID, "original", 60)
	usage, err := st.GetUsage(ctx, acc.ID)
	if err != nil {
		t.Fatalf("usage: %v", err)
	}
	if usage.ReservedBytes != 60 || usage.UsedBytes != 0 {
		t.Fatalf("expected 60 reserved, got %+v", usage)
	}

	media2, _, err := st.CreateMedia(ctx, acc.ID, vault.ID, []byte("enc-meta-2"), "")
	if err != nil {
		t.Fatalf("create media2: %v", err)
	}
	now := time.Now().UTC()
	_, err = st.CreateUploadSession(ctx, store.UploadSessionInput{
		ID: "upload-over", AccountID: acc.ID, VaultID: vault.ID, MediaID: media2.ID,
		Variant: "original", ObjectKey: "k-over", BackendUploadID: "b-over",
		ExpectedSize: 50, PartSize: 8, PartCount: 7, ExpiresAt: now.Add(time.Hour),
	})
	if !errors.Is(err, store.ErrQuotaExceeded) {
		t.Fatalf("expected ErrQuotaExceeded, got %v", err)
	}

	completed, err := st.CompleteUploadSession(ctx, acc.ID, vault.ID, sess1.ID, "etag-1", 60, now)
	if err != nil {
		t.Fatalf("complete upload: %v", err)
	}
	if completed.Status != "active" || completed.Version != 2 || completed.SizeBytes != 60 {
		t.Fatalf("unexpected completed media: %+v", completed)
	}
	if len(completed.Variants) != 1 || completed.Variants[0].Variant != "original" {
		t.Fatalf("expected original variant, got %+v", completed.Variants)
	}
	usage, err = st.GetUsage(ctx, acc.ID)
	if err != nil {
		t.Fatalf("usage after complete: %v", err)
	}
	if usage.UsedBytes != 60 || usage.ReservedBytes != 0 {
		t.Fatalf("expected used=60 reserved=0, got %+v", usage)
	}

	thumbSess := startUpload(t, st, acc.ID, vault.ID, media1.ID, "thumb", 20)
	completed, err = st.CompleteUploadSession(ctx, acc.ID, vault.ID, thumbSess.ID, "etag-thumb", 20, now)
	if err != nil {
		t.Fatalf("complete thumb upload: %v", err)
	}
	if completed.Version != 3 || completed.SizeBytes != 80 || len(completed.Variants) != 2 {
		t.Fatalf("unexpected media after thumb: %+v", completed)
	}

	changes, seq, hasMore, err := st.SyncChanges(ctx, acc.ID, vault.ID, 0, 1)
	if err != nil {
		t.Fatalf("sync page 1: %v", err)
	}
	if len(changes) != 1 || !hasMore || seq <= 0 {
		t.Fatalf("unexpected sync page 1: changes=%d seq=%d hasMore=%v", len(changes), seq, hasMore)
	}
	all, nextSeq, hasMore, err := st.SyncChanges(ctx, acc.ID, vault.ID, 0, 10)
	if err != nil {
		t.Fatalf("sync all: %v", err)
	}
	if len(all) != 2 || hasMore || nextSeq <= 0 {
		t.Fatalf("expected 2 changes, got %d hasMore=%v nextSeq=%d", len(all), hasMore, nextSeq)
	}

	purgeAfter := now.Add(30 * 24 * time.Hour)
	trashed, err := st.TrashMedia(ctx, acc.ID, vault.ID, media1.ID, now, purgeAfter)
	if err != nil {
		t.Fatalf("trash media: %v", err)
	}
	if trashed.Status != "trashed" || trashed.Version != 4 || trashed.TrashedAt == nil {
		t.Fatalf("unexpected trashed media: %+v", trashed)
	}
	usage, err = st.GetUsage(ctx, acc.ID)
	if err != nil {
		t.Fatalf("usage after trash: %v", err)
	}
	if usage.UsedBytes != 80 || usage.TrashBytes != 80 {
		t.Fatalf("expected trash bytes counted in used, got %+v", usage)
	}
	restored, err := st.RestoreMedia(ctx, acc.ID, vault.ID, media1.ID, now)
	if err != nil {
		t.Fatalf("restore media: %v", err)
	}
	if restored.Status != "active" || restored.Version != 5 || restored.TrashedAt != nil {
		t.Fatalf("unexpected restored media: %+v", restored)
	}
	if _, err := st.TrashMedia(ctx, acc.ID, vault.ID, media1.ID, now, purgeAfter); err != nil {
		t.Fatalf("trash again: %v", err)
	}
	if err := st.DeleteMedia(ctx, acc.ID, vault.ID, media1.ID, now); err != nil {
		t.Fatalf("delete media: %v", err)
	}
	if _, err := st.GetMedia(ctx, acc.ID, vault.ID, media1.ID); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("deleted media should be not found, got %v", err)
	}
	usage, err = st.GetUsage(ctx, acc.ID)
	if err != nil {
		t.Fatalf("usage after delete: %v", err)
	}
	if usage.UsedBytes != 0 || usage.TrashBytes != 0 {
		t.Fatalf("expected usage released, got %+v", usage)
	}
	all, _, _, err = st.SyncChanges(ctx, acc.ID, vault.ID, 0, 20)
	if err != nil {
		t.Fatalf("sync after delete: %v", err)
	}
	if len(all) != 6 {
		t.Fatalf("expected 6 changes, got %d", len(all))
	}
	last := string(all[len(all)-1].Snapshot)
	if !contains(last, `"op":"delete"`) || !contains(last, media1.ID) {
		t.Fatalf("expected delete tombstone, got %s", last)
	}
}

func TestConcurrentQuotaReservation(t *testing.T) {
	st := newTestStore(t)
	ctx := context.Background()
	acc, vault, _ := authAccount(t, st)

	m1, _, err := st.CreateMedia(ctx, acc.ID, vault.ID, []byte("m1"), "c1")
	if err != nil {
		t.Fatalf("create m1: %v", err)
	}
	m2, _, err := st.CreateMedia(ctx, acc.ID, vault.ID, []byte("m2"), "c2")
	if err != nil {
		t.Fatalf("create m2: %v", err)
	}

	var wg sync.WaitGroup
	errs := make(chan error, 2)
	for _, mediaID := range []string{m1.ID, m2.ID} {
		wg.Add(1)
		go func(mediaID string) {
			defer wg.Done()
			now := time.Now().UTC()
			_, err := st.CreateUploadSession(ctx, store.UploadSessionInput{
				ID: "concurrent-" + mediaID, AccountID: acc.ID, VaultID: vault.ID, MediaID: mediaID,
				Variant: "original", ObjectKey: "k-" + mediaID, BackendUploadID: "b-" + mediaID,
				ExpectedSize: 60, PartSize: 8, PartCount: 8, ExpiresAt: now.Add(time.Hour),
			})
			errs <- err
		}(mediaID)
	}
	wg.Wait()
	close(errs)

	okCount := 0
	quotaCount := 0
	for err := range errs {
		switch {
		case err == nil:
			okCount++
		case errors.Is(err, store.ErrQuotaExceeded):
			quotaCount++
		default:
			t.Fatalf("unexpected error: %v", err)
		}
	}
	if okCount != 1 || quotaCount != 1 {
		t.Fatalf("expected one success and one quota exceeded, got ok=%d quota=%d", okCount, quotaCount)
	}
	usage, err := st.GetUsage(ctx, acc.ID)
	if err != nil {
		t.Fatalf("usage: %v", err)
	}
	if usage.ReservedBytes != 60 {
		t.Fatalf("expected 60 reserved, got %+v", usage)
	}
}

func TestExpireUploadAndTrashPurgeStates(t *testing.T) {
	st := newTestStore(t)
	ctx := context.Background()
	acc, vault, _ := authAccount(t, st)
	now := time.Now().UTC()

	media, _, err := st.CreateMedia(ctx, acc.ID, vault.ID, []byte("m"), "c")
	if err != nil {
		t.Fatalf("create media: %v", err)
	}
	sess, err := st.CreateUploadSession(ctx, store.UploadSessionInput{
		ID: "expired-upload", AccountID: acc.ID, VaultID: vault.ID, MediaID: media.ID,
		Variant: "original", ObjectKey: "k", BackendUploadID: "b",
		ExpectedSize: 30, PartSize: 8, PartCount: 4, ExpiresAt: now.Add(-time.Minute),
	})
	if err != nil {
		t.Fatalf("create expired session: %v", err)
	}
	expired, err := st.ListExpiredUploadSessions(ctx, now, 10)
	if err != nil || len(expired) != 1 || expired[0].ID != sess.ID {
		t.Fatalf("list expired: len=%d err=%v", len(expired), err)
	}
	if err := st.ExpireUploadSession(ctx, sess.ID, now); err != nil {
		t.Fatalf("expire upload: %v", err)
	}
	usage, err := st.GetUsage(ctx, acc.ID)
	if err != nil {
		t.Fatalf("usage: %v", err)
	}
	if usage.ReservedBytes != 0 {
		t.Fatalf("expected reservation released, got %+v", usage)
	}
	if _, err := st.GetUploadSession(ctx, acc.ID, vault.ID, sess.ID); err != nil {
		t.Fatalf("get expired session: %v", err)
	}

	okSess := startUpload(t, st, acc.ID, vault.ID, media.ID, "original", 40)
	if _, err := st.CompleteUploadSession(ctx, acc.ID, vault.ID, okSess.ID, "etag", 40, now); err != nil {
		t.Fatalf("complete upload: %v", err)
	}
	if _, err := st.TrashMedia(ctx, acc.ID, vault.ID, media.ID, now, now.Add(-time.Minute)); err != nil {
		t.Fatalf("trash media due: %v", err)
	}
	due, err := st.ListTrashDue(ctx, now, 10)
	if err != nil || len(due) != 1 || due[0].ID != media.ID {
		t.Fatalf("list trash due: len=%d err=%v", len(due), err)
	}
	if err := st.BeginPurgeMedia(ctx, media.ID); err != nil {
		t.Fatalf("begin purge: %v", err)
	}
	if _, err := st.RestoreMedia(ctx, acc.ID, vault.ID, media.ID, now); !errors.Is(err, store.ErrInvalidState) {
		t.Fatalf("restore while purging should fail, got %v", err)
	}
	if err := st.RevertPurgeMedia(ctx, media.ID); err != nil {
		t.Fatalf("revert purge: %v", err)
	}
	if err := st.BeginPurgeMedia(ctx, media.ID); err != nil {
		t.Fatalf("begin purge again: %v", err)
	}
	if err := st.CompletePurgeMedia(ctx, media.ID, now); err != nil {
		t.Fatalf("complete purge: %v", err)
	}
	if _, err := st.GetMedia(ctx, acc.ID, vault.ID, media.ID); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("purged media should be missing, got %v", err)
	}
	usage, err = st.GetUsage(ctx, acc.ID)
	if err != nil {
		t.Fatalf("usage after purge: %v", err)
	}
	if usage.UsedBytes != 0 || usage.ReservedBytes != 0 {
		t.Fatalf("expected usage cleared, got %+v", usage)
	}
}

func contains(s, sub string) bool {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return true
		}
	}
	return false
}
