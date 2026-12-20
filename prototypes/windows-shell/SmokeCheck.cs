using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;

namespace PairFinder.Windows;

internal static class SmokeCheck
{
    public static int Run(DesktopActions desktop)
    {
        Console.WriteLine(RuntimeInformation.OSDescription);
        var fixture = Directory.CreateTempSubdirectory("pairfinder-windows-");
        try
        {
            var left = fixture.CreateSubdirectory("left pane");
            var right = fixture.CreateSubdirectory("right pane");
            var nested = left.CreateSubdirectory("Samples");
            const string name = "caf\u00e9 notes [1].txt";
            string source = Path.Combine(nested.FullName, name);
            string destination = Path.Combine(right.FullName, name);
            File.WriteAllText(source, "first copy");

            Expect(desktop.List(left.FullName) is [{ Name: "Samples", Kind: "directory" }],
                "Left pane should list its subfolder.");
            Expect(desktop.List(nested.FullName) is [{ Name: name, Kind: "file" }],
                "The subfolder should list the Unicode filename.");
            Expect(desktop.List(right.FullName).Length == 0, "The right folder should start empty.");

            DesktopActions.CopyFile(source, right.FullName);
            Expect(desktop.List(right.FullName) is [{ Name: name, Kind: "file" }],
                "The right folder should list the copy without staging entries.");
            Expect(File.ReadAllText(destination) == "first copy", "The copy lost its contents.");

            File.WriteAllText(source, "second version");
            bool refused = false;
            try
            {
                DesktopActions.CopyFile(source, right.FullName);
            }
            catch (IOException)
            {
                refused = true;
            }
            Expect(refused, "A copy with an existing destination should fail.");
            Expect(File.ReadAllText(destination) == "first copy", "The destination was overwritten.");
            Expect(File.ReadAllText(source) == "second version", "The source was removed or changed.");
            Console.WriteLine("Folder listings, file copy, and collision handling passed.");

            using var identity = WindowsIdentity.GetCurrent();
            var sourceAcl = new FileSecurity();
            sourceAcl.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
            sourceAcl.AddAccessRule(new FileSystemAccessRule(identity.User!, FileSystemRights.FullControl,
                AccessControlType.Allow));
            new FileInfo(source).SetAccessControl(sourceAcl);

            string recoveryPath = Path.Combine(fixture.FullName, "Recovery");
            var recovery = new RecoveryStore(recoveryPath);
            recovery.Move(source);
            Expect(!Path.Exists(source), "Safe Delete should remove the original directory entry.");
            var reopened = new RecoveryStore(recoveryPath);
            var item = reopened.List().Single();
            Expect(Path.GetFileName(item.OriginalPath) == name, "Recovery should find the original file after reopening.");
            reopened.Restore(item.Id);
            Expect(File.ReadAllText(source) == "second version", "Restore should preserve the file contents.");
            Expect(reopened.List().Length == 0, "A restored file should leave the Recovery list.");

            string sameFile = Path.Combine(nested.FullName, "existing hard link.txt");
            if (!CreateHardLinkW(sameFile, source, 0))
                throw new Win32Exception(Marshal.GetLastPInvokeError());
            recovery.Move(source);
            item = reopened.List().Single();
            ExpectRefused(() => reopened.Restore(item.Id, sameFile), "Restore must refuse an existing hard link.");
            Expect(File.ReadAllText(sameFile) == "second version", "A refused restore changed the hard link.");
            Expect(reopened.List().Single().Id == item.Id, "An existing hard link should leave the item in Recovery.");
            File.WriteAllText(source, "new occupant");
            ExpectRefused(() => reopened.Restore(item.Id), "Restore must refuse an occupied original path.");
            Expect(File.ReadAllText(source) == "new occupant", "Restoration changed the existing file.");
            Expect(reopened.List().Single().Id == item.Id, "A conflict should leave the item available in Recovery.");

            string alternate = Path.Combine(nested.FullName, "restored notes.txt");
            CheckReparsePoint(fixture, nested, recovery, item);
            reopened.Restore(item.Id, alternate);
            Expect(File.ReadAllText(alternate) == "second version", "Restore As should recover the original contents.");
            Expect(reopened.List().Length == 0, "Restore As should clear the recovered item.");

            sourceAcl.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.WorldSid, null),
                FileSystemRights.Read, AccessControlType.Allow));
            new FileInfo(alternate).SetAccessControl(sourceAcl);
            ExpectRefused(() => recovery.Move(alternate), "Safe Delete should refuse a file readable by other accounts.");
            Expect(File.ReadAllText(alternate) == "second version", "A rejected Safe Delete changed the source.");
            Expect(reopened.List().Length == 0, "A rejected Safe Delete should leave no item in Recovery.");
            Console.WriteLine("Safe Delete, durable records, privacy, and conflict-aware restoration passed.");
            return 0;
        }
        finally
        {
            fixture.Delete(recursive: true);
        }
    }

    private static void CheckReparsePoint(DirectoryInfo fixture, DirectoryInfo nested, RecoveryStore recovery,
        RecoveryItem item)
    {
        string link = Path.Combine(fixture.FullName, "linked folder");
        try
        {
            Directory.CreateSymbolicLink(link, nested.FullName);
        }
        catch (IOException error) when ((error.HResult & 0xFFFF) == 1314)
        {
            Console.WriteLine("Reparse-point check skipped. Creating a symbolic link requires Windows privilege.");
            return;
        }
        try
        {
            string throughLink = Path.Combine(link, "through link.txt");
            ExpectRefused(() => recovery.Restore(item.Id, throughLink), "Recovery should reject a linked parent.");
            Expect(!Path.Exists(Path.Combine(nested.FullName, "through link.txt")),
                "Restore followed a linked parent.");
            Expect(recovery.List().Single().Id == item.Id, "A rejected linked path should keep the item in Recovery.");
        }
        finally
        {
            Directory.Delete(link);
        }
    }

    private static void ExpectRefused(Action action, string message)
    {
        try
        {
            action();
        }
        catch (IOException)
        {
            return;
        }
        throw new InvalidOperationException(message);
    }

    private static void Expect(bool passed, string message)
    {
        if (!passed)
            throw new InvalidOperationException(message);
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateHardLinkW(string link, string existingFile, nint security);
}
