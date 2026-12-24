package main

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"mime"
	"mime/multipart"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/rclone/rclone/fs"
)

const fixtureIdentity = "bc8832d8eabc681b0e8e196fa42f0da4aea58725c1389fb2f490e244b5fc7909"

func TestUploadCreatesWithoutLookingUpOrUpdatingTheExistingName(t *testing.T) {
	const name = "PairFinder-report：O'Hare.txt"
	const marker = "payload-fixture"
	var mu sync.Mutex
	existing := "other writer"
	var object []byte
	var requests []string
	var created int
	var resumableSize int
	ctx := localDriveContext(t, func(w http.ResponseWriter, r *http.Request) {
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
		case r.Method == http.MethodGet && r.URL.Path == "/drive/v3/about":
			if r.URL.Query().Get("fields") != "user(permissionId)" {
				t.Error("account check did not request only the Drive permission ID")
			}
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprint(w, `{"user":{"permissionId":"fixture-account-id-a"}}`)
			return
		case r.Method == http.MethodPost && r.URL.Path == "/upload/drive/v3/files":
			if r.URL.Query().Get("supportsAllDrives") != "true" {
				t.Error("create request did not support a Shared Drive")
			}
			if r.URL.Query().Get("uploadType") == "resumable" {
				resumableSize, _ = strconv.Atoi(r.Header.Get("X-Upload-Content-Length"))
				object = nil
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
			if metadata["name"] != name || metadata["mimeType"] != "text/plain; charset=utf-8" ||
				!reflect.DeepEqual(metadata["parents"], []any{"reviewed-folder-id"}) ||
				!reflect.DeepEqual(metadata["properties"], map[string]any{"pairfinder-relay-id": marker}) {
				t.Errorf("create metadata = %v", metadata)
			}
			if r.URL.Query().Get("uploadType") == "resumable" {
				return
			}
		case r.Method == http.MethodPost && r.URL.Path == "/fixture-upload-session":
			start := len(object)
			chunk, err := io.ReadAll(r.Body)
			if err != nil {
				t.Error(err)
			}
			object = append(object, chunk...)
			if len(object) < resumableSize {
				w.Header().Set("Range", fmt.Sprintf("bytes=0-%d", len(object)-1))
				if resumableSize == 8*1024*1024+1 {
					w.WriteHeader(http.StatusPermanentRedirect)
				} else {
					w.Header().Set("X-Http-Status-Code-Override", "308")
				}
				return
			}
			if start != 0 && r.Header.Get("Content-Range") != fmt.Sprintf("bytes %d-%d/%d", start, len(object)-1, resumableSize) {
				t.Error("resumable upload did not send the next range")
			}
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
	})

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
	for _, size := range []int{5, 8 * 1024 * 1024, 8*1024*1024 + 1, 8*1024*1024 + 2} {
		payload := make([]byte, size)
		copy(payload, "hello")
		if err := os.WriteFile(path, payload, 0600); err != nil {
			t.Fatal(err)
		}
		if err := upload(ctx, configuration, "Chosen Team Work", "reviewed-folder-id", name, marker, path, fixtureIdentity); err != nil {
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
	if existing != "other writer" || created != 4 || !reflect.DeepEqual(requests, []string{
		"GET /drive/v3/about",
		"POST /upload/drive/v3/files",
		"GET /drive/v3/about",
		"POST /upload/drive/v3/files",
		"POST /fixture-upload-session",
		"GET /drive/v3/about",
		"POST /upload/drive/v3/files",
		"POST /fixture-upload-session",
		"POST /fixture-upload-session",
		"GET /drive/v3/about",
		"POST /upload/drive/v3/files",
		"POST /fixture-upload-session",
		"POST /fixture-upload-session",
	}) {
		t.Errorf("existing = %q, created = %d, requests = %v", existing, created, requests)
	}
}

func TestUploadRefusesReplacementAccountBeforeCreating(t *testing.T) {
	ctx := localDriveContext(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/drive/v3/about" {
			t.Errorf("unexpected Drive operation: %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusForbidden)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		switch r.Header.Get("Authorization") {
		case "Bearer fixture-original":
			fmt.Fprint(w, `{"user":{"permissionId":"fixture-account-id-a"}}`)
		case "Bearer fixture-replacement":
			fmt.Fprint(w, `{"user":{"permissionId":"fixture-account-id-b"}}`)
		default:
			t.Error("unexpected authorization")
			w.WriteHeader(http.StatusForbidden)
		}
	})
	directory := t.TempDir()
	configuration := filepath.Join(directory, "rclone.conf")
	payload := filepath.Join(directory, "payload")
	if err := os.WriteFile(payload, []byte("reviewed bytes"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := writeFixtureDriveConfig(configuration, "fixture-original", "", time.Time{}); err != nil {
		t.Fatal(err)
	}
	account, err := identify(ctx, configuration, "Work")
	if err != nil || account != fixtureIdentity {
		t.Fatalf("identify did not return the reviewed account fingerprint: %v", err)
	}
	if err := writeFixtureDriveConfig(configuration, "fixture-replacement", "", time.Time{}); err != nil {
		t.Fatal(err)
	}
	err = upload(ctx, configuration, "Work", "same-folder", "file.txt", "relay-id", payload, account)
	if !errors.Is(err, errAccountChanged) {
		t.Fatalf("changed account should require a fresh review, got %v", err)
	}
}

func TestResumableUploadVerifiesTheRefreshedAccount(t *testing.T) {
	for _, scenario := range []struct {
		name      string
		accountID string
		wantChunk bool
	}{
		{"same account continues", "fixture-account-id-a", true},
		{"different account stops", "fixture-account-id-b", false},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			directory := t.TempDir()
			configuration := filepath.Join(directory, "rclone.conf")
			payload := filepath.Join(directory, "payload")
			if err := os.WriteFile(payload, make([]byte, 8*1024*1024), 0600); err != nil {
				t.Fatal(err)
			}
			expiry := time.Now().Add(12 * time.Second)
			if err := writeFixtureDriveConfig(configuration, "fixture-original", "fixture-original-refresh", expiry); err != nil {
				t.Fatal(err)
			}
			var mu sync.Mutex
			var requests []string
			ctx := localDriveContext(t, func(w http.ResponseWriter, r *http.Request) {
				mu.Lock()
				defer mu.Unlock()
				requests = append(requests, r.URL.Path)
				auth := r.Header.Get("Authorization")
				w.Header().Set("Content-Type", "application/json")
				switch r.URL.Path {
				case "/drive/v3/about":
					switch auth {
					case "Bearer fixture-original":
						fmt.Fprint(w, `{"user":{"permissionId":"fixture-account-id-a"}}`)
					case "Bearer fixture-refreshed":
						fmt.Fprintf(w, `{"user":{"permissionId":%q}}`, scenario.accountID)
					default:
						t.Error("identity check used an unexpected credential")
						w.WriteHeader(http.StatusForbidden)
					}
				case "/upload/drive/v3/files":
					if r.Method != http.MethodPost || auth != "Bearer fixture-original" || r.URL.Query().Get("uploadType") != "resumable" {
						t.Error("resumable session must begin under the reviewed credential")
						w.WriteHeader(http.StatusForbidden)
						return
					}
					if err := writeFixtureDriveConfig(configuration, "fixture-replacement", "fixture-replacement-refresh", time.Time{}); err != nil {
						t.Error(err)
						w.WriteHeader(http.StatusInternalServerError)
						return
					}
					// The pinned OAuth source refreshes tokens during the final ten seconds of their lifetime.
					time.Sleep(time.Until(expiry.Add(-9*time.Second - 500*time.Millisecond)))
					w.Header().Set("Location", "https://www.googleapis.com/fixture-upload-session")
				case "/fixture-token":
					if r.ParseForm() != nil || r.Form.Get("grant_type") != "refresh_token" ||
						r.Form.Get("refresh_token") != "fixture-original-refresh" {
						t.Error("refresh did not use the credentials captured at the start of the attempt")
						w.WriteHeader(http.StatusBadRequest)
						return
					}
					fmt.Fprint(w, `{"access_token":"fixture-refreshed","token_type":"Bearer","expires_in":3600}`)
				case "/fixture-upload-session":
					if !scenario.wantChunk || r.Method != http.MethodPost || auth != "Bearer fixture-refreshed" {
						t.Error("chunk was sent without the matching refreshed identity")
						w.WriteHeader(http.StatusForbidden)
						return
					}
					if size, err := io.Copy(io.Discard, r.Body); err != nil || size != 8*1024*1024 {
						t.Error("chunk did not include the staged payload")
					}
					fmt.Fprint(w, `{"id":"fixture-created"}`)
				default:
					t.Errorf("unexpected Drive operation: %s %s", r.Method, r.URL.Path)
					w.WriteHeader(http.StatusForbidden)
				}
			})
			ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
			defer cancel()
			err := upload(ctx, configuration, "Work", "same-folder", "file.txt", "relay-id", payload, fixtureIdentity)
			want := []string{"/drive/v3/about", "/upload/drive/v3/files", "/fixture-token", "/drive/v3/about"}
			if scenario.wantChunk {
				if err != nil {
					t.Fatal(err)
				}
				want = append(want, "/fixture-upload-session")
			} else if err == nil || errors.Is(err, errAccountChanged) {
				t.Fatal("identity mismatch after initiation must leave the create unconfirmed")
			}
			mu.Lock()
			defer mu.Unlock()
			if !reflect.DeepEqual(requests, want) {
				t.Errorf("Drive request paths = %v, want %v", requests, want)
			}
		})
	}
}

func TestResumableUploadStopsAfterAnUnconfirmedChunk(t *testing.T) {
	for _, scenario := range []struct {
		name    string
		respond func(w http.ResponseWriter)
	}{
		{"provider unavailable", func(w http.ResponseWriter) { w.WriteHeader(http.StatusServiceUnavailable) }},
		{"partial acknowledgement", func(w http.ResponseWriter) {
			w.Header().Set("X-Http-Status-Code-Override", "308")
			w.Header().Set("Range", "bytes=0-1048575")
		}},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			var mu sync.Mutex
			var requests []string
			ctx := localDriveContext(t, func(w http.ResponseWriter, r *http.Request) {
				mu.Lock()
				defer mu.Unlock()
				requests = append(requests, r.URL.Path)
				w.Header().Set("Content-Type", "application/json")
				switch r.URL.Path {
				case "/drive/v3/about":
					fmt.Fprint(w, `{"user":{"permissionId":"fixture-account-id-a"}}`)
				case "/upload/drive/v3/files":
					w.Header().Set("Location", "https://www.googleapis.com/fixture-upload-session")
				case "/fixture-upload-session":
					io.Copy(io.Discard, r.Body)
					if len(requests) != 3 {
						t.Error("another chunk request followed a failed response")
						w.WriteHeader(http.StatusBadRequest)
						return
					}
					scenario.respond(w)
				default:
					t.Errorf("unexpected Drive operation: %s %s", r.Method, r.URL.Path)
					w.WriteHeader(http.StatusForbidden)
				}
			})
			directory := t.TempDir()
			configuration := filepath.Join(directory, "rclone.conf")
			payload := filepath.Join(directory, "payload")
			if err := writeFixtureDriveConfig(configuration, "fixture-original", "", time.Time{}); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(payload, make([]byte, 8*1024*1024+1), 0600); err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
			defer cancel()
			if err := upload(ctx, configuration, "Work", "same-folder", "file.txt", "relay-id", payload, fixtureIdentity); err == nil {
				t.Fatal("failed chunk should leave the create unconfirmed")
			}
			mu.Lock()
			defer mu.Unlock()
			if want := []string{"/drive/v3/about", "/upload/drive/v3/files", "/fixture-upload-session"}; !reflect.DeepEqual(requests, want) {
				t.Errorf("Drive request paths = %v, want %v", requests, want)
			}
		})
	}
}

