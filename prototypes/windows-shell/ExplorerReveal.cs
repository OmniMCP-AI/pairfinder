using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.CSharp.RuntimeBinder;

namespace PairFinder.Windows;

internal static class ExplorerReveal
{
    private static readonly TimeSpan Timeout = TimeSpan.FromSeconds(6);
    private static int inProgress;

    public static async Task<bool> ShowAsync(string path, nint owner)
    {
        if (Interlocked.Exchange(ref inProgress, 1) != 0)
            throw new IOException("An Explorer reveal is already in progress.");

        var completion = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var clock = Stopwatch.StartNew();

        // Explorer calls can wait on another process. Keep them off the WinForms thread.
        var worker = new Thread(() =>
        {
            try
            {
                if (clock.Elapsed >= Timeout)
                {
                    completion.SetResult(false);
                    return;
                }
                bool initiatedInForeground = owner != 0 && GetForegroundWindow() == owner;
                OpenAndSelect(path);
                completion.SetResult(initiatedInForeground && ConfirmSelection(path, owner, clock));
            }
            catch (Exception error)
            {
                completion.SetException(error);
            }
            finally
            {
                Interlocked.Exchange(ref inProgress, 0);
            }
        }) { IsBackground = true };

        try
        {
            worker.SetApartmentState(ApartmentState.STA);
            worker.Start();
        }
        catch
        {
            Interlocked.Exchange(ref inProgress, 0);
            throw;
        }

        try
        {
            return await completion.Task.WaitAsync(Timeout).ConfigureAwait(false);
        }
        catch (TimeoutException)
        {
            return false;
        }
    }

    private static bool ConfirmSelection(string path, nint owner, Stopwatch clock)
    {
        string? parent = Path.GetDirectoryName(path);
        if (parent is null || !Path.Exists(path))
            return false;

        try
        {
            var shellType = Type.GetTypeFromProgID("Shell.Application", throwOnError: true)!;
            dynamic shell = Activator.CreateInstance(shellType)!;
            string explorerPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),
                "explorer.exe");
            nint targetWindow = 0;
            dynamic? explorer = null;
            bool selectRequested = false;
            for (; clock.Elapsed < Timeout; Thread.Sleep(200))
            {
                nint foreground = GetForegroundWindow();
                if (targetWindow != 0 && foreground != targetWindow)
                    return false;
                if (foreground == 0 || foreground == owner)
                    continue;
                targetWindow = foreground;

                explorer ??= SingleShellWindow(shell.Windows(), targetWindow);
                if (explorer is null)
                    continue;
                if (!MatchesPath((string?)explorer.FullName, explorerPath, StringComparison.OrdinalIgnoreCase))
                    return false;

                dynamic? view = explorer.Document;
                if (view is null)
                    continue;
                dynamic folder = view.Folder;
                if (!MatchesPath((string?)folder.Self.Path, parent))
                    return false;
                if (GetForegroundWindow() != targetWindow || clock.Elapsed >= Timeout)
                    return false;
                if (IsSelected(view, path))
                    return MatchesPath((string?)explorer.Document.Folder.Self.Path, parent) && Path.Exists(path) &&
                        GetForegroundWindow() == targetWindow && clock.Elapsed < Timeout;
                if (selectRequested)
                    continue;

                dynamic? item = folder.ParseName(Path.GetFileName(path));
                if (item is null)
                    continue;
                if (!MatchesPath((string?)item.Path, path) || !Path.Exists(path) ||
                    !MatchesPath((string?)explorer.Document.Folder.Self.Path, parent) ||
                    GetForegroundWindow() != targetWindow || clock.Elapsed >= Timeout)
                    return false;

                const int select = 1, deselectOthers = 4, ensureVisible = 8, focus = 16;
                view.SelectItem(item, select | deselectOthers | ensureVisible | focus);
                selectRequested = true;
            }
        }
        catch (Exception error) when (error is COMException or RuntimeBinderException)
        {
            // The view might have closed or stopped exposing Shell automation.
        }
        return false;
    }

    private static object? SingleShellWindow(dynamic windows, nint handle)
    {
        object? match = null;
        int count = windows.Count;
        for (int index = 0; index < count; index++)
        {
            dynamic? candidate = windows.Item(index);
            if (candidate is null || (long)candidate.HWND != handle.ToInt64())
                continue;
            if (match is not null)
                throw new IOException("Explorer has multiple views in the active window.");
            match = candidate;
        }
        return match;
    }

    private static bool IsSelected(dynamic view, string path)
    {
        dynamic selected = view.SelectedItems();
        return (int)selected.Count == 1 && MatchesPath((string?)selected.Item(0).Path, path);
    }

    private static bool MatchesPath(string? actual, string expected,
        StringComparison comparison = StringComparison.Ordinal) =>
        actual is not null && Path.IsPathFullyQualified(actual) &&
        string.Equals(Path.TrimEndingDirectorySeparator(Path.GetFullPath(actual)),
            Path.TrimEndingDirectorySeparator(Path.GetFullPath(expected)), comparison);

    private static void OpenAndSelect(string path)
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

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern nint ILCreateFromPathW(string path);

    [DllImport("shell32.dll", ExactSpelling = true)]
    private static extern void ILFree(nint item);

    [DllImport("shell32.dll", ExactSpelling = true)]
    private static extern int SHOpenFolderAndSelectItems(nint folder, uint count, nint items, uint flags);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern nint GetForegroundWindow();
}
