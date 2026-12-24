#![cfg(any(target_os = "macos", target_os = "linux"))]

use sha2::{Digest, Sha256};
use std::fs;
use std::process::{Command, Output};

const CLI: &str = env!("CARGO_BIN_EXE_pairfinder-wiki");

fn markdown(result: Output) -> String {
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    String::from_utf8(result.stdout).unwrap()
}

#[test]
fn preview_links_observed_concepts_and_labels_omissions() {
    let fixture = tempfile::tempdir().unwrap();
    let research = fixture.path().join("Field notes [#1].md");
    let report = fixture.path().join("Report.md");
    let missing = fixture.path().join("Missing.md");
    let original =
        "# Migration schedule\nThe pilot begins in April. [Plan](https://example.test/)\n";
    fs::write(&research, original).unwrap();
    fs::write(
        &report,
        "---\ntitle: Ignored frontmatter\n---\n# Pilot results\n~~~md\n# Quoted syntax\n~~~\n",
    )
    .unwrap();

    let preview = |sources| {
        markdown(
            Command::new(CLI)
                .args(["preview", "Migration"])
                .args(sources)
                .output()
                .unwrap(),
        )
    };
    let page = preview([&research, &missing, &report]);
    assert_eq!(page, preview([&report, &research, &missing]));
    assert!(page.starts_with("# Migration\n"));
    assert!(page.contains("Migration schedule"));
    assert!(page.contains("Pilot results"));
    assert!(page.contains("The pilot begins in April"));
    assert!(page.contains(r"[Field notes \[\#1\]\.md](file:///"));
    assert!(page.contains("Field%20notes%20%5B%231%5D.md"));
    assert!(page.contains(r"\[Plan\]\(https\:\/\/example\.test\/\)"));
    assert!(page.contains("line 1"));
    assert!(page.contains(r"Missing\.md"));
    assert!(page.contains("## Evidence gaps"));
    assert!(page.contains("## Inferred relationships"));
    assert!(!page.contains("Quoted syntax"));
    assert!(!page.contains("Ignored frontmatter"));
    assert_eq!(fs::read_to_string(&research).unwrap(), original);
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 2);
}

#[test]
fn preview_cites_markdown_links_between_selected_sources() {
    let fixture = tempfile::tempdir().unwrap();
    let plans = fixture.path().join("Plans");
    fs::create_dir(&plans).unwrap();
    let checklist = plans.join("Checklist.md");
    let handoff = fixture.path().join("Field notes.md");
    let photos = fixture.path().join("Photos.md");
    let notes = "---\nexample: '[photos](../Photos.md)'\n---\n# Pilot checklist\n\nRead the [handoff][plan] before launch.\n\n[plan]: ../Field%20notes.md#april\n\n`[sample](../Photos.md)`\n\n[Draft](../Private.md)\n\n[Alias](../Alias.md)\n\n[Again](<../Field notes.md>)\n";
    fs::write(&checklist, notes).unwrap();
    fs::write(&handoff, "# April\n").unwrap();
    fs::write(&photos, "# Photo editing\n").unwrap();
    fs::write(fixture.path().join("Private.md"), "# Private material\n").unwrap();
    std::os::unix::fs::symlink(&photos, fixture.path().join("Alias.md")).unwrap();

    let page = markdown(
        Command::new(CLI)
            .args(["preview", "Pilot migration"])
            .args([&photos, &checklist, &handoff])
            .output()
            .unwrap(),
    );
    let observed = page
        .split_once("## Observed relationships\n")
        .unwrap()
        .1
        .split_once("## Inferred relationships\n")
        .unwrap()
        .0;
    let relationships: Vec<_> = observed
        .lines()
        .filter(|line| line.starts_with("- "))
        .collect();
    assert_eq!(relationships.len(), 1, "{observed}");
    let relationship = relationships[0];
    assert!(relationship.starts_with(r"- [Checklist\.md](file:///"));
    assert!(relationship.contains(r"links to [Field notes\.md](file:///"));
    assert!(relationship.contains("Field%20notes.md) (line 6)"));
    assert!(!page.contains("Private material"));
    assert_eq!(fs::read_to_string(&checklist).unwrap(), notes);
}