func TestIdentifyUsesConfiguredServiceAccountAndApplicationCredentials(t *testing.T) {
	directory := t.TempDir()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	privateKey := pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(key)})
	service := fmt.Sprintf(`{"type":"service_account","client_email":"fixture@example.invalid","private_key":%q,"token_uri":"https://www.googleapis.com/fixture-token"}`, privateKey)
	credentialPath := filepath.Join(directory, "service.json")
	if err := os.WriteFile(credentialPath, []byte(service), 0600); err != nil {
		t.Fatal(err)
	}
	adcPath := filepath.Join(directory, "adc.json")
	adc := []byte(`{"type":"authorized_user","client_id":"fixture-client","client_secret":"fixture-secret","refresh_token":"fixture-adc-refresh","token_uri":"https://www.googleapis.com/fixture-token"}`)
	if err := os.WriteFile(adcPath, adc, 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("GOOGLE_APPLICATION_CREDENTIALS", adcPath)

	for _, scenario := range []struct {
		name    string
		options string
		adc     bool
	}{
		{"service account file", "service_account_file = " + credentialPath + "\n", false},
		{"inline service account", "service_account_credentials = " + service + "\nservice_account_file = /unused-fixture\n", false},
		{"application default credentials", "env_auth = true\n", true},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			ctx := localDriveContext(t, func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				switch r.URL.Path {
				case "/fixture-token":
					if r.ParseForm() != nil {
						t.Error("could not read credential request")
					} else if scenario.adc {
						if r.Form.Get("refresh_token") != "fixture-adc-refresh" {
							t.Error("credential request did not use application default credentials")
						}
					} else {
						parts := strings.Split(r.Form.Get("assertion"), ".")
						if len(parts) != 3 {
							t.Error("credential request did not use a service account")
							w.WriteHeader(http.StatusBadRequest)
							return
						}
						var claims struct {
							Scope string `json:"scope"`
							Sub   string `json:"sub"`
						}
						decoded, err := base64.RawURLEncoding.DecodeString(parts[1])
						if err != nil || json.Unmarshal(decoded, &claims) != nil ||
							claims.Scope != "https://www.googleapis.com/auth/drive.file" || claims.Sub != "fixture-subject@example.invalid" {
							t.Error("service account token did not preserve the configured scope and impersonation")
						}
					}
					fmt.Fprint(w, `{"access_token":"fixture-configured","token_type":"Bearer","expires_in":3600}`)
				case "/drive/v3/about":
					if r.Header.Get("Authorization") != "Bearer fixture-configured" {
						t.Error("identity check did not use the configured authentication mode")
						w.WriteHeader(http.StatusBadRequest)
						return
					}
					fmt.Fprint(w, `{"user":{"permissionId":"fixture-account-id-a"}}`)
				default:
					t.Errorf("unexpected Drive operation: %s %s", r.Method, r.URL.Path)
					w.WriteHeader(http.StatusForbidden)
				}
			})
			configuration := filepath.Join(directory, "rclone.conf")
			content := "[Work]\ntype = drive\nscope = drive.file\nimpersonate = fixture-subject@example.invalid\n" +
				"token = {\"access_token\":\"fixture-unused\",\"token_type\":\"Bearer\"}\n" + scenario.options
			if err := os.WriteFile(configuration, []byte(content), 0600); err != nil {
				t.Fatal(err)
			}
			identity, err := identify(ctx, configuration, "Work")
			if err != nil || identity != fixtureIdentity {
				t.Fatalf("identify did not return the configured account fingerprint: %v", err)
			}
		})
	}
}

