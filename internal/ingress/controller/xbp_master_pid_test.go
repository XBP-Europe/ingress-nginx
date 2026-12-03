/*
Copyright 2026 The Kubernetes Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package controller

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestReadMasterPID(t *testing.T) {
	dir := t.TempDir()
	f := filepath.Join(dir, "nginx.pid")

	if err := os.WriteFile(f, []byte("123\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if pid, err := readMasterPID(f, time.Second); err != nil || pid != 123 {
		t.Fatalf("readMasterPID = %d, %v; want 123", pid, err)
	}

	// empty at first (the master opened it, has not written yet), written 300 ms later
	if err := os.WriteFile(f, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	go func() {
		time.Sleep(300 * time.Millisecond)
		_ = os.WriteFile(f, []byte("456\n"), 0o644)
	}()
	start := time.Now()
	if pid, err := readMasterPID(f, 5*time.Second); err != nil || pid != 456 {
		t.Fatalf("readMasterPID after the write = %d, %v; want 456", pid, err)
	}
	if d := time.Since(start); d < 250*time.Millisecond {
		t.Fatalf("returned after %v, before the PID was written", d)
	}

	// missing for good: an error after the wait, naming the file
	missing := filepath.Join(dir, "missing.pid")
	start = time.Now()
	if _, err := readMasterPID(missing, 300*time.Millisecond); err == nil || !strings.Contains(err.Error(), "missing.pid") {
		t.Fatalf("readMasterPID of a missing file: %v", err)
	}
	if d := time.Since(start); d < 300*time.Millisecond {
		t.Fatalf("gave up after %v, before the wait", d)
	}

	// not a number: at once, no waiting
	if err := os.WriteFile(f, []byte("abc"), 0o644); err != nil {
		t.Fatal(err)
	}
	start = time.Now()
	if _, err := readMasterPID(f, 5*time.Second); err == nil || time.Since(start) > time.Second {
		t.Fatalf("readMasterPID of garbage: %v after %v; want an error at once", err, time.Since(start))
	}
}
