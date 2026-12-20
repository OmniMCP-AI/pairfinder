using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;

namespace PairFinder.Windows;

internal sealed record RecoveryItem(Guid Id, string? OriginalPath, string? Error = null)
{
    public override string ToString() => OriginalPath ?? $"Unavailable recovery record {Id:N}. {Error}";
}

internal sealed class RecoveryStore(string root)
{
    private static readonly UTF8Encoding PathEncoding = new(false, true);

    public static RecoveryStore ForCurrentUser() =>
        new(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "PairFinder.Recovery"));

    public void Move(string source)
    {
        using var paths = new RecoveryPaths();
        string recovery = OpenRoot(paths);
        string item = OutsideRecovery(source, recovery, paths);
        using var file = RecoveryPaths.OpenRegularFile(item, moving: true);
        RequirePrivate(new FileInfo(item).GetAccessControl(AccessControlSections.Owner | AccessControlSections.Access));

        Guid id = Guid.NewGuid();
        using (var journal = new FileStream(Journal(recovery, id), FileMode.CreateNew, FileAccess.Write, FileShare.None))
        {
            journal.Write(PathEncoding.GetBytes(item));
            journal.Flush(flushToDisk: true);
        }
        RecoveryPaths.Rename(file, Payload(recovery, id));
    }

    public RecoveryItem[] List()
    {
        using var paths = new RecoveryPaths();
        string recovery = OpenRoot(paths);
        var items = new List<RecoveryItem>();
        // A payload is present only after a move or before a restore. A left-over
        // journal from interruption or a completed restore cannot show a phantom item.
        foreach (string file in Directory.EnumerateFiles(recovery, "*.data"))
        {
            if (!Guid.TryParseExact(Path.GetFileNameWithoutExtension(file), "N", out Guid id))
                continue;
            try
            {
                using var payload = RecoveryPaths.OpenRegularFile(file);
                items.Add(new RecoveryItem(id, ReadOriginalPath(recovery, id)));
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
            {
                items.Add(new RecoveryItem(id, null, error.Message));
            }
        }
        return items.OrderBy(item => item.OriginalPath, StringComparer.OrdinalIgnoreCase).ToArray();
    }

    public void Restore(Guid id, string? destination = null)
    {
        using var paths = new RecoveryPaths();
        string recovery = OpenRoot(paths);
        string original = ReadOriginalPath(recovery, id);
        string target = OutsideRecovery(destination ?? original, recovery, paths);
        string payload = Payload(recovery, id);
        using var file = RecoveryPaths.OpenRegularFile(payload, moving: true);
        RecoveryPaths.Rename(file, target);
        try
        {
            File.Delete(Journal(recovery, id));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            // The file is already restored. An orphan journal is inert and
            // will not show up in the Recovery list.
        }
    }

    private string OpenRoot(RecoveryPaths paths)
    {
        string fullPath = DesktopActions.LocalPath(root);
        if (!string.Equals(new DriveInfo(Path.GetPathRoot(fullPath)!).DriveFormat, "NTFS", StringComparison.Ordinal))
            throw new IOException("PairFinder Recovery requires a local NTFS drive.");

        string parent = paths.OpenDirectory(Path.GetDirectoryName(fullPath)
            ?? throw new IOException("Use a dedicated Recovery folder."));
        string folder = Path.Combine(parent, Path.GetFileName(fullPath));
        if (!Directory.Exists(folder))
        {
            using var identity = WindowsIdentity.GetCurrent();
            var security = new DirectorySecurity();
            security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
            security.AddAccessRule(new FileSystemAccessRule(identity.User!, FileSystemRights.FullControl,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
                PropagationFlags.None, AccessControlType.Allow));
            new DirectoryInfo(folder).Create(security);
        }
        folder = paths.OpenDirectory(folder);
        var acl = new DirectoryInfo(folder).GetAccessControl(AccessControlSections.Owner | AccessControlSections.Access);
        if (!acl.AreAccessRulesProtected)
            throw new IOException("The PairFinder Recovery folder must have private permissions with inheritance disabled.");
        RequirePrivate(acl);
        return folder;
    }

    private static string OutsideRecovery(string path, string recovery, RecoveryPaths paths)
    {
        string fullPath = DesktopActions.LocalPath(path);
        string name = Path.GetFileName(fullPath);
        if (name.Length == 0 || name.EndsWith('.') || name.EndsWith(' '))
            throw new IOException("Use a regular file name in an existing folder.");

        if (!string.Equals(Path.GetPathRoot(fullPath), Path.GetPathRoot(recovery), StringComparison.OrdinalIgnoreCase))
            throw new IOException("Use a file on the same local drive as PairFinder Recovery.");
        string parent = paths.OpenDirectory(Path.GetDirectoryName(fullPath)!);
        if (parent.Equals(recovery, StringComparison.OrdinalIgnoreCase) ||
            parent.StartsWith(recovery + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
            throw new IOException("Choose a location outside PairFinder Recovery.");
        return Path.Combine(parent, name);
    }

    private static string ReadOriginalPath(string recovery, Guid id)
    {
        using var handle = RecoveryPaths.OpenRegularFile(Journal(recovery, id));
        using var journal = new FileStream(handle, FileAccess.Read);
        using var reader = new StreamReader(journal, PathEncoding, detectEncodingFromByteOrderMarks: false);
        string path = reader.ReadToEnd();
        if (!Path.IsPathFullyQualified(path))
            throw new IOException("The recovery record has no original path.");
        return path;
    }

    // NTFS retains the file ACL on a same-volume rename. The folder ACL alone
    // cannot protect a file whose existing ACL grants access to other accounts.
    private static void RequirePrivate(FileSystemSecurity security)
    {
        using var identity = WindowsIdentity.GetCurrent();
        var user = identity.User ?? throw new IOException("Windows could not identify the current account.");
        var descriptor = new RawSecurityDescriptor(security.GetSecurityDescriptorBinaryForm(), 0);
        if (descriptor.DiscretionaryAcl is not { } acl || descriptor.Owner is not { } owner || !Trusted(owner))
            throw new IOException("Recovery requires a private file and folder.");
        foreach (GenericAce ace in acl)
        {
            if (ace is not CommonAce { IsCallback: false } rule ||
                (rule.AceQualifier == AceQualifier.AccessAllowed && !Trusted(rule.SecurityIdentifier)))
                throw new IOException("Recovery requires a private file and folder. Files shared with other accounts stay in place.");
        }

        bool Trusted(SecurityIdentifier sid) =>
            sid.Equals(user) || sid.IsWellKnown(WellKnownSidType.LocalSystemSid) ||
            sid.IsWellKnown(WellKnownSidType.BuiltinAdministratorsSid);
    }

    private static string Journal(string root, Guid id) => Path.Combine(root, $"{id:N}.path");
    private static string Payload(string root, Guid id) => Path.Combine(root, $"{id:N}.data");
}
