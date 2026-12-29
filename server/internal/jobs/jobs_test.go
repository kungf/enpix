package jobs_test

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"enpix/server/internal/jobs"
	"enpix/server/internal/store"
	"enpix/server/internal/testutil"
)

func newStoreAndAccount(t *testing.T) (*store.Store, store.Account, store.Vault) {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "jobs.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	ctx := context.Background()
	if err := st.Migrate(ctx); err != nil {
		t.Fatalf("migrate: %v", err)
	}
	acc, vault, err := st.EnsureAccountAndVault(ctx, "alice@example.com", "Alice", "local", "free", 100)
	if err != nil {
		t.Fatalf("ensure account: %v", err)
	}
	return st, acc, vault
}

func TestRunOnceExpiresUploads(t *testing.T) {
	st, acc, vault := newStoreAndAccount(t)
	ctx := context.Background()
	now := time.Now().UTC()

	media, _, err := st.CreateMedia(ctx, acc.ID, vault.ID, []byte("meta"), "ref")
	if err != nil {
		t.Fatalf("create media: %v", err)
	}
	sess, err := st.CreateUploadSession(ctx, store.UploadSessionInput{
		ID: "expired-1", AccountID: acc.ID, VaultID: vault.ID, MediaID: media.ID,
		Variant: "original", ObjectKey: "k-expired", BackendUploadID: "backend-expired",
		ExpectedSize: 30, PartSize: 8, PartCount: 4, ExpiresAt: now.Add(-time.Minute),
	})
	if err != nil {
		t.Fatalf("create upload: %v", err)
	}
	fake := testutil.NewFakeObjectStore()
	runner := jobs.New(st, fake)
	if err := runner.RunOnceAt(ctx, now); err != nil {
		t.Fatalf("run jobs: %v", err)
	}
	if fake.AbortCalls != 1 {
		t.Fatalf("expected abort call, got %d", fake.AbortCalls)
	}
	updated, err := st.GetUploadSession(ctx, acc.ID, vault.ID, sess.ID)
	if err != nil {
		t.Fatalf("get upload: %v", err)
	}
	if updated.Status != "expired" {
		t.Fatalf("expected expired status, got %s", updated.Status)
	}
	usage, err := st.GetUsage(ctx, acc.ID)
	if err != nil {
		t.Fatalf("usage: %v", err)
	}
	if usage.ReservedBytes != 0 {
		t.Fatalf("expected reserved released, got %+v", usage)
	}
}

func TestRunOncePurgesTrashAndWritesTombstone(t *testing.T) {
	st, acc, vault := newStoreAndAccount(t)
	ctx := context.Background()
	now := time.Now().UTC()

	media, _, err := st.CreateMedia(ctx, acc.ID, vault.ID, []byte("meta"), "ref")
	if err != nil {
		t.Fatalf("create media: %v", err)
	}
	sess, err := st.CreateUploadSession(ctx, store.UploadSessionInput{
		ID: "upload-1", AccountID: acc.ID, VaultID: vault.ID, MediaID: media.ID,
		Variant: "original", ObjectKey: "k-purge", BackendUploadID: "backend-1",
		ExpectedSize: 40, PartSize: 8, PartCount: 5, ExpiresAt: now.Add(time.Hour),
	})
	if err != nil {
		t.Fatalf("create upload: %v", err)
	}
	if _, err := st.CompleteUploadSession(ctx, acc.ID, vault.ID, sess.ID, "etag", 40, now); err != nil {
		t.Fatalf("complete upload: %v", err)
	}
	if _, err := st.TrashMedia(ctx, acc.ID, vault.ID, media.ID, now, now.Add(-time.Minute)); err != nil {
		t.Fatalf("trash media: %v", err)
	}

	fake := testutil.NewFakeObjectStore()
	runner := jobs.New(st, fake)
	if err := runner.RunOnceAt(ctx, now); err != nil {
		t.Fatalf("run jobs: %v", err)
	}
	if len(fake.Deleted) != 1 || fake.Deleted[0] != "k-purge" {
		t.Fatalf("expected purge delete of k-purge, got %+v", fake.Deleted)
	}
	if _, err := st.GetMedia(ctx, acc.ID, vault.ID, media.ID); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("expected media purged, got %v", err)
	}
	usage, err := st.GetUsage(ctx, acc.ID)
	if err != nil {
		t.Fatalf("usage: %v", err)
	}
	if usage.UsedBytes != 0 || usage.TrashBytes != 0 {
		t.Fatalf("expected usage released, got %+v", usage)
	}
	changes, _, _, err := st.SyncChanges(ctx, acc.ID, vault.ID, 0, 20)
	if err != nil {
		t.Fatalf("sync: %v", err)
	}
	if len(changes) != 3 {
		t.Fatalf("expected complete + trash + delete changes, got %d", len(changes))
	}
	if !contains(string(changes[2].Snapshot), `"op":"delete"`) || !contains(string(changes[2].Snapshot), `"variants":[]`) {
		t.Fatalf("expected delete tombstone with empty variants, got %s", changes[2].Snapshot)
	}
}

