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

// xbp patch 0013: the reload confirmation of 0004 returned when the
// first new worker answered with the new generation. nginx's master starts the new workers, sleeps 100 ms
// and only then tells the old ones to quit (ngx_master_process_cycle); until an old worker handles that, it
// still accepts connections and answers them with the old configuration — a path that was just added gave
// 404 after it had already answered 200 (kind). A worker closes its
// listening sockets in the same step in which it sets its title to "worker process is shutting down"
// (ngx_worker_process_cycle), so the confirmation now also waits until every worker that accepted before the
// signal is gone or says so.

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const (
	procRoot = "/proc"
	// the title of a worker that accepts connections; one that got the quit command adds " is shutting down"
	acceptingWorkerTitle = "nginx: worker process"
	// the old workers normally stop accepting within ~0.1 s of the new ones answering
	oldWorkersTimeout = 10 * time.Second
)

// acceptingWorkers returns the PIDs of the master's children whose title says they accept connections.
func acceptingWorkers(proc string, master int) map[int]bool {
	workers := map[int]bool{}
	entries, err := os.ReadDir(proc)
	if err != nil {
		return workers
	}
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil {
			continue
		}
		stat, err := os.ReadFile(filepath.Join(proc, e.Name(), "stat"))
		if err != nil {
			continue // exited meanwhile
		}
		// "pid (comm) state ppid ...": comm may contain spaces and parentheses, so split after the last ')'
		i := bytes.LastIndexByte(stat, ')')
		if i < 0 || i+2 > len(stat) {
			continue
		}
		f := strings.Fields(string(stat[i+2:]))
		if len(f) < 2 || f[1] != strconv.Itoa(master) {
			continue
		}
		cmdline, err := os.ReadFile(filepath.Join(proc, e.Name(), "cmdline"))
		if err != nil {
			continue
		}
		// nginx overwrites argv with its title; the rest of the old argv area is NUL or spaces
		title := strings.TrimRight(string(bytes.ReplaceAll(cmdline, []byte{0}, []byte{' '})), " ")
		if title == acceptingWorkerTitle {
			workers[pid] = true
		}
	}
	return workers
}

// waitForOldWorkers waits until none of the given workers accepts connections any more; it returns how
// many still did at the timeout (0: all stopped).
func waitForOldWorkers(proc string, master int, old map[int]bool, timeout time.Duration) int {
	deadline := time.Now().Add(timeout)
	for {
		left := 0
		for pid := range acceptingWorkers(proc, master) {
			if old[pid] {
				left++
			}
		}
		if left == 0 || time.Now().After(deadline) {
			return left
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// nginxMasterPID reads the master's PID from nginx.pid.
func nginxMasterPID(pidFile string) (int, error) {
	b, err := os.ReadFile(pidFile)
	if err != nil {
		return 0, fmt.Errorf("reading %v: %w", pidFile, err)
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(b)))
	if err != nil {
		return 0, fmt.Errorf("NGINX PID in %v: %w", pidFile, err)
	}
	return pid, nil
}
