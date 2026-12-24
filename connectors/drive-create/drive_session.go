package main

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode"

	rcloneDrive "github.com/rclone/rclone/backend/drive"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config"
	"github.com/rclone/rclone/fs/config/configfile"
	"github.com/rclone/rclone/fs/config/configmap"
	"github.com/rclone/rclone/fs/config/configstruct"
	"github.com/rclone/rclone/fs/fshttp"
	"github.com/rclone/rclone/fs/fspath"
	"github.com/rclone/rclone/lib/env"
	"github.com/rclone/rclone/lib/oauthutil"
	"golang.org/x/oauth2"
	"golang.org/x/oauth2/google"
	"google.golang.org/api/drive/v3"
	"google.golang.org/api/googleapi"
	"google.golang.org/api/option"
)

type driveSession struct {
	options rcloneDrive.Options
	client  *http.Client
	tokens  oauth2.TokenSource
	close   func()
}

func openDriveSession(ctx context.Context, configPath, remote string) (*driveSession, error) {
	if !filepath.IsAbs(configPath) || fspath.CheckConfigName(remote) != nil {
		return nil, errors.New("invalid reviewed Drive remote")
	}
	if err := config.SetConfigPath(configPath); err != nil {
		return nil, err
	}
	configfile.Install()
	if backend, _ := config.FileGetValue(remote, "type"); backend != "drive" {
		return nil, errors.New("the reviewed Google Drive remote is unavailable")
	}
	backend, err := fs.Find("drive")
	if err != nil {
		return nil, err
	}
	live := fs.ConfigMap(backend.Prefix, backend.Options, remote, nil)
	// rclone can save refreshed tokens in this private mapper for the lifetime of the attempt.
	// Neither a refresh nor a concurrent config edit can switch its configured credentials.
	snapshot := make(configmap.Simple, len(backend.Options))
	for _, setting := range backend.Options {
		if value, ok := live.Get(setting.Name); ok {
			snapshot[setting.Name] = value
		}
	}
	session := new(driveSession)
	if err := configstruct.Set(snapshot, &session.options); err != nil {
		return nil, err
	}
	chunkSize := session.options.ChunkSize
	if chunkSize < googleapi.MinUploadChunkSize || chunkSize&(chunkSize-1) != 0 {
		return nil, errors.New("invalid Drive upload chunk size")
	}

	ctx, settings := fs.AddConfig(ctx)
	settings.ConnectTimeout = fs.Duration(8 * time.Second)
	settings.Timeout = fs.Duration(15 * time.Second)
	settings.AskPassword = false
	settings.Dump = 0
	settings.Headers = nil
	// Keep the configured trust and route for this remote scoped to the attempt.
	network := make(configmap.Simple)
	for _, key := range []string{"ca_cert", "http_proxy", "client_cert", "client_key", "client_pass"} {
		if value, ok := live.Get("override." + key); ok {
			network[key] = value
		} else if value, ok := live.Get("global." + key); ok {
			network[key] = value
		}
	}
	if err := configstruct.Set(network, settings); err != nil {
		return nil, err
	}
	transport := fshttp.NewTransportCustom(ctx, func(t *http.Transport) {
		if session.options.DisableHTTP2 {
			t.TLSNextProto = map[string]func(string, *tls.Conn) http.RoundTripper{}
		}
	})
	base := &http.Client{
		Transport: transport,
		CheckRedirect: func(request *http.Request, previous []*http.Request) error {
			// The request body may contain a refresh token or a signed credential.
			origin := previous[0].URL
			if len(previous) >= 10 || request.URL.Scheme != origin.Scheme || request.URL.Host != origin.Host {
				return http.ErrUseLastResponse
			}
			return nil
		},
	}
	session.tokens, err = driveTokens(ctx, base, backend, remote, snapshot, session.options)
	if err != nil {
		transport.CloseIdleConnections()
		return nil, err
	}
	session.client = &http.Client{
		Transport: driveTransport{transport},
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	session.close = transport.CloseIdleConnections
	return session, nil
}

func driveTokens(ctx context.Context, base *http.Client, backend *fs.RegInfo, remote string, snapshot configmap.Simple, options rcloneDrive.Options) (oauth2.TokenSource, error) {
	ctx = oauthutil.Context(ctx, base)
	credentials := []byte(options.ServiceAccountCredentials)
	if len(credentials) == 0 && options.ServiceAccountFile != "" {
		var err error
		credentials, err = os.ReadFile(env.ShellExpand(options.ServiceAccountFile))
		if err != nil {
			return nil, err
		}
	}
	if len(credentials) != 0 {
		configuration, err := google.JWTConfigFromJSON(credentials, driveScopes(options.Scope)...)
		if err != nil {
			return nil, err
		}
		configuration.Subject = options.Impersonate
		return configuration.TokenSource(ctx), nil
	}
	if options.EnvAuth {
		return google.DefaultTokenSource(ctx, driveScopes(options.Scope)...)
	}
	// This stage of the pinned Drive config callback supplies its registered
	// OAuth defaults without starting interactive configuration.
	oauth, err := backend.Config(ctx, remote, snapshot, fs.ConfigIn{State: "oauth"})
	if err != nil || oauth == nil {
		return nil, errors.New("Drive OAuth defaults unavailable")
	}
	optionsWithOAuth, ok := oauth.OAuth.(*oauthutil.Options)
	if !ok || optionsWithOAuth.OAuth2Config == nil {
		return nil, errors.New("Drive OAuth defaults unavailable")
	}
	_, tokens, err := oauthutil.NewClientWithBaseClient(ctx, remote, snapshot, optionsWithOAuth.OAuth2Config, base)
	return tokens, err
}

func driveScopes(value string) []string {
	if value == "" {
		return []string{drive.DriveScope}
	}
	scopes := strings.Split(value, ",")
	for index, scope := range scopes {
		scopes[index] = "https://www.googleapis.com/auth/" + strings.TrimSpace(scope)
	}
	return scopes
}

func (session *driveSession) service(ctx context.Context, tokens oauth2.TokenSource) (*drive.Service, error) {
	client := oauth2.NewClient(oauthutil.Context(ctx, session.client), tokens)
	return drive.NewService(ctx, option.WithHTTPClient(client))
}

type driveAccount struct {
	Identity string `json:"accountIdentity"`
	Label    string `json:"accountLabel,omitempty"`
}

func (session *driveSession) account(ctx context.Context, token *oauth2.Token, includeLabel bool) (driveAccount, error) {
	if token == nil || token.AccessToken == "" {
		return driveAccount{}, errors.New("Drive authorization unavailable")
	}
	client := oauth2.NewClient(oauthutil.Context(ctx, session.client), oauth2.StaticTokenSource(token))
	service, err := drive.NewService(ctx, option.WithHTTPClient(client))
	if err != nil {
		return driveAccount{}, err
	}
	fields := "user(permissionId)"
	if includeLabel {
		fields = "user(permissionId,displayName,emailAddress)"
	}
	query := url.Values{"fields": {fields}, "alt": {"json"}, "prettyPrint": {"false"}}
	endpoint := googleapi.ResolveRelative(service.BasePath, "about") + "?" + query.Encode()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return driveAccount{}, errors.New("Drive account request unavailable")
	}
	response, err := client.Do(request)
	if err != nil {
		return driveAccount{}, errors.New("Drive account request failed")
	}
	defer response.Body.Close()
	if response.StatusCode < http.StatusOK || response.StatusCode >= http.StatusMultipleChoices {
		return driveAccount{}, errors.New("Drive account request failed")
	}
	// Decode optional display fields independently to keep fingerprint checks usable.
	var about struct {
		User struct {
			PermissionID string          `json:"permissionId"`
			DisplayName  json.RawMessage `json:"displayName"`
			EmailAddress json.RawMessage `json:"emailAddress"`
		} `json:"user"`
	}
	const maxAboutBytes = 64 * 1024
	body, err := io.ReadAll(io.LimitReader(response.Body, maxAboutBytes+1))
	if err != nil || len(body) > maxAboutBytes || json.Unmarshal(body, &about) != nil || about.User.PermissionID == "" {
		return driveAccount{}, errors.New("Drive account identity unavailable")
	}
	digest := sha256.Sum256([]byte(about.User.PermissionID))
	account := driveAccount{Identity: hex.EncodeToString(digest[:])}
	if includeLabel {
		account.Label = cleanAccountLabel(about.User.EmailAddress)
		if account.Label == "" {
			account.Label = cleanAccountLabel(about.User.DisplayName)
		}
	}
	return account, nil
}

