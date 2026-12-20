//! Fixed local conversions through the same confined copy and publication flow.

use super::{
    directory_flags, identity, open_directory, require_missing, CopyConfirmation, DirectoryPath,
    FileState, Stage,
};
use rustix::fd::{AsRawFd, OwnedFd};
use rustix::fs::{self, Access, AtFlags, FileType, Mode, OFlags, RenameFlags};
use serde::{Deserialize, Serialize};
use std::ffi::OsStr;
use std::fs::File;
use std::io::{self, BufReader, Read, Seek, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const SANDBOX: &str = "/usr/bin/sandbox-exec";
const MAX_OUTPUT: u64 = 32 * 1024 * 1024;
const SAMPLE_CHARACTERS: usize = 360;
const JSON_SAMPLE_BYTES: u64 = 4096;
const GZIP_HEADER: &[u8] = b"\x1f\x8b\x08";
// PairFinder opens the output descriptor. The staged input gets a literal
// read permission, and previews use a private input descriptor. Allow macOS libraries
// and fonts while overriding system.sb's filesystem, XPC and network permissions.
const PROFILE: &str = r#"
(version 1)
(deny default)
(import "system.sb")
(deny file*)
(deny file-test-existence)
(deny process-fork)
(deny process-exec*)
(deny network*)
(deny mach-lookup)
(allow process-exec (literal (param "UTILITY")))
(allow file-read-metadata file-test-existence (path-ancestors (param "INPUT")))
(allow file-read* file-test-existence
    (subpath "/System/Library") (subpath "/usr/lib") (subpath "/usr/share")
    (literal (param "UTILITY")) (literal "/dev/null") (literal (param "INPUT")))
"#;

#[derive(Clone, Copy)]
enum TextFormat {
    Rtf,
    Html,
}

impl TextFormat {
    fn extension(self) -> &'static str {
        match self {
            Self::Rtf => "rtf",
            Self::Html => "html",
        }
    }
}

#[derive(Clone, Copy)]
enum Recipe {
    Text(TextFormat, u8),
    Gzip(u8),
    Gunzip,
    PlistJson,
}

