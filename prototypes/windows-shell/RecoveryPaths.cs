using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace PairFinder.Windows;

// Pin and inspect directories from the volume root down. The source file is
// also opened without following links, and the rename operates on that handle.
internal sealed class RecoveryPaths : IDisposable
{
    private const uint ReadData = 1;
    private const uint ReadAttributes = 0x80;
    private const uint DeleteAccess = 0x10000;
    private const uint OpenExisting = 3;
    private const uint OpenReparsePoint = 0x00200000;
    private const uint BackupSemantics = 0x02000000;
    private const int FileRenameInfo = 3;
    private const int FileAttributeTagInfo = 9;

    private readonly List<SafeFileHandle> directories = [];

    public string OpenDirectory(string path)
    {
        var ancestors = new Stack<DirectoryInfo>();
        for (DirectoryInfo? part = new(DesktopActions.LocalPath(path)); part is not null; part = part.Parent)
            ancestors.Push(part);

        foreach (var part in ancestors)
        {
            var directory = Open(part.FullName, ReadData | ReadAttributes, directory: true);
            directories.Add(directory);
        }

        var buffer = new StringBuilder(512);
        uint length = GetFinalPathNameByHandleW(directories[^1], buffer, (uint)buffer.Capacity, 0);
        if (length >= buffer.Capacity)
        {
            buffer.EnsureCapacity(checked((int)length + 1));
            length = GetFinalPathNameByHandleW(directories[^1], buffer, (uint)buffer.Capacity, 0);
        }
        if (length == 0 || length >= buffer.Capacity)
            throw PathError("Read the folder location", path);
        const string localPrefix = @"\\?\";
        string finalPath = buffer.ToString();
        if (!finalPath.StartsWith(localPrefix, StringComparison.Ordinal))
            throw new IOException("Recovery requires a local NTFS drive.");
        return Path.TrimEndingDirectorySeparator(DesktopActions.LocalPath(finalPath[localPrefix.Length..]));
    }

    public static SafeFileHandle OpenRegularFile(string path, bool moving = false) =>
        Open(path, ReadAttributes | (moving ? DeleteAccess : ReadData), directory: false);

    public static void Rename(SafeFileHandle source, string destination)
    {
        string extendedDestination = @"\\?\" + destination;
        // Windows can accept a rename onto an existing hard link to the same
        // file even when ReplaceIfExists is false.
        if (Path.Exists(extendedDestination))
            throw DestinationExists(destination);

        byte[] fileName = Encoding.Unicode.GetBytes(extendedDestination + "\0");
        int nameOffset = Marshal.OffsetOf<RenameInfo>(nameof(RenameInfo.FileName)).ToInt32();
        int size = nameOffset + fileName.Length;
        nint buffer = Marshal.AllocHGlobal(size);
        try
        {
            Marshal.WriteInt32(buffer, 0); // ReplaceIfExists = false
            Marshal.WriteIntPtr(buffer, Marshal.OffsetOf<RenameInfo>(nameof(RenameInfo.RootDirectory)).ToInt32(), 0);
            Marshal.WriteInt32(buffer, Marshal.OffsetOf<RenameInfo>(nameof(RenameInfo.FileNameLength)).ToInt32(),
                fileName.Length - sizeof(char));
            Marshal.Copy(fileName, 0, buffer + nameOffset, fileName.Length);
            if (!SetFileInformationByHandle(source, FileRenameInfo, buffer, (uint)size))
            {
                var error = new Win32Exception(Marshal.GetLastPInvokeError());
                if (error.NativeErrorCode is 80 or 183)
                    throw DestinationExists(destination);
                throw new IOException($"Could not move the file to {destination}. {error.Message}", error);
            }
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    public void Dispose()
    {
        foreach (var handle in directories)
            handle.Dispose();
    }

    private static SafeFileHandle Open(string path, uint access, bool directory)
    {
        // Pin parent directories against rename while still allowing the
        // kernel to open the destination parent with write access.
        FileShare sharing = directory ? FileShare.Read | FileShare.Write : FileShare.Read;
        var handle = CreateFileW(@"\\?\" + path, access, (uint)sharing,
            0, OpenExisting, OpenReparsePoint | BackupSemantics, 0);
        try
        {
            if (handle.IsInvalid)
                throw PathError("Open for Recovery", path);
            if (!GetFileInformationByHandleEx(handle, FileAttributeTagInfo, out var info, 8))
                throw PathError("Inspect for Recovery", path);
            if (info.Attributes.HasFlag(FileAttributes.Directory) != directory ||
                (info.Attributes & (FileAttributes.ReparsePoint | FileAttributes.Device | FileAttributes.Offline)) != 0)
                throw new IOException($"Recovery requires local files and folders without reparse points. {path}");
            return handle;
        }
        catch
        {
            handle.Dispose();
            throw;
        }
    }

    private static IOException PathError(string action, string path)
    {
        var error = new Win32Exception(Marshal.GetLastPInvokeError());
        return new IOException($"{action} failed at {path}. {error.Message}", error);
    }

    private static IOException DestinationExists(string path) =>
        new($"A file or folder already exists at {path}. Choose another location.");

    [StructLayout(LayoutKind.Sequential)]
    private struct AttributeInfo
    {
        public FileAttributes Attributes;
        public uint ReparseTag;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct RenameInfo
    {
        public uint Flags;
        public nint RootDirectory;
        public uint FileNameLength;
        public char FileName;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(string name, uint access, uint share,
        nint security, uint disposition, uint flags, nint template);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int infoClass,
        out AttributeInfo info, uint size);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    private static extern uint GetFinalPathNameByHandleW(SafeFileHandle handle, StringBuilder name,
        uint size, uint flags);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int infoClass,
        nint info, uint size);
}
