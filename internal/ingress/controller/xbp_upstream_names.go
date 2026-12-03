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

// xbp patch 0010: upstream names are <namespace>-<service>-<port> (upstreamName), which
// is ambiguous: namespace "team" + Service "a-web" and namespace "team-a" + Service "web" are both
// "team-a-web-80". createUpstreams keeps the first backend of a name and every later Ingress that uses the
// name is routed to it, across namespaces; a spec.defaultBackend even replaces it (kubernetes/ingress-nginx
// #11938, open since 2024). Making the names unique would rename every upstream ($proxy_upstream_name in the
// logs, the "upstream" label of the metrics). Instead an Ingress whose backend would get another backend's
// name is refused by the admission webhook and, if it exists anyway (webhook off or bypassed, or present
// before this patch), left out of the configuration with a Warning event: oldest Ingress first, as the store
// sorts them, so the Ingress that already worked keeps working.

import (
	"fmt"
	"sort"
	"strconv"

	apiv1 "k8s.io/api/core/v1"
	networking "k8s.io/api/networking/v1"
	"k8s.io/klog/v2"

	"k8s.io/ingress-nginx/internal/k8s"
	"k8s.io/ingress-nginx/pkg/apis/ingress"
)

// reasonUpstreamNameCollision is the event reason on the Ingress left out (kubectl describe ingress).
const reasonUpstreamNameCollision = "UpstreamNameCollision"

// upstreamRef is a Service backend of an Ingress: the upstream name the controller gives it and the backend
// that name stands for.
type upstreamRef struct {
	name string // upstreamName(): <namespace>-<service>-<port>
	key  string // <namespace>/<service>:<port>
}

// upstreamOwner is the backend an upstream name belongs to and the Ingress that claimed it first.
type upstreamOwner struct {
	key     string
	ingress string
}

// upstreamRefs lists the Service backends of ing that createUpstreams turns into upstreams: the default
// backend and every path's Service (resource backends get none).
func upstreamRefs(ing *networking.Ingress) []upstreamRef {
	var refs []upstreamRef
	add := func(svc *networking.IngressServiceBackend) {
		if svc == nil {
			return
		}
		port := svc.Port.Name // the same precedence as upstreamName: a number before a name
		if svc.Port.Number > 0 {
			port = strconv.Itoa(int(svc.Port.Number))
		}
		refs = append(refs, upstreamRef{
			name: upstreamName(ing.Namespace, svc),
			key:  fmt.Sprintf("%v/%v:%v", ing.Namespace, svc.Name, port),
		})
	}
	if ing.Spec.DefaultBackend != nil {
		add(ing.Spec.DefaultBackend.Service)
	}
	for _, rule := range ing.Spec.Rules {
		if rule.HTTP == nil {
			continue
		}
		for i := range rule.HTTP.Paths {
			add(rule.HTTP.Paths[i].Backend.Service)
		}
	}
	return refs
}

// upstreamNameCollision says why ing cannot be served: one of its backends would get the upstream name of
// another backend in owners, or of another backend of ing itself (same namespace, named ports: Service
// "web-http" port 80 and Service "web" port "http-80"). Empty if there is none.
func upstreamNameCollision(ing *networking.Ingress, owners map[string]upstreamOwner) string {
	own := map[string]string{}
	for _, r := range upstreamRefs(ing) {
		if o, ok := owners[r.name]; ok && o.key != r.key {
			return fmt.Sprintf("backend %v would get the upstream name %q of backend %v (Ingress %v)",
				r.key, r.name, o.key, o.ingress)
		}
		if k, ok := own[r.name]; ok && k != r.key {
			return fmt.Sprintf("backends %v and %v of this Ingress would get the same upstream name %q", k, r.key, r.name)
		}
		own[r.name] = r.key
	}
	return ""
}

// claimUpstreamNames records the names of ing's backends in owners (the first claim stays).
func claimUpstreamNames(ing *networking.Ingress, owners map[string]upstreamOwner) {
	ingKey := k8s.MetaNamespaceKey(ing)
	for _, r := range upstreamRefs(ing) {
		if _, ok := owners[r.name]; !ok {
			owners[r.name] = upstreamOwner{key: r.key, ingress: ingKey}
		}
	}
}

// splitUpstreamNameCollisions walks ings in order (the store's: oldest first) and keeps every Ingress whose
// backends' names are free or its own; the others are returned with the reason, by Ingress key.
func splitUpstreamNameCollisions(ings []*ingress.Ingress) (kept []*ingress.Ingress, left map[string]string) {
	owners := map[string]upstreamOwner{}
	left = map[string]string{}
	kept = make([]*ingress.Ingress, 0, len(ings))
	for _, ing := range ings {
		if why := upstreamNameCollision(&ing.Ingress, owners); why != "" {
			left[k8s.MetaNamespaceKey(ing)] = why
			continue
		}
		claimUpstreamNames(&ing.Ingress, owners)
		kept = append(kept, ing)
	}
	return kept, left
}

// collisionMessage is the text of the event and the admission webhook's refusal.
func collisionMessage(why string) string {
	return fmt.Sprintf("%v; ingress-nginx names upstreams <namespace>-<service>-<port> and cannot tell the two "+
		"apart (kubernetes/ingress-nginx#11938), so this Ingress is not served. Rename the Service, or refer "+
		"to its port by number instead of by name (or the other way round).", why)
}

// dropUpstreamNameCollisions is called by syncIngress on the store's Ingresses: it leaves out every Ingress
// that collides with an older one, logs it and puts a Warning event on it once per collision (syncs repeat;
// the event says so again only when the reason changes or the collision came back).
func (n *NGINXController) dropUpstreamNameCollisions(ings []*ingress.Ingress) []*ingress.Ingress {
	kept, left := splitUpstreamNameCollisions(ings)
	byKey := map[string]*ingress.Ingress{}
	for _, ing := range ings {
		byKey[k8s.MetaNamespaceKey(ing)] = ing
	}
	keys := make([]string, 0, len(left))
	for key := range left {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	for _, key := range keys {
		why := left[key]
		if n.upstreamCollisions[key] == why {
			continue
		}
		klog.Warningf("Ingress %q is not served: %v", key, why)
		if n.recorder != nil {
			n.recorder.Event(&byKey[key].Ingress, apiv1.EventTypeWarning, reasonUpstreamNameCollision, collisionMessage(why))
		}
	}
	for key := range n.upstreamCollisions {
		if _, ok := left[key]; !ok {
			klog.Infof("Ingress %q no longer has an upstream name collision", key)
		}
	}
	n.upstreamCollisions = left
	return kept
}

// checkUpstreamNames is the admission webhook's check: ing is refused if one of its backends would get the
// name of a backend of another Ingress that is served (others: the store's Ingresses without ing's old
// version), whichever is older, so that applying ing never takes an Ingress that works off the controller.
func checkUpstreamNames(ing *networking.Ingress, others []*ingress.Ingress) error {
	served, _ := splitUpstreamNameCollisions(others)
	owners := map[string]upstreamOwner{}
	for _, o := range served {
		claimUpstreamNames(&o.Ingress, owners)
	}
	if why := upstreamNameCollision(ing, owners); why != "" {
		return fmt.Errorf("%v", collisionMessage(why))
	}
	return nil
}