func TestPurgeFailureKeepsMediaRetryable(t *testing.T) {
	st, acc, vault := newStoreAndAccount(t)
	ctx := context.Background()
	now := time.Now().UTC()

	media, _, err := st.CreateMedia(ctx, acc.ID, vault.ID, []byte("meta"), "ref")
	if err != nil {
		t.Fatalf("create media: %v", err)
	}
	sess, err := st.CreateUploadSession(ctx, store.UploadSessionInput{
		ID: "upload-1", AccountID: acc.ID, VaultID: vault.ID, MediaID: media.ID,
		Variant: "original", ObjectKey: "k-purge", BackendUploadID: "backend-1",
		ExpectedSize: 40, PartSize: 8, PartCount: 5, ExpiresAt: now.Add(time.Hour),
	})
	if err != nil {
		t.Fatalf("create upload: %v", err)
	}
	if _, err := st.CompleteUploadSession(ctx, acc.ID, vault.ID, sess.ID, "etag", 40, now); err != nil {
		t.Fatalf("complete upload: %v", err)
	}
	if _, err := st.TrashMedia(ctx, acc.ID, vault.ID, media.ID, now, now.Add(-time.Minute)); err != nil {
		t.Fatalf("trash media: %v", err)
	}

	fake := testutil.NewFakeObjectStore()
	fake.FailDelete = errors.New("storage down")
	runner := jobs.New(st, fake)
	if err := runner.RunOnceAt(ctx, now); err == nil {
		t.Fatal("expected purge error")
	}
	still, err := st.GetMedia(ctx, acc.ID, vault.ID, media.ID)
	if err != nil {
		t.Fatalf("media should still exist: %v", err)
	}
	if still.Status != "purging" {
		t.Fatalf("expected media to remain purging for retry, got %s", still.Status)
	}

	fake.FailDelete = nil
	if err := runner.RunOnceAt(ctx, now); err != nil {
		t.Fatalf("retry purge: %v", err)
	}
	if _, err := st.GetMedia(ctx, acc.ID, vault.ID, media.ID); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("expected media purged on retry, got %v", err)
	}
}

func TestRunOncePurgesDeletedAccount(t *testing.T) {
	st, acc, vault := newStoreAndAccount(t)
	ctx := context.Background()
	now := time.Now().UTC()

	media, _, err := st.CreateMedia(ctx, acc.ID, vault.ID, []byte("meta"), "ref")
	if err != nil {
		t.Fatalf("create media: %v", err)
	}
	sess, err := st.CreateUploadSession(ctx, store.UploadSessionInput{
		ID: "upload-1", AccountID: acc.ID, VaultID: vault.ID, MediaID: media.ID,
		Variant: "original", ObjectKey: "k-account", BackendUploadID: "backend-1",
		ExpectedSize: 40, PartSize: 8, PartCount: 5, ExpiresAt: now.Add(time.Hour),
	})
	if err != nil {
		t.Fatalf("create upload: %v", err)
	}
	if _, err := st.CompleteUploadSession(ctx, acc.ID, vault.ID, sess.ID, "etag", 40, now); err != nil {
		t.Fatalf("complete upload: %v", err)
	}
	if err := st.DeleteAccount(ctx, acc.ID); err != nil {
		t.Fatalf("delete account: %v", err)
	}
	fake := testutil.NewFakeObjectStore()
	runner := jobs.New(st, fake)
	if err := runner.RunOnceAt(ctx, now); err != nil {
		t.Fatalf("run jobs: %v", err)
	}
	if len(fake.Deleted) != 1 || fake.Deleted[0] != "k-account" {
		t.Fatalf("expected account objects deleted, got %+v", fake.Deleted)
	}
	if _, err := st.GetAccount(ctx, acc.ID); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("expected account purged, got %v", err)
	}
}

func TestDeletedAccountPurgeFailureRetries(t *testing.T) {
	st, acc, vault := newStoreAndAccount(t)
	ctx := context.Background()
	now := time.Now().UTC()

	media, _, err := st.CreateMedia(ctx, acc.ID, vault.ID, []byte("meta"), "ref")
	if err != nil {
		t.Fatalf("create media: %v", err)
	}
	sess, err := st.CreateUploadSession(ctx, store.UploadSessionInput{
		ID: "upload-1", AccountID: acc.ID, VaultID: vault.ID, MediaID: media.ID,
		Variant: "original", ObjectKey: "k-account", BackendUploadID: "backend-1",
		ExpectedSize: 40, PartSize: 8, PartCount: 5, ExpiresAt: now.Add(time.Hour),
	})
	if err != nil {
		t.Fatalf("create upload: %v", err)
	}
	if _, err := st.CompleteUploadSession(ctx, acc.ID, vault.ID, sess.ID, "etag", 40, now); err != nil {
		t.Fatalf("complete upload: %v", err)
	}
	if err := st.DeleteAccount(ctx, acc.ID); err != nil {
		t.Fatalf("delete account: %v", err)
	}
	fake := testutil.NewFakeObjectStore()
	fake.FailDelete = errors.New("storage down")
	runner := jobs.New(st, fake)
	if err := runner.RunOnceAt(ctx, now); err == nil {
		t.Fatal("expected purge error")
	}
	deleted, err := st.ListDeletedAccounts(ctx, 10)
	if err != nil || len(deleted) != 1 || deleted[0].ID != acc.ID {
		t.Fatalf("account should remain pending purge until retry: len=%d err=%v", len(deleted), err)
	}
	fake.FailDelete = nil
	if err := runner.RunOnceAt(ctx, now); err != nil {
		t.Fatalf("retry deleted account purge: %v", err)
	}
	deleted, err = st.ListDeletedAccounts(ctx, 10)
	if err != nil || len(deleted) != 0 {
		t.Fatalf("expected account purged on retry, got len=%d err=%v", len(deleted), err)
	}
}