func TestDescribeAccountUsesTheSameAboutResponseForTheLabelAndFingerprint(t *testing.T) {
	const secondIdentity = "b57ab666ddc791b1f001382167cecec735134ddf0bf6660b9ec1347531e7fc47"
	for _, scenario := range []struct {
		name     string
		user     string
		identity string
		label    string
	}{
		{"first account", `{"permissionId":"fixture-account-id-a","displayName":"Shared Name","emailAddress":"first@example.invalid"}`, fixtureIdentity, "first@example.invalid"},
		{"same display name", `{"permissionId":"fixture-account-id-b","displayName":"Shared Name","emailAddress":"second@example.invalid"}`, secondIdentity, "second@example.invalid"},
		{"display name only", `{"permissionId":"fixture-account-id-a","displayName":"  小林 アキ  "}`, fixtureIdentity, "小林 アキ"},
		{"invalid email field", `{"permissionId":"fixture-account-id-a","displayName":"Shared Name","emailAddress":false}`, fixtureIdentity, "Shared Name"},
		{"missing label", `{"permissionId":"fixture-account-id-b"}`, secondIdentity, ""},
		{"malformed labels", `{"permissionId":"fixture-account-id-b","displayName":"Injected\u202e name","emailAddress":"sample@example.invalid\nOther account"}`, secondIdentity, ""},
		{"oversized label", `{"permissionId":"fixture-account-id-a","displayName":"` + strings.Repeat("A", 255) + `"}`, fixtureIdentity, ""},
		{"missing identity", `{"emailAddress":"first@example.invalid"}`, "", ""},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			var mu sync.Mutex
			var requests int
			ctx := localDriveContext(t, func(w http.ResponseWriter, r *http.Request) {
				mu.Lock()
				defer mu.Unlock()
				requests++
				if r.Method != http.MethodGet || r.URL.Path != "/drive/v3/about" ||
					r.URL.Query().Get("fields") != "user(permissionId,displayName,emailAddress)" ||
					r.Header.Get("Authorization") != "Bearer fixture-review" {
					t.Error("unexpected authenticated review request")
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				w.Header().Set("Content-Type", "application/json")
				fmt.Fprintf(w, `{"user":%s}`, scenario.user)
			})
			configuration := filepath.Join(t.TempDir(), "rclone.conf")
			if err := writeFixtureDriveConfig(configuration, "fixture-review", "", time.Time{}); err != nil {
				t.Fatal(err)
			}
			account, err := describeAccount(ctx, configuration, "Work")
			if (err == nil) != (scenario.identity != "") || account.Identity != scenario.identity || account.Label != scenario.label {
				t.Fatalf("describeAccount returned %#v, %v; want fingerprint %q and label %q", account, err, scenario.identity, scenario.label)
			}
			mu.Lock()
			defer mu.Unlock()
			if requests != 1 {
				t.Errorf("received %d About requests, want one", requests)
			}
		})
	}
}