impl Recipe {
    fn utility(self) -> &'static str {
        match self {
            Self::Text(..) => "/usr/bin/textutil",
            Self::Gzip(_) | Self::Gunzip => "/usr/bin/gzip",
            Self::PlistJson => "/usr/bin/plutil",
        }
    }

    fn input_limit(self) -> u64 {
        match self {
            Self::Text(..) | Self::PlistJson => 2 * 1024 * 1024,
            Self::Gzip(_) | Self::Gunzip => 16 * 1024 * 1024,
        }
    }

    fn extensions(self) -> (Option<&'static str>, Option<&'static str>) {
        match self {
            Self::Text(format, _) => (Some("txt"), Some(format.extension())),
            Self::Gzip(_) => (None, Some("gz")),
            Self::Gunzip => (Some("gz"), None),
            Self::PlistJson => (Some("plist"), Some("json")),
        }
    }

    fn verify_input(self, bytes: &[u8]) -> io::Result<()> {
        match self {
            Self::Text(..) => as_text(bytes).map(|_| ()),
            Self::Gunzip if !bytes.starts_with(GZIP_HEADER) => {
                Err(io::Error::other("Choose a Gzip file."))
            }
            _ => Ok(()),
        }
    }

    fn verify_output(self, output: &mut File) -> io::Result<()> {
        let (expected, format): (&[u8], &str) = match self {
            Self::Text(TextFormat::Rtf, _) => (b"{\\rtf", "RTF"),
            Self::Text(TextFormat::Html, _) => (b"<!DOCTYPE html", "HTML"),
            Self::Gzip(_) => (GZIP_HEADER, "Gzip"),
            // Gzip checks the member checksums. Extracted bytes can have any format.
            Self::Gunzip => return output.rewind(),
            Self::PlistJson => {
                output.rewind()?;
                serde_json::from_reader::<_, serde::de::IgnoredAny>(BufReader::new(&mut *output))
                    .map_err(|_| io::Error::other("The converted output is not valid JSON."))?;
                return output.rewind();
            }
        };
        let mut header = [0; b"<!DOCTYPE html".len()];
        let header = &mut header[..expected.len()];
        output.rewind()?;
        output.read_exact(header)?;
        if header != expected {
            return Err(io::Error::other(format!(
                "Protected conversion did not produce {format}."
            )));
        }
        output.rewind()
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProtectedConversion {
    source: DirectoryPath,
    source_name: String,
    file: FileState,
    destination: DirectoryPath,
    output_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    points: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    html_points: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    gzip_level: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    expanded_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    plist_json_bytes: Option<u64>,
    stage_id: u64,
}

impl ProtectedConversion {
    /// Capture a no-write preview. The caller must authorize both paths.
    pub fn preview(source: &Path, output: &Path, points: u8) -> io::Result<(Self, String)> {
        Self::preview_text(source, output, TextFormat::Rtf, points)
    }

    /// Convert a bounded text sample to the markup that the save will produce.
    pub fn preview_html(source: &Path, output: &Path, points: u8) -> io::Result<(Self, String)> {
        let (plan, sample) = Self::preview_text(source, output, TextFormat::Html, points)?;
        let html = render_text_sample(plan.recipe()?, &sample)?;
        Ok((plan, html))
    }

    fn preview_text(
        source: &Path,
        output: &Path,
        format: TextFormat,
        points: u8,
    ) -> io::Result<(Self, String)> {
        validate_points(points)?;
        let (plan, bytes) = Self::preview_input(source, output, Recipe::Text(format, points))?;
        let mut characters = as_text(&bytes)?.chars();
        let mut sample: String = characters.by_ref().take(SAMPLE_CHARACTERS).collect();
        if characters.next().is_some() {
            sample.push('…');
        }
        Ok((plan, sample))
    }

    /// Preview the actual compressed size without publishing an output.
    pub fn preview_gzip(source: &Path, output: &Path, level: u8) -> io::Result<(Self, u64, u64)> {
        validate_gzip_level(level)?;
        let recipe = Recipe::Gzip(level);
        let (plan, bytes) = Self::preview_input(source, output, recipe)?;
        let compressed = preview_stdout(recipe, &bytes)?.metadata()?.len();
        Ok((plan, bytes.len() as u64, compressed))
    }

    /// Preview the actual expanded size without publishing an output.
    pub fn preview_gunzip(source: &Path, output: &Path) -> io::Result<(Self, u64, u64)> {
        let recipe = Recipe::Gunzip;
        let (mut plan, bytes) = Self::preview_input(source, output, recipe)?;
        let expanded = preview_stdout(recipe, &bytes)?.metadata()?.len();
        plan.expanded_bytes = Some(expanded);
        Ok((plan, bytes.len() as u64, expanded))
    }

    /// Convert a private input and preview the beginning of the resulting JSON.
    pub fn preview_plist_json(source: &Path, output: &Path) -> io::Result<(Self, String, u64)> {
        let recipe = Recipe::PlistJson;
        let (mut plan, bytes) = Self::preview_input(source, output, recipe)?;
        let converted = preview_stdout(recipe, &bytes)?;
        let size = converted.metadata()?.len();
        plan.plist_json_bytes = Some(size);
        let mut preview = Vec::new();
        converted
            .take(JSON_SAMPLE_BYTES)
            .read_to_end(&mut preview)?;
        // The converter produced valid UTF-8. A bounded display can cut one character.
        if let Err(incomplete) = std::str::from_utf8(&preview) {
            preview.truncate(incomplete.valid_up_to());
        }
        let mut sample = String::from_utf8(preview).map_err(io::Error::other)?;
        if size > JSON_SAMPLE_BYTES {
            sample.push_str("\n…");
        }
        Ok((plan, sample, size))
    }

    fn preview_input(source: &Path, output: &Path, recipe: Recipe) -> io::Result<(Self, Vec<u8>)> {
        require_utility(Path::new(recipe.utility()))?;
        require_utility(Path::new(SANDBOX))?;
        let (source_extension, output_extension) = recipe.extensions();
        let source_name = path_name(source, source_extension)?.to_owned();
        let output_name = path_name(output, output_extension)?.to_owned();
        let (source, from) = capture_parent(source.parent().unwrap())?;
        let (destination, to) = capture_parent(output.parent().unwrap())?;
        require_missing(&to, output_name.as_ref())?;
        require_writable(&to)?;
        let (input, file) = open_source(&from, source_name.as_ref(), recipe.input_limit())?;
        let bytes = read_source(input, &file, recipe.input_limit())?;
        recipe.verify_input(&bytes)?;
        let (points, html_points, gzip_level) = match recipe {
            Recipe::Text(TextFormat::Rtf, points) => (Some(points), None, None),
            Recipe::Text(TextFormat::Html, points) => (None, Some(points), None),
            Recipe::Gzip(level) => (None, None, Some(level)),
            Recipe::Gunzip | Recipe::PlistJson => (None, None, None),
        };
        let stage_id = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(io::Error::other)?
            .as_nanos() as u64;
        Ok((
            Self {
                source,
                source_name,
                file,
                destination,
                output_name,
                points,
                html_points,
                gzip_level,
                expanded_bytes: None,
                plist_json_bytes: None,
                stage_id,
            },
            bytes,
        ))
    }

    fn recipe(&self) -> io::Result<Recipe> {
        match (
            self.points,
            self.html_points,
            self.gzip_level,
            self.expanded_bytes,
            self.plist_json_bytes,
        ) {
            (Some(points), None, None, None, None) => {
                validate_points(points)?;
                Ok(Recipe::Text(TextFormat::Rtf, points))
            }
            (None, Some(points), None, None, None) => {
                validate_points(points)?;
                Ok(Recipe::Text(TextFormat::Html, points))
            }
            (None, None, Some(level), None, None) => {
                validate_gzip_level(level)?;
                Ok(Recipe::Gzip(level))
            }
            (None, None, None, Some(0..=MAX_OUTPUT), None) => Ok(Recipe::Gunzip),
            (None, None, None, None, Some(1..=MAX_OUTPUT)) => Ok(Recipe::PlistJson),
            _ => Err(io::Error::other(
                "Expected exactly one approved conversion.",
            )),
        }
    }

    pub fn paths(&self) -> io::Result<(PathBuf, PathBuf)> {
        let (source_extension, output_extension) = self.recipe()?.extensions();
        validate_name(&self.source_name, source_extension)?;
        validate_name(&self.output_name, output_extension)?;
        Ok((
            self.source.root_path().join(&self.source_name),
            self.destination.root_path().join(&self.output_name),
        ))
    }

    /// Literal argv of the approved utility. The runner captures stdout privately.
    pub fn argv(&self) -> io::Result<Vec<String>> {
        self.paths()?;
        let mut argv = conversion_argv(self.recipe()?);
        argv.extend(["--".to_owned(), self.stage_input()?]);
        Ok(argv)
    }

    /// Render the bounded sample through the same converter using private descriptors.
    pub fn preview_rtf(&self, sample: &str) -> io::Result<String> {
        let recipe = self.recipe()?;
        let Recipe::Text(TextFormat::Rtf, _) = recipe else {
            return Err(io::Error::other("Expected an RTF conversion."));
        };
        render_text_sample(recipe, sample)
    }

    /// Apply an explicitly approved preview. The caller must reauthorize both paths.
    pub fn apply(&self, cancelled: impl Fn() -> bool) -> io::Result<CopyConfirmation> {
        self.apply_with_utility(Path::new(self.recipe()?.utility()), cancelled)
    }

    fn apply_with_utility(
        &self,
        utility: &Path,
        cancelled: impl Fn() -> bool,
    ) -> io::Result<CopyConfirmation> {
        check_cancelled(&cancelled)?;
        require_utility(utility)?;
        require_utility(Path::new(SANDBOX))?;
        let argv = self.argv()?;
        let recipe = self.recipe()?;
        let source_name = Path::new(&self.source_name);
        let output_name = Path::new(&self.output_name);
        let from = self.source.open_parent(source_name)?;
        let to = self.destination.open_parent(output_name)?;
        require_local(&from)?;
        require_local(&to)?;
        require_missing(&to, output_name.as_os_str())?;
        require_writable(&to)?;
        let (input, observed) = open_source(&from, source_name.as_os_str(), recipe.input_limit())?;
        if observed != self.file {
            return Err(io::Error::other(
                "Source changed after preview. Review it again.",
            ));
        }
        let bytes = read_source(input, &observed, recipe.input_limit())?;
        recipe.verify_input(&bytes)?;
        check_cancelled(&cancelled)?;

        let stage = Stage::create(&to, self.stage_name().into())?;
        let stage = ConversionStage {
            dir: stage,
            input: self.stage_input_name(),
        };
        crate::recovery::private_directory_metadata(&File::from(stage.dir.directory.try_clone()?))
            .map_err(|error| {
                io::Error::new(
                    error.kind(),
                    "Cannot verify a private conversion staging folder.",
                )
            })?;
        let mut staged = create_file(&stage.dir.directory, stage.input)?;
        staged.write_all(&bytes)?;
        let mut output = create_file(&stage.dir.directory, OsStr::new("data"))?;
        self.destination.open_parent(output_name)?;
        stage.recheck()?;
        execute(
            recipe,
            &argv,
            argv.last().unwrap(),
            Stdio::null(),
            &output,
            &cancelled,
        )?;
        stage.recheck()?;
        recipe.verify_output(&mut output)?;
        output.sync_all()?;
        let staged_state = FileState::from(fs::fstat(&output)?);
        if self
            .expanded_bytes
            .or(self.plist_json_bytes)
            .is_some_and(|expected| staged_state.size != expected as i64)
        {
            return Err(io::Error::other(
                "Output size changed after preview. Review it again.",
            ));
        }
        if FileState::from(fs::statat(
            &stage.dir.directory,
            "data",
            AtFlags::SYMLINK_NOFOLLOW,
        )?) != staged_state
        {
            return Err(io::Error::other(
                "Staged output changed before publication.",
            ));
        }
        self.source.open_parent(source_name)?;
        self.destination.open_parent(output_name)?;
        if FileState::from(fs::statat(&from, source_name, AtFlags::SYMLINK_NOFOLLOW)?) != self.file
        {
            return Err(io::Error::other(
                "Source changed during conversion. Review it again.",
            ));
        }
        check_cancelled(&cancelled)?;
        fs::renameat_with(
            &stage.dir.directory,
            "data",
            &to,
            output_name,
            RenameFlags::NOREPLACE,
        )
        .map_err(|error| {
            if error == rustix::io::Errno::EXIST {
                io::Error::new(io::ErrorKind::AlreadyExists, "Destination already exists.")
            } else {
                error.into()
            }
        })?;
        Ok(self
            .destination
            .confirm_publication(output_name, &to, staged_state))
    }

    fn stage_name(&self) -> String {
        format!(".pairfinder-convert-{}", self.stage_id)
    }

    fn stage_input(&self) -> io::Result<String> {
        let path = self
            .destination
            .root_path()
            .join(self.stage_name())
            .join(self.stage_input_name());
        path.to_str()
            .map(str::to_owned)
            .ok_or_else(|| io::Error::other("Expected a UTF-8 destination path."))
    }

    fn stage_input_name(&self) -> &OsStr {
        // A source named "data" would collide with the private output.
        if self.source_name.eq_ignore_ascii_case("data") {
            OsStr::new("input")
        } else {
            OsStr::new(&self.source_name)
        }
    }
}

fn conversion_argv(recipe: Recipe) -> Vec<String> {
    match recipe {
        Recipe::Text(format, points) => [
            recipe.utility(),
            "-convert",
            format.extension(),
            "-format",
            "txt",
            "-inputencoding",
            "UTF-8",
            "-font",
            "Helvetica",
            "-fontsize",
            &points.to_string(),
            "-strip",
            "-stdout",
        ]
        .into_iter()
        .map(str::to_owned)
        .collect(),
        Recipe::Gzip(level) => vec![
            recipe.utility().to_owned(),
            "-n".to_owned(),
            "-c".to_owned(),
            format!("-{level}"),
        ],
        Recipe::Gunzip => [recipe.utility(), "-d", "-c"]
            .into_iter()
            .map(str::to_owned)
            .collect(),
        Recipe::PlistJson => [recipe.utility(), "-convert", "json", "-r", "-o", "-"]
            .into_iter()
            .map(str::to_owned)
            .collect(),
    }
}

fn render_text_sample(recipe: Recipe, sample: &str) -> io::Result<String> {
    let sample: String = sample.chars().take(SAMPLE_CHARACTERS + 1).collect();
    let mut rendered = String::new();
    preview_stdout(recipe, sample.as_bytes())?.read_to_string(&mut rendered)?;
    Ok(rendered)
}

fn preview_stdout(recipe: Recipe, bytes: &[u8]) -> io::Result<File> {
    let mut input = tempfile::tempfile()?;
    input.write_all(bytes)?;
    input.rewind()?;
    let mut output = tempfile::tempfile()?;
    let mut argv = conversion_argv(recipe);
    match recipe {
        Recipe::Text(..) => argv.push("-stdin".to_owned()),
        Recipe::PlistJson => argv.extend(["--".to_owned(), "-".to_owned()]),
        _ => {}
    }
    execute(recipe, &argv, "/dev/null", input.into(), &output, || false)?;
    recipe.verify_output(&mut output)?;
    Ok(output)
}

fn require_utility(path: &Path) -> io::Result<()> {
    std::fs::metadata(path)
        .and_then(|info| {
            if info.is_file() {
                Ok(fs::access(path, Access::EXEC_OK)?)
            } else {
                Err(io::Error::new(
                    io::ErrorKind::NotFound,
                    "Expected an installed utility.",
                ))
            }
        })
        .map_err(|error| {
            io::Error::new(
                error.kind(),
                format!("{} is unavailable. {error}", path.display()),
            )
        })
}

fn validate_points(points: u8) -> io::Result<()> {
    if (8..=48).contains(&points) {
        Ok(())
    } else {
        Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Font size must be between 8 and 48 points.",
        ))
    }
}