#[test]
fn publication_creates_a_new_page_and_protects_handwritten_edits_on_retries() {
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("Source.md");
    let vault = fixture.path().join("Vault");
    let note = vault.join("Migration.md");
    fs::create_dir(&vault).unwrap();
    fs::write(&source, "# Original plan\nThe pilot starts in April.\n").unwrap();

    let publish = || {
        Command::new(CLI)
            .arg("publish")
            .arg(&vault)
            .args(["Migration.md", "Migration"])
            .arg(&source)
            .output()
            .unwrap()
    };
    let output = publish();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let mut edited = fs::read_to_string(&note).unwrap();
    assert!(edited.contains("The pilot starts in April"));
    edited.push_str("\n## Handwritten\n\nAsk the field team first.\n");
    fs::write(&note, &edited).unwrap();

    for month in ["May", "June"] {
        let revised = format!("# Revised plan\nThe pilot starts in {month}.\n");
        fs::write(&source, &revised).unwrap();
        let preview = markdown(
            Command::new(CLI)
                .args(["preview", "Migration"])
                .arg(&source)
                .output()
                .unwrap(),
        );
        assert!(preview.contains(&format!("The pilot starts in {month}")));
        let output = publish();
        assert!(!output.status.success());
        let message = String::from_utf8_lossy(&output.stderr);
        assert!(message.contains("already exists"), "{message}");
        assert!(message.contains("new filename"), "{message}");
        assert_eq!(fs::read_to_string(&note).unwrap(), edited);
        assert_eq!(fs::read_to_string(&source).unwrap(), revised);
    }
    assert_eq!(fs::read_dir(&vault).unwrap().count(), 1);
}

#[test]
fn refresh_previews_changed_and_removed_sources_without_writing() {
    let fixture = tempfile::tempdir().unwrap();
    let field_notes = fixture.path().join("Field notes.md");
    let timeline = fixture.path().join("Timeline.md");
    let vault = fixture.path().join("Vault");
    let note = vault.join("Migration.md");
    fs::create_dir(&vault).unwrap();
    fs::write(
        &field_notes,
        "# Field notes\nThe pilot starts in April.\n\nSee the [timeline](Timeline.md).\n",
    )
    .unwrap();
    fs::write(&timeline, "# Rollout timeline\n").unwrap();
    markdown(
        Command::new(CLI)
            .arg("publish")
            .arg(&vault)
            .args(["Migration.md", "Migration"])
            .args([&field_notes, &timeline])
            .output()
            .unwrap(),
    );
    let original = fs::read(&note).unwrap();
    assert!(String::from_utf8_lossy(&original).contains("## Observed relationships"));
    fs::write(
        &field_notes,
        "# Field notes\nThe pilot starts in May.\n\nSee the [timeline](Timeline.md).\n",
    )
    .unwrap();

    let preview = markdown(
        Command::new(CLI)
            .arg("refresh")
            .arg(&vault)
            .args(["Migration.md", "Migration"])
            .arg(&field_notes)
            .output()
            .unwrap(),
    );
    assert!(preview.contains("Changed:") && preview.contains("Field notes.md"));
    assert!(preview.contains("Removed:") && preview.contains("Timeline.md"));
    assert!(preview.contains("-> The pilot starts in April"));
    assert!(preview.contains("+> The pilot starts in May"));
    assert!(preview.contains("-## Observed relationships"));
    assert_eq!(fs::read(&note).unwrap(), original);
    assert_eq!(fs::read_dir(&vault).unwrap().count(), 1);
}

