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
	"bytes"
	"net/http"
	"net/http/httptest"
	"testing"

	admissionv1 "k8s.io/api/admission/v1"
	v1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/util/json"
)

type stubAdmission struct {
	out runtime.Object
}

func (s stubAdmission) HandleAdmission(_ runtime.Object) (runtime.Object, error) {
	return s.out, nil
}

var reviewType = v1.TypeMeta{APIVersion: "admission.k8s.io/v1", Kind: "AdmissionReview"}

func TestServeHTTPAnswersJSON(t *testing.T) {
	body, err := json.Marshal(&admissionv1.AdmissionReview{TypeMeta: reviewType,
		Request: &admissionv1.AdmissionRequest{UID: "1"}})
	if err != nil {
		t.Fatal(err)
	}
	srv := NewAdmissionControllerServer(stubAdmission{out: &admissionv1.AdmissionReview{TypeMeta: reviewType,
		Response: &admissionv1.AdmissionResponse{UID: "1", Allowed: true}}})
	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/networking/v1/ingresses", bytes.NewReader(body)))

	if rec.Code != http.StatusOK {
		t.Fatalf("status %d, want %d", rec.Code, http.StatusOK)
	}
	if ct := rec.Header().Get("Content-Type"); ct != "application/json" {
		t.Errorf("Content-Type %q, want application/json", ct)
	}
	var got admissionv1.AdmissionReview
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatalf("the response is no AdmissionReview: %v", err)
	}
	if got.Response == nil || got.Response.UID != "1" || !got.Response.Allowed {
		t.Errorf("response %+v, want UID 1 allowed", got.Response)
	}
}

func TestServeHTTPRefusesABodyItCannotDecode(t *testing.T) {
	srv := NewAdmissionControllerServer(stubAdmission{})
	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/networking/v1/ingresses", bytes.NewReader([]byte("<b>no</b>"))))

	if rec.Code != http.StatusBadRequest {
		t.Errorf("status %d, want %d", rec.Code, http.StatusBadRequest)
	}
}