func TestReviewedUploadUsesRemoteProxyAndVerifiedTLS(t *testing.T) {
	proxy, ca := localDriveEndpoint(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/drive/v3/about":
			fmt.Fprint(w, `{"user":{"permissionId":"fixture-account-id-a"}}`)
		case "/upload/drive/v3/files":
			if r.Method != http.MethodPost || r.Header.Get("Authorization") != "Bearer fixture-original" {
				t.Error("upload did not use the reviewed credential")
				w.WriteHeader(http.StatusForbidden)
				return
			}
			io.Copy(io.Discard, r.Body)
			fmt.Fprint(w, `{"id":"fixture-created"}`)
		default:
			t.Errorf("unexpected Drive operation: %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusForbidden)
		}
	})
	directory := t.TempDir()
	configuration := filepath.Join(directory, "rclone.conf")
	content := fmt.Appendf(nil, `[Work]
type = drive
token = {"access_token":"fixture-original","token_type":"Bearer"}
global.ca_cert = %s
global.http_proxy = http://127.0.0.1:1
override.ca_cert = %s
override.http_proxy = %s
`, filepath.Join(directory, "unused.pem"), ca, proxy)
	if err := os.WriteFile(configuration, content, 0600); err != nil {
		t.Fatal(err)
	}
	payload := filepath.Join(directory, "payload")
	if err := os.WriteFile(payload, []byte("reviewed bytes"), 0600); err != nil {
		t.Fatal(err)
	}

	ctx, settings := fs.AddConfig(context.Background())
	settings.HTTPProxy = "http://127.0.0.1:1"
	identity, err := identify(ctx, configuration, "Work")
	if err != nil || identity != fixtureIdentity {
		t.Fatalf("could not verify account via the configured proxy and CA: %v", err)
	}
	if err := upload(ctx, configuration, "Work", "same-folder", "file.txt", "relay-id", payload, identity); err != nil {
		t.Fatal(err)
	}
}