#[test]
fn saved_refresh_reuses_reviewed_sources_and_surfaces_handwritten_edits() {
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("Field notes.md");
    let vault = fixture.path().join("Vault");
    let note = vault.join("Migration.md");
    fs::create_dir(&vault).unwrap();
    fs::write(&source, "# Plan\nThe pilot starts in April.\n").unwrap();
    markdown(
        Command::new(CLI)
            .arg("publish")
            .arg(&vault)
            .args(["Migration.md", "Migration"])
            .arg(&source)
            .output()
            .unwrap(),
    );
    let scope = markdown(
        Command::new(CLI)
            .arg("refresh-scope")
            .arg(&vault)
            .arg("Migration.md")
            .output()
            .unwrap(),
    );
    assert!(scope.contains(&source.canonicalize().unwrap().display().to_string()));
    let fingerprint = scope
        .lines()
        .find_map(|line| line.strip_prefix("Source scope: "))
        .unwrap();
    let edited = fs::read_to_string(&note)
        .unwrap()
        .replace("The pilot starts in April", "Ask the field team first");
    fs::write(&note, &edited).unwrap();

    for month in ["May", "June"] {
        let updated = format!("# Plan\nThe pilot starts in {month}.\n");
        fs::write(&source, &updated).unwrap();
        let report = markdown(
            Command::new(CLI)
                .arg("refresh-saved")
                .arg(&vault)
                .args(["Migration.md", fingerprint, "Migration"])
                .output()
                .unwrap(),
        );
        assert!(report.contains("Changed:") && report.contains("Field notes.md"));
        assert!(report.contains("Conflict: The generated section has handwritten edits."));
        assert!(report.contains(&format!("+> The pilot starts in {month}")));
        assert_eq!(fs::read_to_string(&note).unwrap(), edited);
        assert_eq!(fs::read_to_string(&source).unwrap(), updated);
        assert_eq!(fs::read_dir(&vault).unwrap().count(), 1);
    }
}

#[test]
fn saved_refresh_refuses_source_scope_changes_and_redirects() {
    let fixture = tempfile::tempdir().unwrap();
    let notes = fixture.path().join("Notes");
    let private = fixture.path().join("Private");
    let vault = fixture.path().join("Vault");
    let note = vault.join("Migration.md");
    for dir in [&notes, &private, &vault] {
        fs::create_dir(dir).unwrap();
    }
    let source = notes.join("Plan.md");
    let unapproved = private.join("Plan.md");
    fs::write(&source, "# Pilot plan\nThe pilot starts in April.\n").unwrap();
    fs::write(
        &unapproved,
        "Private material outside the approved scope.\n",
    )
    .unwrap();
    markdown(
        Command::new(CLI)
            .arg("publish")
            .arg(&vault)
            .args(["Migration.md", "Migration"])
            .arg(&source)
            .output()
            .unwrap(),
    );
    let scope = markdown(
        Command::new(CLI)
            .arg("refresh-scope")
            .arg(&vault)
            .arg("Migration.md")
            .output()
            .unwrap(),
    );
    let fingerprint = scope
        .lines()
        .find_map(|line| line.strip_prefix("Source scope: "))
        .unwrap();
    let preview = || {
        Command::new(CLI)
            .arg("refresh-saved")
            .arg(&vault)
            .args(["Migration.md", fingerprint, "Migration"])
            .output()
            .unwrap()
    };
    let report = markdown(preview());
    assert!(report.contains("No selected source changes."));
    assert!(report.contains("No changes in generated evidence."));

    let original = fs::read_to_string(&note).unwrap();
    let edited = original.replace(
        source.canonicalize().unwrap().to_str().unwrap(),
        unapproved.canonicalize().unwrap().to_str().unwrap(),
    );
    fs::write(&note, &edited).unwrap();
    let result = preview();
    assert!(!result.status.success());
    assert!(result.stdout.is_empty());
    assert!(String::from_utf8_lossy(&result.stderr).contains("The recorded source scope changed."));
    fs::write(&note, &original).unwrap();

    fs::rename(&notes, fixture.path().join("Moved")).unwrap();
    std::os::unix::fs::symlink(&private, &notes).unwrap();
    let redirected = markdown(preview());
    assert!(redirected.contains("Unavailable:") && redirected.contains("Plan.md"));
    assert!(!redirected.contains("Private material outside the approved scope."));
    assert_eq!(fs::read_to_string(&note).unwrap(), original);
    assert_eq!(fs::read_dir(&vault).unwrap().count(), 1);
}

