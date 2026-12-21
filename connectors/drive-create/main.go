package main

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/rclone/rclone/backend/drive"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config"
	"github.com/rclone/rclone/fs/config/configfile"
	"github.com/rclone/rclone/fs/fspath"
	"github.com/rclone/rclone/fs/object"
)

const transferProperty = "pairfinder-relay-id"
const maxUpload = 512 * 1024 * 1024

var driveID = regexp.MustCompile(`^[A-Za-z0-9_-]{1,255}$`)

func main() {
	// PairFinder receives a fixed diagnostic instead of rclone configuration or HTTP details.
	slog.SetDefault(slog.New(slog.NewTextHandler(io.Discard, nil)))
	err := fs.GlobalOptionsInit()
	fs.GetConfig(context.Background()).AskPassword = false
	if err != nil || len(os.Args) != 7 || upload(context.Background(), os.Args[1], os.Args[2], os.Args[3], os.Args[4], os.Args[5], os.Args[6]) != nil {
		fmt.Fprintln(os.Stderr, "The Google Drive create request could not be confirmed.")
		os.Exit(1)
	}
}

func upload(ctx context.Context, configPath, remote, folderID, name, marker, payload string) error {
	if !filepath.IsAbs(configPath) || !filepath.IsAbs(payload) || fspath.CheckConfigName(remote) != nil ||
		!driveID.MatchString(folderID) || !driveID.MatchString(marker) || !validLeaf(name) {
		return fmt.Errorf("invalid reviewed Drive upload")
	}
	if err := config.SetConfigPath(configPath); err != nil {
		return err
	}
	configfile.Install()
	if backend, _ := config.FileGetValue(remote, "type"); backend != "drive" {
		return fmt.Errorf("the reviewed Google Drive remote is unavailable")
	}
	ctx, settings := fs.AddConfig(ctx)
	settings.ConnectTimeout = fs.Duration(8 * time.Second)
	settings.Timeout = fs.Duration(15 * time.Second)
	settings.LowLevelRetries = 1
	settings.Metadata = true

	file, err := os.Open(payload)
	if err != nil {
		return err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() > maxUpload {
		return fmt.Errorf("the staged file is unavailable")
	}

	// Resolve the reviewed folder by ID in the same live view as the relay checks.
	// Preserve the leaf and binary format regardless of remote import settings.
	target := remote + ",root_folder_id=" + folderID +
		",shared_with_me=false,starred_only=false,trashed_only=false,skip_shortcuts=true" +
		",encoding='Slash,Ctl,Del,Dot',skip_gdocs=true,import_formats=:"
	destination, err := fs.NewFs(ctx, target)
	if err != nil {
		return err
	}
	googleDrive, ok := destination.(*drive.Fs)
	if !ok || googleDrive.Features().PutUnchecked == nil {
		return fmt.Errorf("create-only Google Drive backend unavailable")
	}
	source := object.NewStaticObjectInfo(name, info.ModTime(), info.Size(), true, nil, nil)
	_, err = googleDrive.Features().PutUnchecked(ctx, file, source, fs.MetadataOption{transferProperty: marker})
	return err
}

func validLeaf(name string) bool {
	return len(name) > 0 && len(name) <= 255 && name != "." && name != ".." &&
		utf8.ValidString(name) && !strings.ContainsAny(name, "/\\") &&
		strings.IndexFunc(name, unicode.IsControl) < 0
}