func cleanAccountLabel(raw json.RawMessage) string {
	var label string
	if json.Unmarshal(raw, &label) != nil || len(label) > 254 || strings.ContainsRune(label, '\uFFFD') ||
		strings.IndexFunc(label, func(character rune) bool { return !unicode.IsGraphic(character) }) >= 0 {
		return ""
	}
	return strings.TrimSpace(label)
}

type tokenRequest func() (*oauth2.Token, error)

func (request tokenRequest) Token() (*oauth2.Token, error) { return request() }

func (session *driveSession) verifiedTokens(ctx context.Context, expected string) oauth2.TokenSource {
	// ReuseTokenSource also serializes refresh and identity checks for concurrent callers.
	var verified *oauth2.Token
	return oauth2.ReuseTokenSource(nil, tokenRequest(func() (*oauth2.Token, error) {
		token, err := session.tokens.Token()
		if err != nil {
			return nil, err
		}
		if verified != nil && token != nil && token.AccessToken == verified.AccessToken && token.Type() == verified.Type() {
			return token, nil
		}
		account, err := session.account(ctx, token, false)
		if err != nil {
			return nil, err
		}
		if account.Identity != expected {
			return nil, errAccountChanged
		}
		verified = token
		return token, nil
	}))
}

// A resumable session URL comes from the provider response. Keep bearer tokens on Drive's HTTPS endpoint.
type driveTransport struct{ base http.RoundTripper }