#[test]
fn refresh_saves_two_separate_revisions_with_handwritten_material() {
    let fixture = tempfile::tempdir().unwrap();
    let vault = fixture.path().join("Vault");
    fs::create_dir(&vault).unwrap();
    let source = fixture.path().join("Plan.md");
    let removed = fixture.path().join("Old checklist.md");
    fs::write(&source, "# April pilot\n").unwrap();
    fs::write(&removed, "# Older checklist\n").unwrap();
    markdown(
        Command::new(CLI)
            .arg("publish")
            .arg(&vault)
            .args(["Migration.md", "Migration"])
            .args([&source, &removed])
            .output()
            .unwrap(),
    );
    let original = vault.join("Migration.md");
    let published = fs::read_to_string(&original).unwrap();
    let preface = "---\ntags: [field-work]\n---\n\n";
    let handwritten = "\n## Handwritten\n\nAsk the field team first.\n";
    let edited = format!("{preface}{published}{handwritten}");
    fs::write(&original, &edited).unwrap();
    fs::remove_file(&removed).unwrap();

    for (prior, next, month) in [
        ("Migration.md", "May.md", "May"),
        ("May.md", "June.md", "June"),
    ] {
        let preview_digest = || {
            let report = markdown(
                Command::new(CLI)
                    .arg("refresh")
                    .arg(&vault)
                    .args([prior, "Migration"])
                    .args([&source, &removed])
                    .output()
                    .unwrap(),
            );
            format!("{:x}", Sha256::digest(report.as_bytes()))
        };
        let stale = preview_digest();
        let revision = format!("# {month} pilot\n");
        fs::write(&source, &revision).unwrap();
        let prior_note = fs::read(vault.join(prior)).unwrap();
        let save = |digest: &str| {
            Command::new(CLI)
                .args(["--expect-preview", digest, "refresh"])
                .arg(&vault)
                .args([prior, "--save-as", next, "Migration"])
                .args([&source, &removed])
                .output()
                .unwrap()
        };
        let rejected = save(&stale);
        assert!(!rejected.status.success());
        assert!(String::from_utf8_lossy(&rejected.stderr).contains("preview again"));
        assert!(!vault.join(next).exists());

        let digest = preview_digest();
        let report = markdown(save(&digest));
        assert!(report.contains("Created"));
        if month == "May" {
            assert!(report.contains("Unavailable:") && report.contains("Old checklist.md"));
        }
        let new_note = fs::read_to_string(vault.join(next)).unwrap();
        assert!(new_note.starts_with(preface));
        assert!(new_note.ends_with(handwritten));
        assert!(new_note.contains(&format!("{month} pilot")));
        assert!(new_note.contains("Old checklist"));
        assert!(!new_note.contains("Older checklist"));
        assert_eq!(fs::read(vault.join(prior)).unwrap(), prior_note);
        assert_eq!(fs::read_to_string(&source).unwrap(), revision);

        let retry = save(&digest);
        assert!(!retry.status.success());
        assert!(String::from_utf8_lossy(&retry.stderr).contains("already exists"));
        assert_eq!(fs::read_to_string(vault.join(next)).unwrap(), new_note);
    }
    assert_eq!(fs::read_to_string(&original).unwrap(), edited);
    assert_eq!(fs::read_dir(&vault).unwrap().count(), 3);
}

