package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestCheckCopyUsesReviewedAccountForFolderAndAllPages(t *testing.T) {
	const name = "PairFinder-O'Hare.txt"
	configuration := filepath.Join(t.TempDir(), "rclone.conf")
	if err := writeFixtureDriveConfig(configuration, "fixture-original", "", time.Time{}); err != nil {
		t.Fatal(err)
	}
	var allowReplacementReads atomic.Bool
	ctx := localDriveContext(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			t.Errorf("copy check used %s", r.Method)
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		account := r.Header.Get("Authorization")
		if account == "Bearer fixture-replacement" && r.URL.Path != "/drive/v3/about" && !allowReplacementReads.Load() {
			t.Error("recovery inspected the folder under the unreviewed replacement account")
			w.WriteHeader(http.StatusForbidden)
			return
		}
		query := r.URL.Query()
		switch r.URL.Path {
		case "/drive/v3/about":
			switch account {
			case "Bearer fixture-original":
				fmt.Fprint(w, `{"user":{"permissionId":"fixture-account-id-a"}}`)
			case "Bearer fixture-replacement":
				fmt.Fprint(w, `{"user":{"permissionId":"fixture-account-id-b"}}`)
			default:
				t.Error("identity lookup used an unexpected credential")
				w.WriteHeader(http.StatusForbidden)
			}
		case "/drive/v3/files/same-folder":
			if query.Get("supportsAllDrives") != "true" {
				t.Error("folder lookup did not support shared drives")
			}
			if account == "Bearer fixture-original" {
				// Repoint the alias after the first read. Every page of this check must still use the reviewed account.
				if err := writeFixtureDriveConfig(configuration, "fixture-replacement", "", time.Time{}); err != nil {
					t.Error(err)
					w.WriteHeader(http.StatusInternalServerError)
					return
				}
			}
			fmt.Fprint(w, `{"id":"same-folder","mimeType":"application/vnd.google-apps.folder","driveId":"actual-shared-drive","capabilities":{"canListChildren":true}}`)
		case "/drive/v3/files":
			if query.Get("q") != `'same-folder' in parents and trashed = false and name = 'PairFinder-O\'Hare.txt'` ||
				query.Get("supportsAllDrives") != "true" || query.Get("includeItemsFromAllDrives") != "true" {
				t.Errorf("unexpected exact-name Google Drive query: %s", query.Encode())
			}
			switch account {
			case "Bearer fixture-original":
				if query.Get("corpora") != "drive" || query.Get("driveId") != "actual-shared-drive" {
					t.Error("copy check did not use the shared drive reported by the reviewed folder")
				}
				switch query.Get("pageToken") {
				case "":
					fmt.Fprintf(w, `{"files":[{"id":"first","name":%q,"parents":["same-folder"]}],"nextPageToken":"page-two"}`, name)
				case "page-two":
					fmt.Fprintf(w, `{"files":[{"id":"second","name":%q,"parents":["same-folder"]}]}`, name)
				default:
					t.Error("unexpected page token")
					w.WriteHeader(http.StatusBadRequest)
				}
			case "Bearer fixture-replacement":
				if query.Get("corpora") != "user" || query.Get("driveId") != "" {
					t.Error("an account with access to just the shared folder should use the user corpus")
				}
				fmt.Fprint(w, `{"files":[]}`)
			default:
				t.Error("copy lookup used an unexpected credential")
				w.WriteHeader(http.StatusForbidden)
			}
		default:
			t.Errorf("unexpected copy check operation: %s", r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	})

	matches, err := checkCopy(ctx, configuration, "Work", "same-folder", name, fixtureIdentity)
	if err != nil || matches != 2 {
		t.Fatalf("reviewed account copy check = %d, %v; want 2 matches", matches, err)
	}
	matches, err = checkCopy(ctx, configuration, "Work", "same-folder", name, fixtureIdentity)
	if matches != 0 || !errors.Is(err, errAccountChanged) {
		t.Fatalf("changed account copy check = %d, %v; want account-changed error", matches, err)
	}

	// The second account is allowed access to the same folder without a shared-drive membership.
	config, err := os.ReadFile(configuration)
	if err != nil {
		t.Fatal(err)
	}
	config = []byte(strings.ReplaceAll(string(config), "team_drive = same-team-drive", "root_folder_id = same-folder"))
	if err := os.WriteFile(configuration, config, 0600); err != nil {
		t.Fatal(err)
	}
	otherAccount, err := identify(ctx, configuration, "Work")
	if err != nil || otherAccount == fixtureIdentity {
		t.Fatalf("replacement account fingerprint = %q, %v", otherAccount, err)
	}
	allowReplacementReads.Store(true)
	matches, err = checkCopy(ctx, configuration, "Work", "same-folder", name, otherAccount)
	if err != nil || matches != 0 {
		t.Fatalf("replacement account's own copy check = %d, %v; want zero matches", matches, err)
	}
}

func TestCheckCopyWithholdsCountOnDeniedFolderOrInvalidPage(t *testing.T) {
	const readableFolder = `{"id":"same-folder","mimeType":"application/vnd.google-apps.folder","capabilities":{"canListChildren":true}}`
	const firstPage = `{"files":[{"id":"existing","name":"copy.txt","parents":["same-folder"]}],"nextPageToken":"next"}`
	for _, scenario := range []struct {
		name        string
		folderReply string
		secondPage  string
	}{
		{name: "folder access denied"},
		{name: "folder children cannot be listed", folderReply: `{"id":"same-folder","mimeType":"application/vnd.google-apps.folder","capabilities":{"canListChildren":false}}`},
		{name: "trashed folder", folderReply: `{"id":"same-folder","mimeType":"application/vnd.google-apps.folder","trashed":true,"capabilities":{"canListChildren":true}}`},
		{name: "provider error on the second page", folderReply: readableFolder},
		{name: "incomplete second page", folderReply: readableFolder, secondPage: `{"incompleteSearch":true,"files":[]}`},
		{name: "truncated second page", folderReply: readableFolder, secondPage: `{"files":[`},
		{name: "invalid empty second page", folderReply: readableFolder, secondPage: `{}`},
		{name: "unrelated result", folderReply: readableFolder, secondPage: `{"files":[{"id":"other","name":"copy.txt","parents":["elsewhere"]}]}`},
		{name: "duplicate file ID", folderReply: readableFolder, secondPage: `{"files":[{"id":"existing","name":"copy.txt","parents":["same-folder"]}]}`},
		{name: "repeated page token", folderReply: readableFolder, secondPage: `{"files":[],"nextPageToken":"next"}`},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			configuration := filepath.Join(t.TempDir(), "rclone.conf")
			if err := writeFixtureDriveConfig(configuration, "fixture-original", "", time.Time{}); err != nil {
				t.Fatal(err)
			}
			var listRequests atomic.Int32
			ctx := localDriveContext(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodGet || r.Header.Get("Authorization") != "Bearer fixture-original" {
					t.Errorf("unexpected copy check operation: %s %s", r.Method, r.URL.Path)
					w.WriteHeader(http.StatusForbidden)
					return
				}
				w.Header().Set("Content-Type", "application/json")
				switch r.URL.Path {
				case "/drive/v3/about":
					fmt.Fprint(w, `{"user":{"permissionId":"fixture-account-id-a"}}`)
				case "/drive/v3/files/same-folder":
					if scenario.folderReply == "" {
						w.WriteHeader(http.StatusForbidden)
					} else {
						fmt.Fprint(w, scenario.folderReply)
					}
				case "/drive/v3/files":
					request := listRequests.Add(1)
					if request == 1 && r.URL.Query().Get("pageToken") == "" {
						fmt.Fprint(w, firstPage)
					} else if request != 2 || r.URL.Query().Get("pageToken") != "next" {
						t.Error("copy check retried or requested an unexpected page")
						w.WriteHeader(http.StatusBadRequest)
					} else if scenario.secondPage == "" {
						w.WriteHeader(http.StatusServiceUnavailable)
					} else {
						fmt.Fprint(w, scenario.secondPage)
					}
				default:
					t.Errorf("unexpected Drive endpoint: %s", r.URL.Path)
					w.WriteHeader(http.StatusNotFound)
				}
			})
			matches, err := checkCopy(ctx, configuration, "Work", "same-folder", "copy.txt", fixtureIdentity)
			if err == nil || matches != 0 {
				t.Fatalf("copy check = %d, %v; want an error without a count", matches, err)
			}
			wantListRequests := int32(0)
			if scenario.folderReply == readableFolder {
				wantListRequests = 2
			}
			if got := listRequests.Load(); got != wantListRequests {
				t.Errorf("copy check sent %d list requests; want %d", got, wantListRequests)
			}
		})
	}
}