fn validate_gzip_level(level: u8) -> io::Result<()> {
    if (1..=9).contains(&level) {
        Ok(())
    } else {
        Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Compression level must be between 1 and 9.",
        ))
    }
}

fn path_name<'a>(path: &'a Path, extension: Option<&str>) -> io::Result<&'a str> {
    let name = path
        .file_name()
        .and_then(OsStr::to_str)
        .filter(|_| path.is_absolute())
        .ok_or_else(|| io::Error::other("Expected an absolute UTF-8 file path."))?;
    validate_name(name, extension)?;
    Ok(name)
}

fn validate_name(name: &str, extension: Option<&str>) -> io::Result<()> {
    if name.is_empty() || name == "." || name == ".." || name.contains(['/', '\0']) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Expected a filename without slashes.",
        ));
    }
    if let Some(extension) = extension {
        if !Path::new(name)
            .extension()
            .and_then(OsStr::to_str)
            .is_some_and(|value| value.eq_ignore_ascii_case(extension))
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!("Expected a .{extension} filename."),
            ));
        }
    }
    Ok(())
}

fn capture_parent(path: &Path) -> io::Result<(DirectoryPath, OwnedFd)> {
    let folder = open_directory(path)?;
    require_local(&folder)?;
    let id = identity(&folder)?;
    Ok((
        DirectoryPath {
            root: path.as_os_str().as_bytes().to_vec(),
            root_identity: id,
            parent_identity: id,
        },
        folder,
    ))
}

