use pairfinder_core::mcp::SpringCleaningMove;
use std::{
    io,
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

const SCRIPT: &str = r#"
on run argv
    set decision to display dialog (item 1 of argv) with title "PairFinder Spring Cleaning" ¬
        buttons {"Decline", "Approve Move"} default button "Decline" cancel button "Decline" ¬
        with icon caution giving up after 120
    if gave up of decision or button returned of decision is not "Approve Move" then error number -128
end run
"#;

pub fn decide(review: &SpringCleaningMove<'_>, cancelled: &dyn Fn() -> bool) -> io::Result<bool> {
    let mut prompt = format!(
        "The connected MCP client asks to move one draft.\n\nFolder: {:?}\nFrom: {:?}\nTo: {:?}",
        review.root,
        review.source.join("/"),
        review.destination.join("/"),
    );
    for path in review.creates {
        prompt.push_str(&format!("\nCreate folder: {:?}", path.join("/")));
    }
    if prompt.chars().count() > 900 {
        return Err(io::Error::other(
            "The full proposal is too long to show for local approval.",
        ));
    }
    if cancelled() {
        return Ok(false);
    }
    let mut dialog = DialogChild(
        Command::new("/usr/bin/osascript")
            .args(["-e", SCRIPT, &prompt])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?,
    );
    let deadline = Instant::now() + Duration::from_secs(125);
    while !cancelled() && Instant::now() < deadline {
        if let Some(status) = dialog.0.try_wait()? {
            return Ok(status.success());
        }
        thread::sleep(Duration::from_millis(50));
    }
    Ok(false)
}

struct DialogChild(Child);

impl Drop for DialogChild {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