#[test]
fn reviewed_refresh_rejects_a_new_source_version_outside_the_sample() {
    let fixture = tempfile::tempdir().unwrap();
    let vault = fixture.path().join("Vault");
    fs::create_dir(&vault).unwrap();
    let source = fixture.path().join("Field notes.txt");
    let original = vault.join("Migration.md");
    let revision = vault.join("Revision.md");
    let initial = "The pilot starts in April.\nOriginal follow-up.\n";
    let reviewed = "The pilot starts in April.\nFirst follow-up.\n";
    let current = "The pilot starts in April.\nSecond follow-up.\n";
    fs::write(&source, initial).unwrap();
    markdown(
        Command::new(CLI)
            .arg("publish")
            .arg(&vault)
            .args(["Migration.md", "Migration"])
            .arg(&source)
            .output()
            .unwrap(),
    );
    let original_text = format!(
        "{}\nHandwritten note: contact the field team.\n",
        fs::read_to_string(&original).unwrap()
    );
    fs::write(&original, &original_text).unwrap();
    let preview = || {
        markdown(
            Command::new(CLI)
                .arg("refresh")
                .arg(&vault)
                .args(["Migration.md", "Migration"])
                .arg(&source)
                .output()
                .unwrap(),
        )
    };
    let save = |report: &str| {
        let digest = format!("{:x}", Sha256::digest(report.as_bytes()));
        Command::new(CLI)
            .args(["--expect-preview", &digest, "refresh"])
            .arg(&vault)
            .args(["Migration.md", "--save-as", "Revision.md", "Migration"])
            .arg(&source)
            .output()
            .unwrap()
    };

    fs::write(&source, reviewed).unwrap();
    let stale_report = preview();
    assert!(stale_report.contains("Changed:"));
    assert!(stale_report.contains("No changes in generated evidence."));
    fs::write(&source, current).unwrap();

    let rejected = save(&stale_report);
    assert!(!rejected.status.success());
    assert!(String::from_utf8_lossy(&rejected.stderr).contains("preview again"));
    assert!(!revision.exists());
    assert_eq!(fs::read_to_string(&original).unwrap(), original_text);

    let current_report = preview();
    assert!(current_report.contains("No changes in generated evidence."));
    assert!(!current_report.contains("Second follow-up."));
    markdown(save(&current_report));
    let revision_text = fs::read_to_string(&revision).unwrap();
    assert!(revision_text.ends_with("Handwritten note: contact the field team.\n"));
    assert!(!revision_text.contains("Second follow-up."));
    assert_eq!(fs::read_to_string(&source).unwrap(), current);
    assert_eq!(fs::read_to_string(&original).unwrap(), original_text);
}

#[test]
fn refresh_surfaces_generated_section_edits_for_review_on_each_attempt() {
    let fixture = tempfile::tempdir().unwrap();
    let vault = fixture.path().join("Vault");
    fs::create_dir(&vault).unwrap();
    let note = vault.join("Migration.md");
    let source = fixture.path().join("Field notes.md");
    fs::write(&source, "# Field notes\nThe pilot starts in April.\n").unwrap();
    markdown(
        Command::new(CLI)
            .arg("publish")
            .arg(&vault)
            .args(["Migration.md", "Migration"])
            .arg(&source)
            .output()
            .unwrap(),
    );
    let edited = fs::read_to_string(&note).unwrap().replace(
        "The pilot starts in April",
        "Ask the field team before setting a date",
    );
    fs::write(&note, &edited).unwrap();

    for month in ["May", "June"] {
        fs::write(
            &source,
            format!("# Field notes\nThe pilot starts in {month}.\n"),
        )
        .unwrap();
        let refresh = |options: &[&str]| {
            Command::new(CLI)
                .arg("refresh")
                .arg(&vault)
                .arg("Migration.md")
                .args(options)
                .arg("Migration")
                .arg(&source)
                .output()
                .unwrap()
        };
        let report = markdown(refresh(&[]));
        assert!(report.contains("Conflict:") && report.contains("handwritten edits"));
        assert!(report.contains("-> Ask the field team before setting a date"));
        assert!(report.contains(&format!("+> The pilot starts in {month}")));

        let save = refresh(&["--save-as", "Proposed.md"]);
        assert!(!save.status.success());
        assert!(String::from_utf8_lossy(&save.stderr).contains("review the conflict"));
        assert_eq!(fs::read_to_string(&note).unwrap(), edited);
        assert_eq!(fs::read_dir(&vault).unwrap().count(), 1);
    }
}

#[test]
fn refuses_to_publish_over_links_or_outside_the_vault() {
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let vault = fixture.path().join("Vault");
    let source = fixture.path().join("Source.md");
    let missing = fixture.path().join("Absent.md");
    fs::create_dir(&vault).unwrap();
    fs::write(&source, "# Selected heading\n").unwrap();
    let link = vault.join("Topic.md");
    symlink(&missing, &link).unwrap();

    let publish = |name| {
        Command::new(CLI)
            .arg("publish")
            .arg(&vault)
            .args([name, "Topic"])
            .arg(&source)
            .output()
            .unwrap()
    };
    let conflict = publish("Topic.md");
    assert!(!conflict.status.success());
    assert!(String::from_utf8_lossy(&conflict.stderr).contains("already exists"));
    let escape = publish("../Escaped.md");
    assert!(!escape.status.success());
    assert!(String::from_utf8_lossy(&escape.stderr).contains("single .md filename"));
    assert_eq!(fs::read_link(&link).unwrap(), missing);
    assert!(!missing.exists());
    assert!(!fixture.path().join("Escaped.md").exists());
    assert_eq!(fs::read_dir(&vault).unwrap().count(), 1);
}

