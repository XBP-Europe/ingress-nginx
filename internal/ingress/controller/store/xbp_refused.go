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

package store

import (
	"fmt"

	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	"k8s.io/klog/v2"

	"k8s.io/ingress-nginx/internal/k8s"
)

// reasonInvalidAnnotation is the event reason when an annotation does not pass the validation, the ConfigMap's
// annotations-risk-level or its annotation-value-word-blocklist. Until xbp patch 0023 only the controller's log
// said so: kubectl apply succeeds if the webhook is off or the ConfigMap changed later, and the change is missing.
const reasonInvalidAnnotation = "InvalidAnnotation"

// refuseIngress leaves a version of an Ingress out that is invalid or would make nginx refuse every configuration:
// the last valid version stays in use, and a Warning event on the Ingress says so (xbp patches 0016, 0022, 0023).
// key is the Ingress's; the caller returns without an update of the store.
func (s *k8sStore) refuseIngress(ing *networkingv1.Ingress, key, reason string, err error) {
	s.refused.Store(key, struct{}{})
	inUse := "this Ingress is not served until it is valid"
	if _, e := s.listers.IngressWithAnnotation.ByKey(key); e == nil {
		inUse = "the controller still serves this Ingress's last valid version, but not after a restart"
	}
	klog.Warningf("skipping ingress %s: %s", key, err)
	s.recorder.Event(ing, corev1.EventTypeWarning, reason, fmt.Sprintf("%v; %s", err, inUse))
}

// acceptedIngress is the counterpart: ing, now in use, is no longer refused. Not if it is the last valid version,
// parsed again for a Secret or the ConfigMap while the current one is still refused.
func (s *k8sStore) acceptedIngress(ing *networkingv1.Ingress, key string) {
	if cur, err := s.listers.Ingress.ByKey(key); err == nil && cur.ResourceVersion != ing.ResourceVersion {
		return
	}
	s.refused.Delete(key)
}

// deleteIngress forgets an Ingress.
func (s *k8sStore) deleteIngress(ing *networkingv1.Ingress) error {
	s.syncIngressMu.Lock()
	defer s.syncIngressMu.Unlock()
	if err := s.listers.IngressWithAnnotation.Delete(ing); err != nil {
		return err
	}
	key := k8s.MetaNamespaceKey(ing)
	s.secretIngressMap.Delete(key)
	s.refused.Delete(key)
	return nil
}

// syncRefusedIngresses parses the current version of every refused Ingress again after a change of the ConfigMap,
// which can make it valid (xbp patch 0022). Parsing what is in use (getIngress) does not reach it: that is the
// last valid version, or nothing if none was ever accepted. It does what the handler of Ingress events does: the
// current version may be one that handler left out (its namespace, class or deep inspection), and the Secrets of
// an Ingress that was not in use have not been loaded.
func (s *k8sStore) syncRefusedIngresses() {
	s.syncIngressMu.Lock()
	defer s.syncIngressMu.Unlock()
	s.refused.Range(func(k, _ any) bool {
		key, ok := k.(string)
		if !ok {
			return true
		}
		ing, err := s.listers.Ingress.ByKey(key)
		if err != nil {
			s.refused.Delete(key)
			return true
		}
		if !s.handled(ing) {
			return true
		}
		s.syncIngressLocked(ing)
		if _, refused := s.refused.Load(key); !refused {
			s.updateSecretIngressMap(ing)
			s.syncSecrets(ing)
		}
		return true
	})
}
