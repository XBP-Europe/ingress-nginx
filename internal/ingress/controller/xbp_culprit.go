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

// xbp patch 0006: when nginx -t rejects the configuration, name the Ingress behind the
// failing line with a Warning event on that Ingress. One broken snippet stops every change on the controller;
// until now only the controller pod's log and events said so, and the Ingress owner saw nothing.
// xbp patch 0023: a failure outside every server gets the event on the controller's ConfigMap.

import (
	"bufio"
	"bytes"
	"fmt"
	"regexp"
	"strconv"
	"strings"

	apiv1 "k8s.io/api/core/v1"
	networking "k8s.io/api/networking/v1"
	"k8s.io/klog/v2"
)

// reasonConfigurationRejected is the event reason on the Ingress (kubectl describe ingress).
const reasonConfigurationRejected = "ConfigurationRejected"

var (
	// nginx: [emerg] "proxy_redirect" directive is duplicate in /tmp/nginx/nginx-cfg123:4567
	nginxTestError  = regexp.MustCompile(`\[emerg\] (?:\d+#\d+: )?(.*) in (\S+):(\d+)`)
	serverStartLine = regexp.MustCompile(`^\s*## start server (\S+)`)
	serverEndLine   = regexp.MustCompile(`^\s*## end server `)
	locationLine    = regexp.MustCompile(`^\s*location\s`)
	// xbp patch 0023: the upstream of an auth-url with keepalive, outside the server blocks
	authUpstreamLine    = regexp.MustCompile(`^\s*## start auth upstream (\S+)`)
	authUpstreamEndLine = regexp.MustCompile(`^\s*## end auth upstream `)
	// any nginx -t error, with or without a place
	nginxError = regexp.MustCompile(`\[emerg\] (?:\d+#\d+: )?(.*)`)
	// a block at the top level of nginx.conf: events, http, stream
	topLevelBlock = regexp.MustCompile(`^(\w+) \{`)

	setNamespaceLine = regexp.MustCompile(`^\s*set \$namespace\s+"([^"]*)";`)
	setIngressLine   = regexp.MustCompile(`^\s*set \$ingress_name\s+"([^"]*)";`)
)

// rejectedAt is where nginx -t failed in the generated configuration.
type rejectedAt struct {
	message   string // the nginx error without the file name
	line      int
	host      string // server block; empty outside any server
	auth      bool   // in the upstream of an auth-url of host, not in its server block
	namespace string // Ingress of the location; empty at server level or in an auxiliary location
	name      string
}

// locateRejection finds the failing line of testedFile in the nginx -t output and the server and location
// the template put it in: "## start server HOST" opens a server, every Ingress location starts with
// set $namespace / set $ingress_name. Returns false if the error is not in testedFile (e.g. an included file).
func locateRejection(cfg []byte, testOutput, testedFile string) (rejectedAt, bool) {
	var r rejectedAt
	found := false
	for _, m := range nginxTestError.FindAllStringSubmatch(testOutput, -1) {
		if m[2] != testedFile {
			continue
		}
		n, err := strconv.Atoi(m[3])
		if err != nil || n < 1 {
			continue
		}
		r.message, r.line, found = strings.TrimSpace(m[1]), n, true
		break
	}
	if !found {
		return r, false
	}

	var lines []string
	sc := bufio.NewScanner(bytes.NewReader(cfg))
	sc.Buffer(make([]byte, 0, 64*1024), 16*1024*1024)
	for sc.Scan() {
		lines = append(lines, sc.Text())
	}
	if r.line > len(lines) {
		return r, true
	}

	// xbp patch 0015: an error in the location line itself (an invalid regex path,
	// "pcre_compile() failed ... missing )") names that line; its Ingress set lines follow it. The walk below
	// stops at the location line and would blame every Ingress of the host.
	if locationLine.MatchString(lines[r.line-1]) {
		r.namespace, r.name = ingressOfLocation(lines, r.line)
	}

	// Walk back from the failing line: the Ingress set lines come right after the location's opening line,
	// so they count only until the first location line; the server marker ends the walk.
	inLocation := true
	for i := r.line - 1; i >= 0; i-- {
		l := lines[i]
		if serverEndLine.MatchString(l) || authUpstreamEndLine.MatchString(l) {
			return r, true // between servers: http level
		}
		if m := authUpstreamLine.FindStringSubmatch(l); m != nil {
			r.host, r.auth = m[1], true
			return r, true
		}
		if m := serverStartLine.FindStringSubmatch(l); m != nil {
			r.host = m[1]
			return r, true
		}
		if !inLocation {
			continue
		}
		if m := setIngressLine.FindStringSubmatch(l); m != nil && r.name == "" {
			r.name = m[1]
			continue
		}
		if m := setNamespaceLine.FindStringSubmatch(l); m != nil && r.name != "" {
			r.namespace = m[1]
			inLocation = false
			continue
		}
		if locationLine.MatchString(l) {
			if r.namespace == "" {
				r.name = "" // an auxiliary location (auth, error pages) or server level
			}
			inLocation = false
		}
	}
	return r, true
}

// ingressOfLocation returns the Ingress of the location whose opening line precedes lines[from] (0-based: the
// line after it), from its set $namespace / set $ingress_name lines; empty for an auxiliary location
// (xbp patch 0015).
func ingressOfLocation(lines []string, from int) (namespace, name string) {
	for i := from; i < len(lines); i++ {
		l := lines[i]
		if locationLine.MatchString(l) || serverStartLine.MatchString(l) || serverEndLine.MatchString(l) {
			break
		}
		if m := setNamespaceLine.FindStringSubmatch(l); m != nil && namespace == "" {
			namespace = m[1]
			continue
		}
		if m := setIngressLine.FindStringSubmatch(l); m != nil && namespace != "" {
			return namespace, m[1]
		}
	}
	return "", ""
}

