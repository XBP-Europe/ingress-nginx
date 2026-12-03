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
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"
)

// fakeProc writes /proc/<pid>/stat and cmdline as Linux shows them for nginx (title over argv, NUL padded).
func fakeProc(t *testing.T, dir string, pid, ppid int, comm, title string) {
	t.Helper()
	d := filepath.Join(dir, fmt.Sprint(pid))
	if err := os.MkdirAll(d, 0o755); err != nil {
		t.Fatal(err)
	}
	stat := fmt.Sprintf("%d (%s) S %d %d %d 0 -1 4194624 0 0 0 0 0 0 0 0 20 0 1 0 1234 0 0", pid, comm, ppid, pid, pid)
	if err := os.WriteFile(filepath.Join(d, "stat"), []byte(stat), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(d, "cmdline"), append([]byte(title), 0, 0, 0), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestAcceptingWorkers(t *testing.T) {
	proc := t.TempDir()
	fakeProc(t, proc, 30, 1, "nginx", "nginx: master process /usr/bin/nginx -c /etc/nginx/nginx.conf")
	fakeProc(t, proc, 40, 30, "nginx", "nginx: worker process")
	fakeProc(t, proc, 41, 30, "nginx", "nginx: worker process is shutting down")
	fakeProc(t, proc, 42, 30, "nginx", "nginx: cache manager process")
	fakeProc(t, proc, 43, 30, "a) b", "nginx: worker process")  // comm with ") " must not shift the fields
	fakeProc(t, proc, 50, 31, "nginx", "nginx: worker process") // another master's worker
	fakeProc(t, proc, 14, 1, "nginx-ingress-c", "/nginx-ingress-controller --publish-service=x")
	if err := os.WriteFile(filepath.Join(proc, "self"), nil, 0o644); err != nil { // non-numeric entries
		t.Fatal(err)
	}

	got := acceptingWorkers(proc, 30)
	if want := map[int]bool{40: true, 43: true}; !reflect.DeepEqual(got, want) {
		t.Fatalf("acceptingWorkers = %v, want %v", got, want)
	}
	if got := acceptingWorkers(filepath.Join(proc, "missing"), 30); len(got) != 0 {
		t.Fatalf("acceptingWorkers on a missing /proc = %v, want none", got)
	}
}

func TestWaitForOldWorkers(t *testing.T) {
	proc := t.TempDir()
	fakeProc(t, proc, 30, 1, "nginx", "nginx: master process")
	fakeProc(t, proc, 40, 30, "nginx", "nginx: worker process") // old
	fakeProc(t, proc, 41, 30, "nginx", "nginx: worker process") // old
	old := acceptingWorkers(proc, 30)
	fakeProc(t, proc, 60, 30, "nginx", "nginx: worker process") // new: never waited for

	// both old workers still accept: the timeout is reached and both are reported
	if left := waitForOldWorkers(proc, 30, old, 50*time.Millisecond); left != 2 {
		t.Fatalf("left = %d, want 2", left)
	}

	// one gets the quit command and closes its sockets, the other exits
	go func() { // no t.Fatal off the test goroutine
		time.Sleep(60 * time.Millisecond)
		_ = os.WriteFile(filepath.Join(proc, "40", "cmdline"), []byte("nginx: worker process is shutting down\x00"), 0o644)
		_ = os.RemoveAll(filepath.Join(proc, "41"))
	}()
	start := time.Now()
	if left := waitForOldWorkers(proc, 30, old, 5*time.Second); left != 0 {
		t.Fatalf("left = %d, want 0", left)
	}
	if d := time.Since(start); d < 50*time.Millisecond || d > 2*time.Second {
		t.Fatalf("waited %v, want about 60 ms", d)
	}
}

func TestNginxMasterPID(t *testing.T) {
	f := filepath.Join(t.TempDir(), "nginx.pid")
	if err := os.WriteFile(f, []byte("123\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if pid, err := nginxMasterPID(f); err != nil || pid != 123 {
		t.Fatalf("nginxMasterPID = %d, %v; want 123", pid, err)
	}
	if _, err := nginxMasterPID(f + ".missing"); err == nil {
		t.Fatal("no error for a missing pid file")
	}
}
