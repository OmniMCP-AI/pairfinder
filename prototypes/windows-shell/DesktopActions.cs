using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace PairFinder.Windows;

internal sealed record ListedEntry(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("kind")] string Kind)
{
    public override string ToString() => Kind switch
    {
        "directory" => Name + "\\",
        "file" => Name,
        _ => $"{Name} ({Kind})"
    };
}

internal sealed class DesktopActions(string listingProgram)
{
    public ListedEntry[] List(string folder)
    {
        var request = new ProcessStartInfo(listingProgram)
        {
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8
        };
        request.ArgumentList.Add("--json");
        request.ArgumentList.Add(folder);
        using var worker = Process.Start(request) ?? throw new IOException("Could not start pairfinder-list.");
        var output = worker.StandardOutput.ReadToEndAsync();
        var errors = worker.StandardError.ReadToEndAsync();
        if (!worker.WaitForExit(10_000))
        {
            try
            {
                worker.Kill();
            }
            catch (InvalidOperationException) when (worker.HasExited)
            {
            }
            worker.WaitForExit();
            throw new IOException("The folder listing timed out.");
        }
        if (worker.ExitCode != 0)
            throw new IOException(errors.GetAwaiter().GetResult().Trim());
        return JsonSerializer.Deserialize<ListedEntry[]>(output.GetAwaiter().GetResult())
            ?? throw new IOException("Invalid folder listing.");
    }

    private static string LocalPath(string path)
    {
        if (!Path.IsPathFullyQualified(path) || path.Length < 3 || path[1] != ':' ||
            path.AsSpan(2).Contains(':'))
            throw new IOException("Use an absolute path on a local drive.");

        string fullPath = Path.GetFullPath(path);
        if (new DriveInfo(Path.GetPathRoot(fullPath)!).DriveType is not
            (DriveType.Fixed or DriveType.Removable))
            throw new IOException("Use a fixed or removable local drive.");

        return fullPath;
    }

    public static string LocalFolder(string path)
    {
        string folder = LocalPath(path);
        var ancestors = new Stack<DirectoryInfo>();
        for (DirectoryInfo? directory = new(folder); directory is not null; directory = directory.Parent)
            ancestors.Push(directory);
        foreach (var directory in ancestors)
        {
            var attributes = File.GetAttributes(directory.FullName);
            if ((attributes & FileAttributes.ReparsePoint) != 0)
                throw new IOException("Use a folder with no junctions or symbolic links in its path.");
            if ((attributes & FileAttributes.Directory) == 0)
                throw new IOException("Use a folder path.");
        }
        return folder;
    }

    public static void Open(string path)
    {
        using var result = Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
    }

    public static void Reveal(string path)
    {
        nint item = ILCreateFromPathW(path);
        if (item == 0)
            throw new IOException("Explorer could not find the selected item.");
        try
        {
            Marshal.ThrowExceptionForHR(SHOpenFolderAndSelectItems(item, 0, 0, 0));
        }
        finally
        {
            ILFree(item);
        }
    }

    public static string RequireRegularFile(string path)
    {
        string source = LocalPath(path);
        LocalFolder(Path.GetDirectoryName(source) ?? throw new IOException("Select a regular file."));
        var attributes = File.GetAttributes(source);
        if ((attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint |
            FileAttributes.Device | FileAttributes.Offline)) != 0)
            throw new IOException("Transfers accept one regular local file.");
        return source;
    }

    public static void CopyFile(string source, string folder)
    {
        source = RequireRegularFile(source);
        folder = LocalFolder(folder);

        string destination = Path.Combine(folder, Path.GetFileName(source));
        if (Path.Exists(destination))
            throw new IOException("An item with the same name already exists in that folder.");

        // Publish only after copying completes. File.Move still refuses a concurrent collision.
        string stagingFolder = Path.Combine(folder, $".pairfinder-{Guid.NewGuid():N}");
        Directory.CreateDirectory(stagingFolder);
        string stagedFile = Path.Combine(stagingFolder, "copy");
        try
        {
            File.Copy(source, stagedFile, overwrite: false);
            File.Move(stagedFile, destination, overwrite: false);
        }
        finally
        {
            if (File.Exists(stagedFile))
            {
                var attributes = File.GetAttributes(stagedFile);
                File.SetAttributes(stagedFile, attributes & ~FileAttributes.ReadOnly);
                File.Delete(stagedFile);
            }
            Directory.Delete(stagingFolder);
        }
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern nint ILCreateFromPathW(string path);

    [DllImport("shell32.dll", ExactSpelling = true)]
    private static extern void ILFree(nint item);

    [DllImport("shell32.dll", ExactSpelling = true)]
    private static extern int SHOpenFolderAndSelectItems(nint folder, uint count, nint items, uint flags);
}