fn require_local(folder: &OwnedFd) -> io::Result<()> {
    let mut info = std::mem::MaybeUninit::<libc::statfs>::uninit();
    let flags = unsafe {
        if libc::fstatfs(folder.as_raw_fd(), info.as_mut_ptr()) != 0 {
            return Err(io::Error::last_os_error());
        }
        info.assume_init().f_flags
    };
    if flags & libc::MNT_LOCAL as u32 == 0 {
        return Err(io::Error::other(
            "Protected conversion requires local folders.",
        ));
    }
    Ok(())
}

fn require_writable(folder: &OwnedFd) -> io::Result<()> {
    fs::accessat(
        folder,
        ".",
        Access::WRITE_OK | Access::EXEC_OK,
        AtFlags::EACCESS,
    )?;
    Ok(())
}

fn open_source(parent: &OwnedFd, name: &OsStr, limit: u64) -> io::Result<(File, FileState)> {
    let input = File::from(fs::openat(
        parent,
        name,
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
        Mode::empty(),
    )?);
    let stat = fs::fstat(&input)?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
        || !(0..=limit as i64).contains(&stat.st_size)
    {
        return Err(io::Error::other(format!(
            "Choose a regular file of up to {} MiB.",
            limit / (1024 * 1024)
        )));
    }
    Ok((input, stat.into()))
}

