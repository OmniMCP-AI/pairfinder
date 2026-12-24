package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/rclone/rclone/fs"
	"google.golang.org/api/drive/v3"
	"google.golang.org/api/googleapi"
)

const transferProperty = "pairfinder-relay-id"
const maxUpload = 512 * 1024 * 1024

var driveID = regexp.MustCompile(`^[A-Za-z0-9_-]{1,255}$`)
var accountHash = regexp.MustCompile(`^[a-f0-9]{64}$`)
var errAccountChanged = errors.New("the Google Drive account has changed")

func main() {
	// PairFinder receives a fixed diagnostic instead of rclone configuration or HTTP details.
	slog.SetDefault(slog.New(slog.NewTextHandler(io.Discard, nil)))
	ctx := context.Background()
	describeRequested := len(os.Args) == 4 && os.Args[1] == "--describe-account"
	checkRequested := len(os.Args) > 1 && os.Args[1] == "--check-copy"
	if fs.GlobalOptionsInit() == nil {
		fs.GetConfig(ctx).AskPassword = false
		var err error
		switch {
		case len(os.Args) == 4 && os.Args[1] == "--identify":
			if identity, err := identify(ctx, os.Args[2], os.Args[3]); err == nil {
				fmt.Println(identity)
				return
			}
		case describeRequested:
			if account, err := describeAccount(ctx, os.Args[2], os.Args[3]); err == nil {
				if json.NewEncoder(os.Stdout).Encode(account) == nil {
					return
				}
			}
		case checkRequested:
			if len(os.Args) == 7 {
				var matches int
				matches, err = checkCopy(ctx, os.Args[2], os.Args[3], os.Args[4], os.Args[5], os.Args[6])
				if err == nil && json.NewEncoder(os.Stdout).Encode(copyCheckResult{Matches: matches}) == nil {
					return
				}
			}
		case len(os.Args) == 8:
			err = upload(ctx, os.Args[1], os.Args[2], os.Args[3], os.Args[4], os.Args[5], os.Args[6], os.Args[7])
			if err == nil {
				return
			}
		}
		if errors.Is(err, errAccountChanged) {
			fmt.Fprintln(os.Stderr, "The Google Drive account changed. Review the destination again.")
			os.Exit(3)
		}
	}
	fmt.Fprintln(os.Stderr, "The Google Drive request could not be confirmed.")
	if describeRequested {
		// Legacy helpers exit 1 with no output for an unknown flag.
		os.Exit(2)
	}
	os.Exit(1)
}

func identify(ctx context.Context, configPath, remote string) (string, error) {
	account, err := inspectConfiguredAccount(ctx, configPath, remote, false)
	return account.Identity, err
}

func describeAccount(ctx context.Context, configPath, remote string) (driveAccount, error) {
	return inspectConfiguredAccount(ctx, configPath, remote, true)
}

func inspectConfiguredAccount(ctx context.Context, configPath, remote string, includeLabel bool) (driveAccount, error) {
	session, err := openDriveSession(ctx, configPath, remote)
	if err != nil {
		return driveAccount{}, err
	}
	defer session.close()
	token, err := session.tokens.Token()
	if err != nil {
		return driveAccount{}, err
	}
	return session.account(ctx, token, includeLabel)
}

func upload(ctx context.Context, configPath, remote, folderID, name, marker, payload, expectedAccount string) error {
	if !filepath.IsAbs(payload) || !driveID.MatchString(folderID) || !driveID.MatchString(marker) ||
		!validLeaf(name) || !accountHash.MatchString(expectedAccount) {
		return errors.New("invalid reviewed Drive upload")
	}

	file, err := os.Open(payload)
	if err != nil {
		return err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() > maxUpload {
		return errors.New("the staged file is unavailable")
	}

	session, err := openDriveSession(ctx, configPath, remote)
	if err != nil {
		return err
	}
	defer session.close()
	verifiedTokens := session.verifiedTokens(ctx, expectedAccount)
	if _, err := verifiedTokens.Token(); err != nil {
		return err
	}
	service, err := session.service(ctx, verifiedTokens)
	if err != nil {
		return err
	}

	// A create call targets the reviewed parent ID directly and never resolves a sibling by name.
	mimeType := fs.MimeTypeFromName(name)
	metadata := &drive.File{
		Name:         name,
		Parents:      []string{folderID},
		MimeType:     mimeType,
		ModifiedTime: info.ModTime().Format(time.RFC3339Nano),
		Properties:   map[string]string{transferProperty: marker},
	}
	create := service.Files.Create(metadata).Context(ctx).Fields("id").
		SupportsAllDrives(true).KeepRevisionForever(session.options.KeepRevisionForever)
	if info.Size() < int64(session.options.UploadCutoff) {
		create.Media(file, googleapi.ContentType(mimeType), googleapi.ChunkSize(0))
	} else {
		create.Header().Set("X-Upload-Content-Length", strconv.FormatInt(info.Size(), 10))
		if info.Size() < int64(session.options.ChunkSize) {
			// Media selects multipart if the payload fits in a partial first chunk.
			create.ResumableMedia(ctx, file, info.Size(), mimeType)
		} else {
			create.Media(file, googleapi.ContentType(mimeType), googleapi.ChunkSize(int(session.options.ChunkSize)))
		}
	}
	created, err := create.Do()
	if err != nil || created == nil || created.Id == "" {
		// A failed response or a stopped resumable session does not confirm the outcome.
		return errors.New("the Google Drive create could not be confirmed")
	}
	return nil
}

func validLeaf(name string) bool {
	return len(name) > 0 && len(name) <= 255 && name != "." && name != ".." &&
		utf8.ValidString(name) && !strings.ContainsAny(name, "/\\") &&
		strings.IndexFunc(name, unicode.IsControl) < 0
}
