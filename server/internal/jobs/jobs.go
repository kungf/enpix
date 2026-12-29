package jobs

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"time"

	"enpix/server/internal/storage"
	"enpix/server/internal/store"
)

const batchLimit = 100

type Runner struct {
	store   *store.Store
	storage storage.ObjectStore
	logger  *slog.Logger
	now     func() time.Time
}

func New(st *store.Store, obj storage.ObjectStore) *Runner {
	return &Runner{store: st, storage: obj, logger: slog.Default(), now: func() time.Time { return time.Now().UTC() }}
}

func (r *Runner) RunOnce(ctx context.Context) error {
	return r.RunOnceAt(ctx, r.now())
}

func (r *Runner) RunOnceAt(ctx context.Context, now time.Time) error {
	var errs []error
	if err := r.ExpireUploads(ctx, now); err != nil {
		errs = append(errs, err)
	}
	if err := r.PurgeTrash(ctx, now); err != nil {
		errs = append(errs, err)
	}
	if err := r.RecoverDeletingMedia(ctx, now); err != nil {
		errs = append(errs, err)
	}
	if err := r.PurgeDeletedAccounts(ctx); err != nil {
		errs = append(errs, err)
	}
	return errors.Join(errs...)
}

func (r *Runner) ExpireUploads(ctx context.Context, now time.Time) error {
	var errs []error
	for {
		sessions, err := r.store.ListExpiredUploadSessions(ctx, now, batchLimit)
		if err != nil {
			errs = append(errs, fmt.Errorf("list expired uploads: %w", err))
			break
		}
		if len(sessions) == 0 {
			break
		}
		progressed := 0
		for _, sess := range sessions {
			if err := r.storage.AbortMultipart(ctx, sess.ObjectKey, sess.BackendUploadID); err != nil {
				r.logger.Error("abort expired multipart failed", "uploadId", sess.ID, "error", err)
				errs = append(errs, fmt.Errorf("abort upload %s: %w", sess.ID, err))
				continue
			}
			if err := r.store.ExpireUploadSession(ctx, sess.ID, now); err != nil {
				r.logger.Error("expire upload session failed", "uploadId", sess.ID, "error", err)
				errs = append(errs, fmt.Errorf("expire upload %s: %w", sess.ID, err))
				continue
			}
			progressed++
		}
		if progressed == 0 || len(sessions) < batchLimit {
			break
		}
	}
	return errors.Join(errs...)
}

func (r *Runner) PurgeTrash(ctx context.Context, now time.Time) error {
	var errs []error
	// Recover rows left in 'purging' by a previous crash.
	purging, err := r.store.ListPurgingMedia(ctx, batchLimit)
	if err != nil {
		errs = append(errs, fmt.Errorf("list purging media: %w", err))
	}
	for _, media := range purging {
		if err := r.deleteVariantObjects(ctx, media); err != nil {
			errs = append(errs, err)
			continue
		}
		if err := r.store.CompletePurgeMedia(ctx, media.ID, now); err != nil {
			errs = append(errs, fmt.Errorf("complete recovered purge %s: %w", media.ID, err))
		}
	}
	for {
		mediaList, err := r.store.ListTrashDue(ctx, now, batchLimit)
		if err != nil {
			errs = append(errs, fmt.Errorf("list trash due: %w", err))
			break
		}
		if len(mediaList) == 0 {
			break
		}
		progressed := 0
		for _, media := range mediaList {
			if err := r.store.BeginPurgeMedia(ctx, media.ID); err != nil {
				if errors.Is(err, store.ErrInvalidState) {
					continue
				}
				errs = append(errs, fmt.Errorf("begin purge %s: %w", media.ID, err))
				continue
			}
			if err := r.deleteVariantObjects(ctx, media); err != nil {
				errs = append(errs, err)
				continue
			}
			if err := r.store.CompletePurgeMedia(ctx, media.ID, now); err != nil {
				r.logger.Error("complete purge failed", "mediaId", media.ID, "error", err)
				errs = append(errs, fmt.Errorf("complete purge %s: %w", media.ID, err))
				continue
			}
			progressed++
		}
		if progressed == 0 || len(mediaList) < batchLimit {
			break
		}
	}
	return errors.Join(errs...)
}

func (r *Runner) RecoverDeletingMedia(ctx context.Context, now time.Time) error {
	var errs []error
	for {
		mediaList, err := r.store.ListDeletingMedia(ctx, batchLimit)
		if err != nil {
			errs = append(errs, fmt.Errorf("list deleting media: %w", err))
			break
		}
		if len(mediaList) == 0 {
			break
		}
		progressed := 0
		for _, media := range mediaList {
			if err := r.deleteVariantObjects(ctx, media); err != nil {
				errs = append(errs, err)
				continue
			}
			if err := r.store.CompletePurgeMedia(ctx, media.ID, now); err != nil {
				errs = append(errs, fmt.Errorf("complete deleting media %s: %w", media.ID, err))
				continue
			}
			progressed++
		}
		if progressed == 0 || len(mediaList) < batchLimit {
			break
		}
	}
	return errors.Join(errs...)
}

func (r *Runner) deleteVariantObjects(ctx context.Context, media store.Media) error {
	var errs []error
	for _, v := range media.Variants {
		if err := r.storage.DeleteObject(ctx, v.ObjectKey); err != nil {
			r.logger.Error("delete media object failed", "mediaId", media.ID, "key", v.ObjectKey, "error", err)
			errs = append(errs, fmt.Errorf("delete media object %s: %w", v.ObjectKey, err))
		}
	}
	return errors.Join(errs...)
}

func (r *Runner) PurgeDeletedAccounts(ctx context.Context) error {
	var errs []error
	for {
		accounts, err := r.store.ListDeletedAccounts(ctx, batchLimit)
		if err != nil {
			errs = append(errs, fmt.Errorf("list deleted accounts: %w", err))
			break
		}
		if len(accounts) == 0 {
			break
		}
		progressed := 0
		for _, acc := range accounts {
			uploads, err := r.store.ListAccountActiveUploads(ctx, acc.ID)
			if err != nil {
				errs = append(errs, fmt.Errorf("list account uploads %s: %w", acc.ID, err))
				continue
			}
			failed := false
			for _, sess := range uploads {
				if err := r.storage.AbortMultipart(ctx, sess.ObjectKey, sess.BackendUploadID); err != nil {
					r.logger.Error("abort account upload failed", "accountId", acc.ID, "uploadId", sess.ID, "error", err)
					errs = append(errs, fmt.Errorf("abort account upload %s: %w", sess.ID, err))
					failed = true
					break
				}
			}
			if failed {
				continue
			}
			keys, err := r.store.ListAccountObjectKeys(ctx, acc.ID)
			if err != nil {
				errs = append(errs, fmt.Errorf("list account objects %s: %w", acc.ID, err))
				continue
			}
			for _, key := range keys {
				if err := r.storage.DeleteObject(ctx, key); err != nil {
					r.logger.Error("delete account object failed", "accountId", acc.ID, "key", key, "error", err)
					errs = append(errs, fmt.Errorf("delete account object %s: %w", key, err))
					failed = true
					break
				}
			}
			if failed {
				continue
			}
			if err := r.store.PurgeDeletedAccount(ctx, acc.ID); err != nil {
				errs = append(errs, fmt.Errorf("purge deleted account %s: %w", acc.ID, err))
				continue
			}
			progressed++
		}
		if progressed == 0 || len(accounts) < batchLimit {
			break
		}
	}
	return errors.Join(errs...)
}
