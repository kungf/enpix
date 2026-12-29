package testutil

import (
	"context"
	"fmt"
	"sync"
	"time"

	"enpix/server/internal/storage"
)

type CompleteCall struct {
	Key      string
	UploadID string
	Parts    []storage.CompletedPart
}

type FakeObjectStore struct {
	mu          sync.Mutex
	counter     int
	uploads     map[string]string
	objects     map[string]int64
	Aborts      []string
	Completes   []CompleteCall
	Deleted     []string
	GetKeys     []string
	PresignTTLs []time.Duration

	// HeadSize is returned by HeadObject. Set it before completing an upload
	// to simulate the object size observed after multipart completion.
	HeadSize     int64
	HeadNotFound bool
	FailCreate   error
	FailComplete error
	FailAbort    error
	FailHead     error
	FailDelete   error
	FailPresign  error
	AbortCalls   int
	DeleteCalls  int
	PresignGets  int
}

func NewFakeObjectStore() *FakeObjectStore {
	return &FakeObjectStore{uploads: make(map[string]string), objects: make(map[string]int64)}
}

func (f *FakeObjectStore) CreateMultipart(_ context.Context, key string) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.FailCreate != nil {
		return "", f.FailCreate
	}
	f.counter++
	id := fmt.Sprintf("backend-%d", f.counter)
	f.uploads[id] = key
	return id, nil
}

func (f *FakeObjectStore) PresignUploadPart(_ context.Context, key, uploadID string, partNumber int, expires time.Duration) (string, time.Time, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.FailPresign != nil {
		return "", time.Time{}, f.FailPresign
	}
	f.PresignTTLs = append(f.PresignTTLs, expires)
	return fmt.Sprintf("https://fake.storage/%s?uploadId=%s&partNumber=%d", key, uploadID, partNumber),
		time.Now().UTC().Add(expires), nil
}

func (f *FakeObjectStore) CompleteMultipart(_ context.Context, key, uploadID string, parts []storage.CompletedPart) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.Completes = append(f.Completes, CompleteCall{Key: key, UploadID: uploadID, Parts: parts})
	if f.FailComplete != nil {
		return f.FailComplete
	}
	if _, ok := f.uploads[uploadID]; !ok {
		return fmt.Errorf("unknown upload %s", uploadID)
	}
	f.objects[key] = f.HeadSize
	return nil
}

func (f *FakeObjectStore) AbortMultipart(_ context.Context, _ string, uploadID string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.AbortCalls++
	if f.FailAbort != nil {
		return f.FailAbort
	}
	f.Aborts = append(f.Aborts, uploadID)
	return nil
}

func (f *FakeObjectStore) HeadObject(_ context.Context, key string) (storage.ObjectInfo, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.FailHead != nil {
		return storage.ObjectInfo{}, f.FailHead
	}
	if f.HeadNotFound {
		return storage.ObjectInfo{}, storage.ErrNotFound
	}
	size, ok := f.objects[key]
	if !ok {
		return storage.ObjectInfo{}, storage.ErrNotFound
	}
	return storage.ObjectInfo{Size: size, ETag: "etag-fake"}, nil
}

func (f *FakeObjectStore) DeleteObject(_ context.Context, key string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.DeleteCalls++
	if f.FailDelete != nil {
		return f.FailDelete
	}
	delete(f.objects, key)
	f.Deleted = append(f.Deleted, key)
	return nil
}

func (f *FakeObjectStore) PresignGet(_ context.Context, key string, expires time.Duration) (string, time.Time, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.FailPresign != nil {
		return "", time.Time{}, f.FailPresign
	}
	f.PresignGets++
	f.GetKeys = append(f.GetKeys, key)
	return fmt.Sprintf("https://fake.storage/get/%s", key), time.Now().UTC().Add(expires), nil
}