fn read_source(mut input: File, expected: &FileState, limit: u64) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    (&mut input).take(limit + 1).read_to_end(&mut bytes)?;
    if bytes.len() as i64 != expected.size || FileState::from(fs::fstat(&input)?) != *expected {
        return Err(io::Error::other(
            "Source changed while reading. Review it again.",
        ));
    }
    Ok(bytes)
}

fn as_text(bytes: &[u8]) -> io::Result<&str> {
    std::str::from_utf8(bytes)
        .ok()
        .filter(|text| !text.contains('\0'))
        .ok_or_else(|| io::Error::other("Choose a UTF-8 text file without NUL bytes."))
}

struct ConversionStage<'a> {
    dir: Stage<'a>,
    input: &'a OsStr,
}

impl ConversionStage<'_> {
    fn recheck(&self) -> io::Result<()> {
        let current = fs::openat(
            self.dir.parent,
            &self.dir.name,
            directory_flags(),
            Mode::empty(),
        )?;
        if identity(current)? != identity(&self.dir.directory)? {
            return Err(io::Error::other("Private staging folder changed."));
        }
        Ok(())
    }
}

impl Drop for ConversionStage<'_> {
    fn drop(&mut self) {
        let _ = fs::unlinkat(&self.dir.directory, self.input, AtFlags::empty());
    }
}

