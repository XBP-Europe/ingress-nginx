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

// xbp patch 0009: endpoints keep following pods while a reload is refused.
//
// syncIngress returns when OnUpdate (nginx -t or the reload) fails, before configureDynamically. While one
// broken Ingress stayed, the Lua balancer therefore kept the endpoints of the last good configuration for
// every backend: a rolling update or a Spot reclaim moved pods and nginx kept sending requests to the old
// pod IPs, on hosts nobody had touched (F5 NIC issue #10980 describes the same effect for its config
// safety). Here the backends of the running configuration get the endpoints of the new one, and nothing
// else changes: no backend is added or removed, no balancer setting and no certificate changes, so the Lua
// state stays consistent with the nginx.conf that nginx still runs.

import (
	"reflect"

	"k8s.io/klog/v2"

	"k8s.io/ingress-nginx/pkg/apis/ingress"
)

// endpointsOnly returns the running backends with the endpoints of the same-named backends of next, and the
// number of backends whose endpoints changed. A running backend that next no longer has keeps its
// endpoints; backends that only next has are left out. The running backends are not modified.
func endpointsOnly(running, next []*ingress.Backend) (backends []*ingress.Backend, changed int) {
	byName := make(map[string]*ingress.Backend, len(next))
	for _, b := range next {
		if b != nil {
			byName[b.Name] = b
		}
	}
	backends = make([]*ingress.Backend, 0, len(running))
	for _, rb := range running {
		if rb == nil {
			continue
		}
		nb, ok := byName[rb.Name]
		if !ok || reflect.DeepEqual(rb.Endpoints, nb.Endpoints) {
			backends = append(backends, rb)
			continue
		}
		b := *rb
		b.Endpoints = nb.Endpoints
		backends = append(backends, &b)
		changed++
	}
	return backends, changed
}

// syncEndpointsOfRunningConfig is called after a refused reload: it posts the running backends with the
// endpoints of pcfg to the Lua balancer and records them in runningConfig (a copy), so the next refused
// sync posts only new changes and a later successful sync compares against what Lua really has.
func (n *NGINXController) syncEndpointsOfRunningConfig(pcfg *ingress.Configuration) {
	if n.runningConfig == nil || len(n.runningConfig.Backends) == 0 {
		return // nothing runs yet (first sync)
	}
	backends, changed := endpointsOnly(n.runningConfig.Backends, pcfg.Backends)
	if changed == 0 {
		return
	}
	if err := n.configureBackends(backends); err != nil {
		klog.Warningf("Endpoints not updated while the configuration is refused: %v", err)
		return
	}
	rc := *n.runningConfig
	rc.Backends = backends
	n.runningConfig = &rc
	klog.InfoS("Endpoints updated while the configuration is refused", "backends", changed)
}
