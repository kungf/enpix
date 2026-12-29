SHELL := /bin/bash
CGO_ENABLED ?= 0
export CGO_ENABLED

.PHONY: build test test-integration fmt vet run smoke clean

build:
	go build -o bin/enpixd ./cmd/enpixd
	go build -o bin/enpixctl ./cmd/enpixctl

test:
	CGO_ENABLED=0 go test -count=1 ./...

test-integration:
	ENPIX_S3_INTEGRATION=1 CGO_ENABLED=0 go test -count=1 -v ./internal/storage

fmt:
	gofmt -w .

vet:
	CGO_ENABLED=0 go vet ./...

run:
	CGO_ENABLED=0 go run ./cmd/enpixd

smoke:
	CGO_ENABLED=0 go run ./cmd/enpixctl smoke --base $${ENPIX_BASE:-http://127.0.0.1:8080}

clean:
	rm -rf bin