func writeFixtureDriveConfig(path, access, refresh string, expiry time.Time) error {
	return os.WriteFile(path, fmt.Appendf(nil, `[Work]
type = drive
token = {"access_token":%q,"refresh_token":%q,"token_type":"Bearer","expiry":%q}
token_url = https://www.googleapis.com/fixture-token
team_drive = same-team-drive
`, access, refresh, expiry.Format(time.RFC3339Nano)), 0600)
}

func localDriveContext(t *testing.T, handler http.HandlerFunc) context.Context {
	t.Helper()
	proxy, ca := localDriveEndpoint(t, handler)
	ctx, settings := fs.AddConfig(context.Background())
	settings.HTTPProxy = proxy
	settings.CaCert = []string{ca}
	return ctx
}

func localDriveEndpoint(t *testing.T, handler http.HandlerFunc) (proxyURL, certPath string) {
	t.Helper()
	public, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	certificate := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		DNSNames:              []string{"www.googleapis.com"},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(time.Hour),
		BasicConstraintsValid: true,
		IsCA:                  true,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, certificate, certificate, public, key)
	if err != nil {
		t.Fatal(err)
	}
	ca := filepath.Join(t.TempDir(), "fixture-ca.pem")
	if err := os.WriteFile(ca, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0600); err != nil {
		t.Fatal(err)
	}
	provider := httptest.NewUnstartedServer(handler)
	provider.TLS = &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}}}
	provider.StartTLS()
	t.Cleanup(provider.Close)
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
	t.Cleanup(proxy.Close)

	return proxy.URL, ca
}