// outsideServers describes the part of the configuration a line outside every server block is in, and what of the
// ConfigMap and the Ingresses goes there (xbp patch 0023).
func outsideServers(cfg []byte, line int) string {
	block, closing := "", false
	sc := bufio.NewScanner(bytes.NewReader(cfg))
	sc.Buffer(make([]byte, 0, 64*1024), 16*1024*1024)
	for i := 1; i <= line && sc.Scan(); i++ {
		if closing {
			block, closing = "", false
		}
		if m := topLevelBlock.FindStringSubmatch(sc.Text()); m != nil {
			block = m[1]
		}
		closing = strings.HasPrefix(sc.Text(), "}")
	}
	switch {
	case block == "http" && closing:
		return "at the end of the http block, where NGINX checks values together: " +
			"a setting of this ConfigMap, or an annotation or snippet of an Ingress"
	case block == "http":
		return "in the http block, outside every server: a setting or the http-snippet of this ConfigMap"
	case block == "stream":
		return "in the stream block: the stream-snippet of this ConfigMap or of an Ingress, or a TCP or UDP service"
	default:
		return "outside the http and stream blocks: a setting or the main-snippet of this ConfigMap"
	}
}

// reportOnConfigMap puts the Warning event on the controller's ConfigMap when the failure is not in a server block:
// most of what the configuration has outside them comes from there, and no Ingress can be named. The message says
// what else can be the cause (xbp patch 0023).
func (n *NGINXController) reportOnConfigMap(cfg []byte, testOutput string, r *rejectedAt, located bool) {
	m := nginxError.FindStringSubmatch(testOutput)
	if m == nil {
		return
	}
	// an error without a place (a hash table too small, a cipher list OpenSSL refuses), or in an included file, which
	// the message names
	what := fmt.Sprintf("%v. NGINX names no line of nginx.conf: a setting or snippet of this ConfigMap, or an annotation of an Ingress (ssl-ciphers, for example)", strings.TrimSpace(m[1]))
	if located {
		where := outsideServers(cfg, r.line)
		if strings.HasPrefix(r.message, "unexpected ") { // "}", end of file: nginx notices it far behind its cause
			where = "where the blocks no longer match: a brace too many or too few in a snippet, of this ConfigMap or of an Ingress"
		}
		what = fmt.Sprintf("%v (nginx.conf line %v, %v)", r.message, r.line, where)
	}
	cm, err := n.store.GetConfigMap(n.cfg.ConfigMapName)
	if err != nil {
		klog.Warningf("Rejected configuration, outside every server: %v; no event, ConfigMap %q: %v", what, n.cfg.ConfigMapName, err)
		return
	}
	n.recorder.Event(cm, apiv1.EventTypeWarning, reasonConfigurationRejected, fmt.Sprintf("NGINX rejected the configuration: %v. "+
		"No change goes live on this controller until it is fixed (last rejected configuration: %v).", what, lastFailedConfigPath))
	klog.Warningf("Rejected configuration, outside every server: %v; event on ConfigMap %v", what, n.cfg.ConfigMapName)
}

// reportRejection puts a Warning event on the Ingress behind the failing line; at server level on every
// Ingress of that host (the server-snippet or another host-wide setting of one of them); outside every server on
// the controller's ConfigMap.
func (n *NGINXController) reportRejection(cfg []byte, testOutput, testedFile string) {
	r, ok := locateRejection(cfg, testOutput, testedFile)
	if !ok || r.host == "" {
		n.reportOnConfigMap(cfg, testOutput, &r, ok)
		return
	}
	var targets []*networking.Ingress
	for _, ing := range n.store.ListIngresses() {
		if r.name != "" {
			if ing.Namespace == r.namespace && ing.Name == r.name {
				targets = append(targets, &ing.Ingress)
			}
			continue
		}
		if r.auth && (ing.ParsedAnnotations == nil || ing.ParsedAnnotations.ExternalAuth.URL == "") {
			continue
		}
		for _, rule := range ing.Spec.Rules {
			if rule.Host == r.host || (r.host == "_" && rule.Host == "") {
				targets = append(targets, &ing.Ingress)
				break
			}
		}
	}
	where := fmt.Sprintf("a location of this Ingress (host %v)", r.host)
	switch {
	case r.auth:
		where = fmt.Sprintf("the upstream of an auth-url of host %v, which this Ingress is part of", r.host)
	case r.name == "":
		where = fmt.Sprintf("the server block of host %v, which this Ingress is part of", r.host)
	}
	msg := fmt.Sprintf("NGINX rejected the configuration at nginx.conf line %v, in %v: %v. "+
		"No change goes live on this controller until it is fixed (last rejected configuration: %v).",
		r.line, where, r.message, lastFailedConfigPath)
	for _, ing := range targets {
		n.recorder.Event(ing, apiv1.EventTypeWarning, reasonConfigurationRejected, msg)
	}
	klog.Warningf("Rejected configuration traced to line %v, host %q, Ingress %q: %v event(s)",
		r.line, r.host, strings.Trim(r.namespace+"/"+r.name, "/"), len(targets))
}