func TestRunOnceRecoversPurgingAndDeletingMedia(t *testing.T) {
	for _, tc := range []struct {
		name  string
		begin func(st *store.Store, acc store.Account, vault store.Vault, media store.Media, now time.Time) error
	}{
		{
			name: "purging",
			begin: func(st *store.Store, acc store.Account, vault store.Vault, media store.Media, now time.Time) error {
				if _, err := st.TrashMedia(context.Background(), acc.ID, vault.ID, media.ID, now, now.Add(-time.Minute)); err != nil {
					return err
				}
				return st.BeginPurgeMedia(context.Background(), media.ID)
			},
		},
		{
			name: "deleting",
			begin: func(st *store.Store, acc store.Account, vault store.Vault, media store.Media, now time.Time) error {
				_, err := st.BeginMediaDelete(context.Background(), acc.ID, vault.ID, media.ID, now)
				return err
			},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			st, acc, vault := newStoreAndAccount(t)
			ctx := context.Background()
			now := time.Now().UTC()
			media, _, err := st.CreateMedia(ctx, acc.ID, vault.ID, []byte("meta"), "ref")
			if err != nil {
				t.Fatalf("create media: %v", err)
			}
			sess, err := st.CreateUploadSession(ctx, store.UploadSessionInput{
				ID: "upload-1", AccountID: acc.ID, VaultID: vault.ID, MediaID: media.ID,
				Variant: "original", ObjectKey: "k-recover", BackendUploadID: "backend-1",
				ExpectedSize: 40, PartSize: 8, PartCount: 5, ExpiresAt: now.Add(time.Hour),
			})
			if err != nil {
				t.Fatalf("create upload: %v", err)
			}
			if _, err := st.CompleteUploadSession(ctx, acc.ID, vault.ID, sess.ID, "etag", 40, now); err != nil {
				t.Fatalf("complete upload: %v", err)
			}
			if err := tc.begin(st, acc, vault, media, now); err != nil {
				t.Fatalf("begin %s: %v", tc.name, err)
			}
			fake := testutil.NewFakeObjectStore()
			runner := jobs.New(st, fake)
			if err := runner.RunOnceAt(ctx, now); err != nil {
				t.Fatalf("run jobs: %v", err)
			}
			if len(fake.Deleted) != 1 || fake.Deleted[0] != "k-recover" {
				t.Fatalf("expected object deleted, got %+v", fake.Deleted)
			}
			if _, err := st.GetMedia(ctx, acc.ID, vault.ID, media.ID); !errors.Is(err, store.ErrNotFound) {
				t.Fatalf("expected media purged, got %v", err)
			}
		})
	}
}

func TestPurgeDeletedAccountAbortsActiveUpload(t *testing.T) {
	st, acc, vault := newStoreAndAccount(t)
	ctx := context.Background()
	now := time.Now().UTC()
	media, _, err := st.CreateMedia(ctx, acc.ID, vault.ID, []byte("meta"), "ref")
	if err != nil {
		t.Fatalf("create media: %v", err)
	}
	if _, err := st.CreateUploadSession(ctx, store.UploadSessionInput{
		ID: "upload-active", AccountID: acc.ID, VaultID: vault.ID, MediaID: media.ID,
		Variant: "original", ObjectKey: "k-active", BackendUploadID: "backend-active",
		ExpectedSize: 30, PartSize: 8, PartCount: 4, ExpiresAt: now.Add(time.Hour),
	}); err != nil {
		t.Fatalf("create upload: %v", err)
	}
	if err := st.DeleteAccount(ctx, acc.ID); err != nil {
		t.Fatalf("delete account: %v", err)
	}
	fake := testutil.NewFakeObjectStore()
	runner := jobs.New(st, fake)
	if err := runner.RunOnceAt(ctx, now); err != nil {
		t.Fatalf("run jobs: %v", err)
	}
	if fake.AbortCalls != 1 || len(fake.Aborts) != 1 || fake.Aborts[0] != "backend-active" {
		t.Fatalf("expected active multipart aborted, calls=%d aborts=%+v", fake.AbortCalls, fake.Aborts)
	}
	deleted, err := st.ListDeletedAccounts(ctx, 10)
	if err != nil || len(deleted) != 0 {
		t.Fatalf("expected account purged, got len=%d err=%v", len(deleted), err)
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