fn create_file(parent: &OwnedFd, name: &OsStr) -> io::Result<File> {
    Ok(File::from(fs::openat(
        parent,
        name,
        OFlags::RDWR | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::RUSR | Mode::WUSR,
    )?))
}

fn check_cancelled(cancelled: impl Fn() -> bool) -> io::Result<()> {
    if cancelled() {
        Err(io::Error::new(
            io::ErrorKind::Interrupted,
            "Conversion cancelled.",
        ))
    } else {
        Ok(())
    }
}

fn execute(
    recipe: Recipe,
    argv: &[String],
    allowed_input_path: &str,
    stdin: Stdio,
    output: &File,
    cancelled: impl Fn() -> bool,
) -> io::Result<()> {
    check_cancelled(&cancelled)?;
    let mut command = Command::new(SANDBOX);
    command
        .args([
            "-D",
            &format!("UTILITY={}", recipe.utility()),
            "-D",
            &format!("INPUT={allowed_input_path}"),
            "-p",
            PROFILE,
        ])
        .args(argv)
        .env_clear()
        .env("LANG", "C")
        .current_dir("/")
        .stdin(stdin)
        .stdout(output.try_clone()?)
        .stderr(Stdio::null());
    // Limit the only output channel before entering the sandbox.
    unsafe {
        command.pre_exec(|| {
            // Let the converter report EFBIG if it reaches the output limit.
            if libc::signal(libc::SIGXFSZ, libc::SIG_IGN) == libc::SIG_ERR {
                return Err(io::Error::last_os_error());
            }
            let limit = libc::rlimit {
                rlim_cur: MAX_OUTPUT,
                rlim_max: MAX_OUTPUT,
            };
            if libc::setrlimit(libc::RLIMIT_FSIZE, &limit) == 0 {
                Ok(())
            } else {
                Err(io::Error::last_os_error())
            }
        });
    }
    let deadline = Instant::now() + Duration::from_secs(20);
    let mut child = command.spawn()?;
    let result = loop {
        if let Err(error) = check_cancelled(&cancelled) {
            break Err(error);
        }
        match child.try_wait() {
            Ok(Some(status)) if status.success() => return Ok(()),
            Ok(Some(status)) => {
                if matches!(recipe, Recipe::Gunzip) && output.metadata()?.len() == MAX_OUTPUT {
                    return Err(io::Error::other(
                        "Gzip extraction exceeds the 32 MiB output limit.",
                    ));
                }
                if matches!(recipe, Recipe::PlistJson) {
                    return Err(io::Error::other(
                        "Couldn’t convert this property list to JSON. Use a dictionary or array with JSON-compatible values.",
                    ));
                }
                return Err(io::Error::other(format!(
                    "Confined conversion failed ({status})."
                )));
            }
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(20)),
            Ok(None) => {
                break Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "Conversion timed out.",
                ))
            }
            Err(error) => break Err(error),
        }
    };
    let _ = child.kill();
    let _ = child.wait();
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use std::net::TcpListener;

    #[test]
    fn running_conversion_stops_and_drops_its_private_stage() {
        let fixture = tempfile::tempdir().unwrap();
        let folder = fixture.path().canonicalize().unwrap();
        let input = folder.join("input.txt");
        let output = folder.join("output.rtf");
        std::fs::write(&input, "copy me").unwrap();
        let (plan, _) = ProtectedConversion::preview(&input, &output, 12).unwrap();
        let stage_checks = Cell::new(0);
        let result = plan.apply(|| {
            let staged = folder.join(plan.stage_name());
            if staged.is_dir() {
                stage_checks.set(stage_checks.get() + 1);
                assert!(staged.join("data").exists());
                stage_checks.get() > 1
            } else {
                false
            }
        });
        assert!(matches!(result, Err(error) if error.kind() == io::ErrorKind::Interrupted));
        assert_eq!(stage_checks.get(), 2);
        assert_eq!(std::fs::read_dir(&folder).unwrap().count(), 1);
        assert_eq!(std::fs::read_to_string(&input).unwrap(), "copy me");
    }

    #[test]
    fn unavailable_utility_leaves_only_the_original() {
        let fixture = tempfile::tempdir().unwrap();
        let folder = fixture.path().canonicalize().unwrap();
        let input = folder.join("input.txt");
        std::fs::write(&input, "text").unwrap();
        let (plan, _) =
            ProtectedConversion::preview(&input, &folder.join("output.rtf"), 12).unwrap();
        let result = plan.apply_with_utility(&folder.join("missing-textutil"), || false);
        assert!(matches!(result, Err(error) if error.kind() == io::ErrorKind::NotFound));
        assert_eq!(std::fs::read_dir(&folder).unwrap().count(), 1);
    }

    #[test]
    fn sandbox_denies_other_files_and_direct_network_connections() {
        const UTILITY: &str = "/usr/bin/textutil";
        let fixture = tempfile::tempdir().unwrap();
        let folder = fixture.path().canonicalize().unwrap();
        let allowed = folder.join("staged.txt");
        let outside = folder.join("other.txt");
        let denied_output = folder.join("outside.rtf");
        std::fs::write(&allowed, "staged").unwrap();
        std::fs::write(&outside, "outside").unwrap();
        let parameter = format!("INPUT={}", allowed.display());
        let input = Command::new(SANDBOX)
            .args([
                "-D",
                "UTILITY=/usr/bin/textutil",
                "-D",
                &parameter,
                "-p",
                PROFILE,
                UTILITY,
                "-convert",
                "rtf",
                "-stdout",
                "--",
            ])
            .arg(&outside)
            .output()
            .unwrap();
        assert!(input.stdout.is_empty());
        assert!(String::from_utf8_lossy(&input.stderr).contains("Error reading"));

        let write = Command::new(SANDBOX)
            .args([
                "-D",
                "UTILITY=/usr/bin/textutil",
                "-D",
                &parameter,
                "-p",
                PROFILE,
                UTILITY,
                "-convert",
                "rtf",
                "-output",
            ])
            .arg(&denied_output)
            .arg("--")
            .arg(&allowed)
            .output()
            .unwrap();
        assert!(!write.status.success());
        assert!(!denied_output.exists());

        // Permit nc only in this local negative-control fixture. The production
        // launcher takes no caller-supplied executable or command arguments.
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port().to_string();
        let network = Command::new(SANDBOX)
            .args([
                "-D",
                "UTILITY=/usr/bin/nc",
                "-D",
                &parameter,
                "-p",
                PROFILE,
                "/usr/bin/nc",
                "-vz",
                "-G",
                "1",
                "127.0.0.1",
                &port,
            ])
            .output()
            .unwrap();
        assert!(!network.status.success());
        assert!(
            String::from_utf8_lossy(&network.stderr).contains("Operation not permitted"),
            "{}",
            String::from_utf8_lossy(&network.stderr)
        );
    }
}
