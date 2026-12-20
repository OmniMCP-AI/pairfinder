//! One local conversion: UTF-8 plain text to RTF using macOS textutil.

use super::{
    directory_flags, identity, open_directory, require_missing, CopyConfirmation, DirectoryPath,
    FileState, Stage,
};
use rustix::fd::{AsRawFd, OwnedFd};
use rustix::fs::{self, Access, AtFlags, FileType, Mode, OFlags, RenameFlags};
use serde::{Deserialize, Serialize};
use std::ffi::OsStr;
use std::fs::File;
use std::io::{self, Read, Seek, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const UTILITY: &str = "/usr/bin/textutil";
const SANDBOX: &str = "/usr/bin/sandbox-exec";
const MAX_INPUT: u64 = 2 * 1024 * 1024;
const MAX_OUTPUT: u64 = 32 * 1024 * 1024;
const SAMPLE_CHARACTERS: usize = 360;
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
(allow process-exec (literal "/usr/bin/textutil"))
(allow file-read-metadata file-test-existence (path-ancestors (param "INPUT")))
(allow file-read* file-test-existence
    (subpath "/System/Library") (subpath "/usr/lib") (subpath "/usr/share")
    (literal "/usr/bin/textutil") (literal "/dev/null") (literal (param "INPUT")))
"#;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProtectedConversion {
    source: DirectoryPath,
    source_name: String,
    file: FileState,
    destination: DirectoryPath,
    output_name: String,
    points: u8,
    stage_id: u64,
}

impl ProtectedConversion {
    /// Capture a no-write preview. The caller must authorize both paths.
    pub fn preview(source: &Path, output: &Path, points: u8) -> io::Result<(Self, String)> {
        require_utility(Path::new(UTILITY))?;
        require_utility(Path::new(SANDBOX))?;
        let source_name = path_name(source, "txt")?.to_owned();
        let output_name = path_name(output, "rtf")?.to_owned();
        validate_points(points)?;
        let (source, from) = capture_parent(source.parent().unwrap())?;
        let (destination, to) = capture_parent(output.parent().unwrap())?;
        require_missing(&to, output_name.as_ref())?;
        require_writable(&to)?;
        let (input, file) = open_source(&from, source_name.as_ref())?;
        let text = read_source(input, &file)?;
        let mut characters = text.chars();
        let mut sample: String = characters.by_ref().take(SAMPLE_CHARACTERS).collect();
        if characters.next().is_some() {
            sample.push('…');
        }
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
                stage_id,
            },
            sample,
        ))
    }

    pub fn paths(&self) -> io::Result<(PathBuf, PathBuf)> {
        validate_name(&self.source_name, "txt")?;
        validate_name(&self.output_name, "rtf")?;
        validate_points(self.points)?;
        Ok((
            self.source.root_path().join(&self.source_name),
            self.destination.root_path().join(&self.output_name),
        ))
    }

    /// Literal argv of the one utility. The runner redirects stdout privately.
    pub fn argv(&self) -> io::Result<Vec<String>> {
        self.paths()?;
        let mut argv = self.conversion_argv();
        argv.extend(["--".to_owned(), self.stage_input()?]);
        Ok(argv)
    }

    /// Render the bounded sample through the same converter using private descriptors.
    pub fn preview_rtf(&self, sample: &str) -> io::Result<String> {
        validate_points(self.points)?;
        let sample: String = sample.chars().take(SAMPLE_CHARACTERS + 1).collect();
        let mut input = tempfile::tempfile()?;
        input.write_all(sample.as_bytes())?;
        input.rewind()?;
        let mut output = tempfile::tempfile()?;
        let mut argv = self.conversion_argv();
        argv.push("-stdin".to_owned());
        // No input path is needed when the converter receives only the sample descriptor.
        execute(
            &argv,
            "/dev/null",
            input.into(),
            output.try_clone()?,
            || false,
        )?;
        output.rewind()?;
        let mut rtf = String::new();
        output.read_to_string(&mut rtf)?;
        if !rtf.starts_with("{\\rtf") {
            return Err(io::Error::other(
                "Text conversion did not produce an RTF preview.",
            ));
        }
        Ok(rtf)
    }

    fn conversion_argv(&self) -> Vec<String> {
        [
            UTILITY,
            "-convert",
            "rtf",
            "-format",
            "txt",
            "-inputencoding",
            "UTF-8",
            "-font",
            "Helvetica",
            "-fontsize",
            &self.points.to_string(),
            "-strip",
            "-stdout",
        ]
        .into_iter()
        .map(str::to_owned)
        .collect()
    }

    /// Apply an explicitly approved preview. The caller must reauthorize both paths.
    pub fn apply(&self, cancelled: impl Fn() -> bool) -> io::Result<CopyConfirmation> {
        self.apply_with_utility(Path::new(UTILITY), cancelled)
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
        let source_name = Path::new(&self.source_name);
        let output_name = Path::new(&self.output_name);
        let from = self.source.open_parent(source_name)?;
        let to = self.destination.open_parent(output_name)?;
        require_local(&from)?;
        require_local(&to)?;
        require_missing(&to, output_name.as_os_str())?;
        require_writable(&to)?;
        let (input, observed) = open_source(&from, source_name.as_os_str())?;
        if observed != self.file {
            return Err(io::Error::other(
                "Source changed after preview. Review it again.",
            ));
        }
        let text = read_source(input, &observed)?;
        check_cancelled(&cancelled)?;

        let stage = Stage::create(&to, self.stage_name().into())?;
        let stage = ConversionStage {
            dir: stage,
            input: source_name.as_os_str(),
        };
        crate::recovery::private_directory_metadata(&File::from(stage.dir.directory.try_clone()?))
            .map_err(|error| {
                io::Error::new(
                    error.kind(),
                    "Cannot verify a private conversion staging folder.",
                )
            })?;
        let mut staged = create_file(&stage.dir.directory, stage.input)?;
        staged.write_all(text.as_bytes())?;
        let mut output = create_file(&stage.dir.directory, OsStr::new("data"))?;
        self.destination.open_parent(output_name)?;
        stage.recheck()?;
        execute(
            &argv,
            argv.last().unwrap(),
            Stdio::null(),
            output.try_clone()?,
            &cancelled,
        )?;
        stage.recheck()?;
        let mut header = [0; 5];
        output.rewind()?;
        if output.read_exact(&mut header).is_err() || &header != b"{\\rtf" {
            return Err(io::Error::other("Text conversion did not produce RTF."));
        }
        output.sync_all()?;
        let staged_state = FileState::from(fs::fstat(&output)?);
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
            .join(&self.source_name);
        path.to_str()
            .map(str::to_owned)
            .ok_or_else(|| io::Error::other("Expected a UTF-8 destination path."))
    }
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

