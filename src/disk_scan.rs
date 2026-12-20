use rustix::fs::Stat;
use std::io;
use std::path::Path;

pub(crate) struct ScanScope<'a> {
    pub cancelled: &'a dyn Fn() -> bool,
    // Called with a path relative to the pinned scan root and the opened directory's stat.
    pub directory_check: Option<&'a DirectoryCheck<'a>>,
    pub max_entries: usize,
    pub max_depth: usize,
}

type DirectoryCheck<'a> = dyn Fn(&Path, &Stat) -> io::Result<()> + 'a;

impl ScanScope<'_> {
    pub fn check_directory(&self, path: &Path, stat: &Stat) -> io::Result<()> {
        match self.directory_check {
            Some(check) => check(path, stat),
            None => Ok(()),
        }
    }
}