func TestCheckCopyWithholdsCountWhenFolderChangesAfterSearch(t *testing.T) {
	const readableFolder = `{"id":"same-folder","mimeType":"application/vnd.google-apps.folder","driveId":"original-drive","capabilities":{"canListChildren":true}}`
	for _, scenario := range []struct {
		name        string
		finalFolder string
	}{
		{name: "access revoked"},
		{name: "listing permission revoked", finalFolder: `{"id":"same-folder","mimeType":"application/vnd.google-apps.folder","driveId":"original-drive","capabilities":{"canListChildren":false}}`},
		{name: "folder moved to another drive", finalFolder: `{"id":"same-folder","mimeType":"application/vnd.google-apps.folder","driveId":"different-drive","capabilities":{"canListChildren":true}}`},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			configuration := filepath.Join(t.TempDir(), "rclone.conf")
			if err := writeFixtureDriveConfig(configuration, "fixture-original", "", time.Time{}); err != nil {
				t.Fatal(err)
			}
			var searchCompleted atomic.Bool
			ctx := localDriveContext(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodGet || r.Header.Get("Authorization") != "Bearer fixture-original" {
					t.Errorf("unexpected copy check operation: %s %s", r.Method, r.URL.Path)
					w.WriteHeader(http.StatusForbidden)
					return
				}
				w.Header().Set("Content-Type", "application/json")
				switch r.URL.Path {
				case "/drive/v3/about":
					fmt.Fprint(w, `{"user":{"permissionId":"fixture-account-id-a"}}`)
				case "/drive/v3/files/same-folder":
					switch {
					case !searchCompleted.Load():
						fmt.Fprint(w, readableFolder)
					case scenario.finalFolder != "":
						fmt.Fprint(w, scenario.finalFolder)
					default:
						w.WriteHeader(http.StatusForbidden)
					}
				case "/drive/v3/files":
					searchCompleted.Store(true)
					fmt.Fprint(w, `{"files":[]}`)
				default:
					t.Errorf("unexpected Drive endpoint: %s", r.URL.Path)
					w.WriteHeader(http.StatusNotFound)
				}
			})
			matches, err := checkCopy(ctx, configuration, "Work", "same-folder", "copy.txt", fixtureIdentity)
			if !searchCompleted.Load() || err == nil || matches != 0 {
				t.Fatalf("copy check after a folder change = %d, %v; want an error without a count", matches, err)
			}
		})
	}
}