func (transport driveTransport) RoundTrip(request *http.Request) (*http.Response, error) {
	host := request.URL.Host
	if request.URL.Scheme != "https" || (host != "www.googleapis.com" && host != "www.mtls.googleapis.com") {
		if request.Body != nil {
			_ = request.Body.Close()
		}
		return nil, errors.New("unexpected Drive API endpoint")
	}
	if request.Method == http.MethodPost && request.GetBody != nil {
		// A replayable body lets the HTTP/2 transport retry some failed POST streams.
		request = request.Clone(request.Context())
		request.GetBody = nil
	}
	response, err := transport.base.RoundTrip(request)
	if err != nil || response == nil || response.StatusCode >= http.StatusBadRequest {
		if response != nil {
			_ = response.Body.Close()
		}
		// The review authorizes one attempt. In particular, the SDK must not
		// retry a chunk whose response was lost after it may have been committed.
		return nil, errors.New("Drive request failed")
	}
	if request.Method == http.MethodPost && request.Header.Get("X-GUploader-No-308") == "yes" &&
		(response.StatusCode == http.StatusPermanentRedirect || response.Header.Get("X-Http-Status-Code-Override") == "308") {
		chunk, _, _ := strings.Cut(request.Header.Get("Content-Range"), "/")
		_, end, hasEnd := strings.Cut(chunk, "-")
		if !hasEnd || response.Header.Get("Range") != "bytes=0-"+end || response.Header.Get("Location") != "" {
			_ = response.Body.Close()
			return nil, errors.New("Drive did not acknowledge the uploaded range")
		}
		// The SDK recognizes this equivalent form of the Drive chunk acknowledgement.
		response.StatusCode = http.StatusOK
		response.Status = "200 OK"
		response.Header.Set("X-Http-Status-Code-Override", "308")
	}
	return response, nil
}
