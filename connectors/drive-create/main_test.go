package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"mime"
	"mime/multipart"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"sync"
	"testing"

	"github.com/rclone/rclone/fs"
)

func TestUploadCreatesWithoutLookingUpOrUpdatingTheExistingName(t *testing.T) {
	const name = "PairFinder-report：O'Hare.txt"
	const marker = "payload-fixture"
	var mu sync.Mutex
	existing := "other writer"
	var object []byte
	var requests []string
	var created int
	provider := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		requests = append(requests, r.Method+" "+r.URL.Path)
		if r.Header.Get("Authorization") != "Bearer fixture-selected-account" {
			t.Error("request used a different account")
			w.WriteHeader(http.StatusForbidden)
			return
		}
		var metadata map[string]any
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/upload/drive/v3/files":
			if r.URL.Query().Get("supportsAllDrives") != "true" {
				t.Error("create request did not support a Shared Drive")
			}
			if r.URL.Query().Get("uploadType") == "resumable" {
				if err := json.NewDecoder(r.Body).Decode(&metadata); err != nil {
					t.Errorf("read resumable metadata: %v", err)
				}
				w.Header().Set("Location", "https://www.googleapis.com/fixture-upload-session")
			} else {
				_, parameters, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
				if err != nil {
					t.Errorf("parse multipart content type: %v", err)
				}
				reader := multipart.NewReader(r.Body, parameters["boundary"])
				part, err := reader.NextPart()
				if err != nil {
					t.Errorf("read multipart metadata: %v", err)
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				if err := json.NewDecoder(part).Decode(&metadata); err != nil {
					t.Errorf("decode multipart metadata: %v", err)
				}
				part, err = reader.NextPart()
				if err != nil {
					t.Errorf("read multipart payload: %v", err)
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				object, _ = io.ReadAll(part)
				created++
			}
			if metadata["name"] != name || !reflect.DeepEqual(metadata["parents"], []any{"reviewed-folder-id"}) ||
				!reflect.DeepEqual(metadata["properties"], map[string]any{"pairfinder-relay-id": marker}) {
				t.Errorf("create metadata = %v", metadata)
			}
			if r.URL.Query().Get("uploadType") == "resumable" {
				return
			}
		case r.Method == http.MethodPost && r.URL.Path == "/fixture-upload-session":
			object, _ = io.ReadAll(r.Body)
			created++
		default:
			if r.Method == http.MethodPatch {
				existing = "overwritten"
			}
			w.WriteHeader(http.StatusBadRequest)
			t.Errorf("unexpected Drive operation: %s %s", r.Method, r.URL)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `{"id":"new-file","mimeType":"text/plain","md5Checksum":"5d41402abc4b2a76b9719d911017c592","size":"%d"}`, len(object))
	}))
	defer provider.Close()

	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect || r.Host != "www.googleapis.com:443" {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		upstream, err := net.Dial("tcp", provider.Listener.Addr().String())
		if err != nil {
			w.WriteHeader(http.StatusBadGateway)
			return
		}
		defer upstream.Close()
		conn, buf, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Errorf("open test tunnel: %v", err)
			return
		}
		defer conn.Close()
		buf.WriteString("HTTP/1.1 200 Connection established\r\n\r\n")
		buf.Flush()
		finished := make(chan struct{})
		go func() {
			defer close(finished)
			io.Copy(upstream, buf)
			upstream.Close()
		}()
		io.Copy(conn, upstream)
		conn.Close()
		<-finished
	}))
	defer proxy.Close()

	t.Setenv("HTTPS_PROXY", proxy.URL)
	t.Setenv("NO_PROXY", "")
	ctx, settings := fs.AddConfig(context.Background())
	settings.InsecureSkipVerify = true // The tunnel only connects to the disposable fake provider.

	directory := t.TempDir()
	configuration := filepath.Join(directory, "alternate-rclone.conf")
	if err := os.WriteFile(configuration, []byte(`[Unused Account]
type = drive
token = {"access_token":"fixture-unused-account","token_type":"Bearer","expiry":"2099-01-01T00:00:00Z"}
[Chosen Team Work]
type = drive
token = {"access_token":"fixture-selected-account","token_type":"Bearer","expiry":"2099-01-01T00:00:00Z"}
team_drive = team-drive-id
root_folder_id = other-folder-id
shared_with_me = true
starred_only = true
trashed_only = true
skip_shortcuts = false
import_formats = txt
`), 0600); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(directory, "payload")
	for _, size := range []int{5, 8 * 1024 * 1024} {
		payload := make([]byte, size)
		copy(payload, "hello")
		if err := os.WriteFile(path, payload, 0600); err != nil {
			t.Fatal(err)
		}
		if err := upload(ctx, configuration, "Chosen Team Work", "reviewed-folder-id", name, marker, path); err != nil {
			t.Fatal(err)
		}
		mu.Lock()
		if !reflect.DeepEqual(payload, object) {
			t.Errorf("created payload did not match the staged file")
		}
		mu.Unlock()
	}
	mu.Lock()
	defer mu.Unlock()
	if existing != "other writer" || created != 2 || !reflect.DeepEqual(requests, []string{
		"POST /upload/drive/v3/files",
		"POST /upload/drive/v3/files",
		"POST /fixture-upload-session",
	}) {
		t.Errorf("existing = %q, created = %d, requests = %v", existing, created, requests)
	}
}
