package main

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"google.golang.org/api/drive/v3"
)

const maxCopyMatches = 5000

type copyCheckResult struct {
	Matches int `json:"copyMatches"`
}

func checkCopy(ctx context.Context, configPath, remote, folderID, name, expectedAccount string) (int, error) {
	if !driveID.MatchString(folderID) || !validLeaf(name) || !accountHash.MatchString(expectedAccount) {
		return 0, errors.New("invalid reviewed Drive copy check")
	}
	session, err := openDriveSession(ctx, configPath, remote)
	if err != nil {
		return 0, err
	}
	defer session.close()
	tokens := session.verifiedTokens(ctx, expectedAccount)
	if _, err := tokens.Token(); err != nil {
		return 0, err
	}
	service, err := session.service(ctx, tokens)
	if err != nil {
		return 0, err
	}

	sharedDriveID, err := copyFolderDriveID(ctx, service, folderID)
	if err != nil {
		return 0, err
	}

	escapedName := strings.ReplaceAll(name, "'", "\\'")
	query := fmt.Sprintf("'%s' in parents and trashed = false and name = '%s'", folderID, escapedName)
	list := service.Files.List().Q(query).Spaces("drive").SupportsAllDrives(true).
		IncludeItemsFromAllDrives(true).Corpora("user").PageSize(100).
		Fields("kind,incompleteSearch,nextPageToken,files(id,name,trashed,parents)")
	// A remote configured for a single shared folder can be used by someone
	// who can list that folder but is not a member of the entire shared drive.
	if sharedDriveID != "" && session.options.TeamDriveID != "" {
		list.Corpora("drive").DriveId(sharedDriveID)
	}
	ids := make(map[string]struct{})
	pages := make(map[string]struct{})
	err = list.Pages(ctx, func(page *drive.FileList) error {
		if page == nil || page.IncompleteSearch ||
			(page.Files == nil && page.NextPageToken == "" && page.Kind != "drive#fileList") {
			return errors.New("incomplete Drive copy search")
		}
		for _, file := range page.Files {
			if file == nil || !driveID.MatchString(file.Id) || file.Name != name || file.Trashed ||
				len(file.Parents) != 1 || file.Parents[0] != folderID {
				return errors.New("invalid Drive copy result")
			}
			if _, duplicate := ids[file.Id]; duplicate || len(ids) >= maxCopyMatches {
				return errors.New("invalid Drive copy result count")
			}
			ids[file.Id] = struct{}{}
		}
		if next := page.NextPageToken; next != "" {
			if _, duplicate := pages[next]; duplicate || len(pages) >= maxCopyMatches {
				return errors.New("invalid Drive copy pagination")
			}
			pages[next] = struct{}{}
		}
		return nil
	})
	if err != nil {
		return 0, err
	}
	// A completed search can return an empty page after folder access is revoked.
	currentDriveID, err := copyFolderDriveID(ctx, service, folderID)
	if err != nil {
		return 0, err
	}
	if currentDriveID != sharedDriveID {
		return 0, errors.New("the reviewed folder changed drives during the copy search")
	}
	return len(ids), nil
}

func copyFolderDriveID(ctx context.Context, service *drive.Service, folderID string) (string, error) {
	folder, err := service.Files.Get(folderID).Context(ctx).SupportsAllDrives(true).
		Fields("id,mimeType,trashed,driveId,capabilities(canListChildren)").Do()
	if err != nil {
		return "", err
	}
	if folder == nil || folder.Id != folderID || folder.MimeType != "application/vnd.google-apps.folder" ||
		folder.Trashed || folder.Capabilities == nil || !folder.Capabilities.CanListChildren {
		return "", errors.New("the reviewed Drive folder is unavailable")
	}
	if folder.DriveId != "" && !driveID.MatchString(folder.DriveId) {
		return "", errors.New("invalid reviewed shared drive ID")
	}
	return folder.DriveId, nil
}