func TestCheckCopyRejectsChangedAccountDuringSearch(t *testing.T) {
	t.Run("before the next page", func(t *testing.T) {
		assertCheckCopyRejectsChangedAccount(t, `{"files":[{"id":"existing","name":"copy.txt","parents":["same-folder"]}],"nextPageToken":"next"}`)
	})
	t.Run("after the last page", func(t *testing.T) {
		assertCheckCopyRejectsChangedAccount(t, `{"files":[{"id":"existing","name":"copy.txt","parents":["same-folder"]}]}`)
	})
}

func assertCheckCopyRejectsChangedAccount(t *testing.T, firstPage string) {
	t.Helper()
	configuration := filepath.Join(t.TempDir(), "rclone.conf")
	expiry := time.Now().Add(12 * time.Second)
	if err := writeFixtureDriveConfig(configuration, "fixture-original", "fixture-original-refresh", expiry); err != nil {
		t.Fatal(err)
	}
	var firstPageServed atomic.Bool
	ctx := localDriveContext(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		account := r.Header.Get("Authorization")
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/drive/v3/about" && account == "Bearer fixture-original":
			fmt.Fprint(w, `{"user":{"permissionId":"fixture-account-id-a"}}`)
		case r.Method == http.MethodGet && r.URL.Path == "/drive/v3/about" && account == "Bearer fixture-refreshed":
			fmt.Fprint(w, `{"user":{"permissionId":"fixture-account-id-b"}}`)
		case r.Method == http.MethodGet && r.URL.Path == "/drive/v3/files/same-folder" && account == "Bearer fixture-original":
			fmt.Fprint(w, `{"id":"same-folder","mimeType":"application/vnd.google-apps.folder","capabilities":{"canListChildren":true}}`)
		case r.Method == http.MethodGet && r.URL.Path == "/drive/v3/files" && account == "Bearer fixture-original" && r.URL.Query().Get("pageToken") == "":
			// The pinned OAuth source refreshes tokens during the final ten seconds of their lifetime.
			time.Sleep(time.Until(expiry.Add(-9 * time.Second)))
			firstPageServed.Store(true)
			fmt.Fprint(w, firstPage)
		case r.Method == http.MethodPost && r.URL.Path == "/fixture-token":
			if r.ParseForm() != nil || r.Form.Get("refresh_token") != "fixture-original-refresh" {
				t.Error("unexpected token refresh")
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			fmt.Fprint(w, `{"access_token":"fixture-refreshed","token_type":"Bearer","expires_in":3600}`)
		default:
			t.Errorf("copy check sent an unexpected request: %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusForbidden)
		}
	})
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	matches, err := checkCopy(ctx, configuration, "Work", "same-folder", "copy.txt", fixtureIdentity)
	if !firstPageServed.Load() || matches != 0 || !errors.Is(err, errAccountChanged) {
		t.Fatalf("copy check with changed account after the first page = %d, %v; want account-changed error", matches, err)
	}
}
