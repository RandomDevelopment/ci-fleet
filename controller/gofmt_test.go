package main

import (
	"bytes"
	"go/format"
	"os"
	"path/filepath"
	"testing"
)

func isGoFormatted(t *testing.T, src []byte) bool {
	t.Helper()
	formatted, err := format.Source(src)
	if err != nil {
		t.Fatal(err)
	}
	return bytes.Equal(src, formatted)
}

func TestIsGoFormatted(t *testing.T) {
	if !isGoFormatted(t, []byte("package main\n")) {
		t.Error("rejected formatted source")
	}
	if isGoFormatted(t, []byte("package  main\n")) {
		t.Error("accepted unformatted source")
	}
}

func TestGoFormatting(t *testing.T) {
	files, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	if len(files) == 0 {
		t.Fatal("no Go files found")
	}
	for _, file := range files {
		t.Run(file, func(t *testing.T) {
			src, err := os.ReadFile(file)
			if err != nil {
				t.Fatal(err)
			}
			if !isGoFormatted(t, src) {
				t.Errorf("run gofmt -w %s", file)
			}
		})
	}
}