fn path_name<'a>(path: &'a Path, extension: &str) -> io::Result<&'a str> {
    let name = path
        .file_name()
        .and_then(OsStr::to_str)
        .filter(|_| path.is_absolute())
        .ok_or_else(|| io::Error::other("Expected an absolute UTF-8 file path."))?;
    validate_name(name, extension)?;
    Ok(name)
}

fn validate_name(name: &str, extension: &str) -> io::Result<()> {
    if !name.contains(['/', '\0'])
        && Path::new(name)
            .extension()
            .and_then(OsStr::to_str)
            .is_some_and(|value| value.eq_ignore_ascii_case(extension))
    {
        Ok(())
    } else {
        Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("Expected a .{extension} filename."),
        ))
    }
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

fn open_source(parent: &OwnedFd, name: &OsStr) -> io::Result<(File, FileState)> {
    let input = File::from(fs::openat(
        parent,
        name,
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
        Mode::empty(),
    )?);
    let stat = fs::fstat(&input)?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
        || !(0..=MAX_INPUT as i64).contains(&stat.st_size)
    {
        return Err(io::Error::other(
            "Choose a regular UTF-8 text file of up to 2 MB.",
        ));
    }
    Ok((input, stat.into()))
}

fn read_source(mut input: File, expected: &FileState) -> io::Result<String> {
    let mut bytes = Vec::new();
    (&mut input).take(MAX_INPUT + 1).read_to_end(&mut bytes)?;
    if bytes.len() as i64 != expected.size || FileState::from(fs::fstat(&input)?) != *expected {
        return Err(io::Error::other(
            "Source changed while reading. Review it again.",
        ));
    }
    String::from_utf8(bytes)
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
    argv: &[String],
    allowed_input_path: &str,
    stdin: Stdio,
    output: File,
    cancelled: impl Fn() -> bool,
) -> io::Result<()> {
    check_cancelled(&cancelled)?;
    let mut command = Command::new(SANDBOX);
    command
        .args(["-D", &format!("INPUT={allowed_input_path}"), "-p", PROFILE])
        .args(argv)
        .env_clear()
        .env("LANG", "C")
        .current_dir("/")
        .stdin(stdin)
        .stdout(output)
        .stderr(Stdio::null());
    // Limit the only output channel before entering the sandbox.
    unsafe {
        command.pre_exec(|| {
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
                return Err(io::Error::other(format!(
                    "Confined text conversion failed ({status})."
                )))
            }
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(20)),
            Ok(None) => {
                break Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "Text conversion timed out.",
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
                "-D", &parameter, "-p", PROFILE, UTILITY, "-convert", "rtf", "-stdout", "--",
            ])
            .arg(&outside)
            .output()
            .unwrap();
        assert!(input.stdout.is_empty());
        assert!(String::from_utf8_lossy(&input.stderr).contains("Error reading"));

        let write = Command::new(SANDBOX)
            .args([
                "-D", &parameter, "-p", PROFILE, UTILITY, "-convert", "rtf", "-output",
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
        let profile = PROFILE.replace(UTILITY, "/usr/bin/nc");
        let network = Command::new(SANDBOX)
            .args([
                "-D",
                &parameter,
                "-p",
                &profile,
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