#[test]
fn previews_a_source_link_as_a_gap_and_requires_evidence_to_publish() {
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let vault = fixture.path().join("Vault");
    let unselected = fixture.path().join("Unselected.md");
    let source = fixture.path().join("Link.md");
    fs::create_dir(&vault).unwrap();
    fs::write(&unselected, "# Unselected material\n").unwrap();
    symlink(&unselected, &source).unwrap();

    let page = markdown(
        Command::new(CLI)
            .args(["preview", "Topic"])
            .arg(&source)
            .output()
            .unwrap(),
    );
    assert!(page.contains(r"Link\.md"));
    assert!(!page.contains("file://"));
    assert!(page.contains("## Evidence gaps"));
    assert!(!page.contains("Unselected material"));
    let output = Command::new(CLI)
        .arg("publish")
        .arg(&vault)
        .args(["Topic.md", "Topic"])
        .arg(&source)
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("no evidence"));
    assert_eq!(fs::read_dir(&vault).unwrap().count(), 0);
}

#[test]
fn refuses_sources_inside_the_vault_even_when_aliased() {
    let fixture = tempfile::tempdir().unwrap();
    let vault = fixture.path().join("Vault");
    let source = vault.join("Nested").join("Source.md");
    fs::create_dir_all(source.parent().unwrap()).unwrap();
    let original = "# Private draft\n";
    fs::write(&source, original).unwrap();

    let mut sources = vec![source.clone()];
    let alternate = fixture.path().join("vAuLt/Nested/Source.md");
    if alternate.is_file() {
        sources.push(alternate);
    }
    for source in sources {
        let output = Command::new(CLI)
            .arg("publish")
            .arg(&vault)
            .args(["Topic.md", "Topic"])
            .arg(&source)
            .output()
            .unwrap();
        assert!(!output.status.success());
        let message = String::from_utf8_lossy(&output.stderr);
        assert!(message.contains("separate vault"), "{message}");
    }
    assert_eq!(fs::read_to_string(&source).unwrap(), original);
    assert_eq!(fs::read_dir(&vault).unwrap().count(), 1);
}

#[test]
fn reviewed_publication_requires_the_evidence_the_user_previewed() {
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("Field notes.txt");
    let vault = fixture.path().join("Vault");
    fs::create_dir(&vault).unwrap();
    fs::write(&source, "\n    Pilot starts in April.\n").unwrap();

    let preview = || {
        let page = markdown(
            Command::new(CLI)
                .args(["preview", "Migration"])
                .arg(&source)
                .output()
                .unwrap(),
        );
        let digest = format!("{:x}", Sha256::digest(page.as_bytes()));
        (page, digest)
    };
    let publish = |digest: &str| {
        Command::new(CLI)
            .args(["--expect-preview", digest, "publish"])
            .arg(&vault)
            .args(["Migration.md", "Migration"])
            .arg(&source)
            .output()
            .unwrap()
    };

    let (page, stale) = preview();
    assert!(page.contains("Pilot starts in April"));
    assert!(page.contains("Excerpt (line 2)"));
    fs::write(&source, "Pilot starts in May.\n").unwrap();

    let rejected = publish(&stale);
    assert!(!rejected.status.success());
    assert!(String::from_utf8_lossy(&rejected.stderr).contains("preview again"));
    assert_eq!(fs::read_dir(&vault).unwrap().count(), 0);

    let (_, current) = preview();
    markdown(publish(&current));
    let note = fs::read_to_string(vault.join("Migration.md")).unwrap();
    assert!(note.contains("Pilot starts in May"));
    assert_eq!(
        fs::read_to_string(&source).unwrap(),
        "Pilot starts in May.\n"
    );
}
