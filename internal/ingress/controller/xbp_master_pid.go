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

// xbp patch 0014: signalReload (0004) read nginx.pid once. At start-up the first sync can
// come while the master has not written it yet — kind 2026-11-26: 35 ms after "Starting NGINX process" the file
// was empty, strconv.Atoi failed, the initial sync was requeued and the first configuration came 4 s later
// (`nginx -s reload` before 0004 read the same file the same way). An empty or missing file is now waited for.

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"strconv"
	"strings"
	"time"
)

// masterPIDWait is how long a missing or empty nginx.pid is waited for; a running master always has one.
const masterPIDWait = 10 * time.Second

// readMasterPID returns the PID in pidFile, waiting up to wait while the file is missing or empty.
// Content that is not a number fails at once.
func readMasterPID(pidFile string, wait time.Duration) (int, error) {
	deadline := time.Now().Add(wait)
	for {
		b, err := os.ReadFile(pidFile)
		switch {
		case err == nil && strings.TrimSpace(string(b)) != "":
			pid, perr := strconv.Atoi(strings.TrimSpace(string(b)))
			if perr != nil {
				return 0, fmt.Errorf("NGINX PID in %v: %w", pidFile, perr)
			}
			return pid, nil
		case err == nil:
			err = fmt.Errorf("%v is empty", pidFile)
		case !errors.Is(err, fs.ErrNotExist):
			return 0, fmt.Errorf("reading %v: %w", pidFile, err)
		}
		if time.Now().After(deadline) {
			return 0, fmt.Errorf("no NGINX master PID after %v: %w", wait, err)
		}
		time.Sleep(100 * time.Millisecond)
	}
}
