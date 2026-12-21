using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;

namespace PairFinder.Windows;

internal static class WindowSmokeCheck
{
    private const string Notes = "caf\u00e9 notes [1].txt";
    private const string Content = "PairFinder Windows fixture";

    public static int Run(DesktopActions desktop, string fixture, string stage)
    {
        Console.WriteLine($"WinForms {stage}, process {Environment.ProcessId}, {RuntimeInformation.OSDescription}");
        var recovery = new RecoveryStore(Path.Combine(fixture, "Recovery"));
        using var window = new BrowserWindow(desktop, recovery);
        Exception? failure = null;
        window.Shown += async (_, _) =>
        {
            try
            {
                switch (stage)
                {
                    case "open":
                        await Open(window, fixture);
                        break;
                    case "explorer":
                        await Reveal(window, fixture);
                        break;
                    case "exercise":
                        Exercise(window, fixture);
                        break;
                    case "restore":
                        Restore(window, Path.Combine(fixture, "left", "samples", Notes));
                        break;
                }
            }
            catch (Exception error)
            {
                failure = error;
            }
            finally
            {
                window.Close();
            }
        };
        Application.Run(window);
        if (failure is null)
            return 0;
        Console.Error.WriteLine(failure);
        return 1;
    }

    private static (ListBox Entries, string Source) SelectAssociatedFile(BrowserWindow window, string fixture)
    {
        string folder = Path.Combine(fixture, "open files");
        string source = Directory.EnumerateFiles(folder).Single();
        var leftPane = Find<GroupBox>(window, pane => pane.Text == "Left pane");
        var address = Find<TextBox>(leftPane, box => box.AccessibleName == "Folder path");
        var entries = Find<ListBox>(leftPane, box => box.AccessibleName == "Left pane entries");
        address.Text = folder;
        Key(address, Keys.Enter);
        Expect(entries.Items.Count == 1 && entries.Items[0].ToString() == Path.GetFileName(source),
            "The pane should display the associated file.");
        entries.SelectedIndex = 0;
        return (entries, source);
    }

    private static async Task Open(BrowserWindow window, string fixture)
    {
        var (entries, source) = SelectAssociatedFile(window, fixture);
        string receipt = Path.Combine(fixture, "received.txt");

        string[] verbs = new ProcessStartInfo(source).Verbs;
        Expect(verbs.Contains("open", StringComparer.OrdinalIgnoreCase),
            "Windows should list an Open verb for the fixture file.");
        Console.WriteLine($"Registered Windows shell verbs for {Path.GetExtension(source)}: {string.Join(", ", verbs)}");
        Expect(!File.Exists(receipt), "The receiver must not run before Open.");
        Key(entries, Keys.Enter);
        var status = Find<StatusStrip>(window, _ => true);
        var deadline = Stopwatch.StartNew();
        while (!File.Exists(receipt) && deadline.Elapsed < TimeSpan.FromSeconds(10))
            await Task.Delay(50);
        Expect(File.Exists(receipt),
            $"The Windows default handler did not acknowledge Open. PairFinder status: {status.Items[0].Text}");
        var arguments = File.ReadAllLines(receipt);
        Expect(arguments is [var pid, var openedPath] && int.TryParse(pid, out _) && openedPath == source,
            "The default handler should receive the full selected path, including Unicode and spaces.");
        Console.WriteLine($"Windows launched the default Open handler, process {arguments[0]}, for {arguments[1]}.");
    }

    private static async Task Reveal(BrowserWindow window, string fixture)
    {
        var (entries, source) = SelectAssociatedFile(window, fixture);
        window.Activate();
        Key(entries, Keys.E, controlPressed: true);
        var status = Find<StatusStrip>(window, _ => true);
        var deadline = Stopwatch.StartNew();
        while (string.IsNullOrEmpty(status.Items[0].Text) && deadline.Elapsed < TimeSpan.FromSeconds(8))
            await Task.Delay(50);
        Expect(status.Items[0].Text == $"Selected {Path.GetFileName(source)} in Explorer.",
            $"Show in Explorer did not confirm selection. PairFinder status: {status.Items[0].Text}");
        Console.WriteLine($"PairFinder confirmed an Explorer selection via Ctrl+E for {source}.");
    }

    private static void Exercise(BrowserWindow window, string fixture)
    {
        Expect(!Directory.EnumerateFileSystemEntries(fixture).Any(), "Use an empty directory for the WinForms fixture.");
        string left = Path.Combine(fixture, "left");
        string right = Path.Combine(fixture, "right");
        string nested = Path.Combine(left, "samples");
        Directory.CreateDirectory(nested);
        Directory.CreateDirectory(right);
        string source = Path.Combine(nested, Notes);
        string destination = Path.Combine(right, Notes);
        File.WriteAllText(source, Content);
        using var identity = WindowsIdentity.GetCurrent();
        var privateAcl = new FileSecurity();
        privateAcl.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        privateAcl.AddAccessRule(new FileSystemAccessRule(identity.User!, FileSystemRights.FullControl,
            AccessControlType.Allow));
        new FileInfo(source).SetAccessControl(privateAcl);

        var leftPane = Find<GroupBox>(window, pane => pane.Text == "Left pane");
        var rightPane = Find<GroupBox>(window, pane => pane.Text == "Right pane");
        var leftPath = Find<TextBox>(leftPane, box => box.AccessibleName == "Folder path");
        var rightPath = Find<TextBox>(rightPane, box => box.AccessibleName == "Folder path");
        var leftEntries = Find<ListBox>(leftPane, box => box.AccessibleName == "Left pane entries");
        var rightEntries = Find<ListBox>(rightPane, box => box.AccessibleName == "Right pane entries");
        leftPath.Text = left;
        Key(leftPath, Keys.Enter);
        rightPath.Text = right;
        Key(rightPath, Keys.Enter);
        Expect(leftEntries.Items.Count == 1 && leftEntries.Items[0].ToString() == "samples\\" &&
            rightEntries.Items.Count == 0, "The two panes should show different fixture listings.");
        leftEntries.SelectedIndex = 0;
        Key(leftEntries, Keys.Enter);
        Expect(leftPath.Text == nested && leftEntries.Items.Count == 1 &&
            leftEntries.Items[0].ToString() == Notes && rightPath.Text == right && rightEntries.Items.Count == 0,
            "Opening the left subfolder should preserve the right pane.");
        Console.WriteLine("Independent pane navigation passed using targeted WinForms key messages.");

        leftEntries.SelectedIndex = 0;
        CheckClipboard(leftEntries, rightEntries, source, destination);

        // Drive the same WinForms event as an OLE drop, without moving the desktop pointer.
        var data = new DataObject(DataFormats.FileDrop, new[] { source });
        var drop = new DragEventArgs(data, 0, 0, 0, DragDropEffects.Copy, DragDropEffects.None);
        ((IDropTarget)rightEntries).OnDragDrop(drop);
        Expect(drop.Effect == DragDropEffects.Copy && File.ReadAllText(destination) == Content &&
            rightEntries.Items.Count == 1 && rightEntries.Items[0].ToString() == Notes &&
            File.ReadAllText(source) == Content, "A file drop should copy into the active right folder.");
        File.WriteAllText(source, "updated source");
        ((IDropTarget)rightEntries).OnDragDrop(drop);
        Expect(drop.Effect == DragDropEffects.None && File.ReadAllText(destination) == Content &&
            File.ReadAllText(source) == "updated source", "A duplicate drop should preserve both contents.");
        Console.WriteLine("File-drop data and drop conflicts passed through the WinForms drop handler.");

        leftEntries.SelectedIndex = 0;
        Key(leftEntries, Keys.Delete);
        Expect(!File.Exists(source) && leftEntries.Items.Count == 0,
            "Delete should remove the file from the pane and its original path.");
        Console.WriteLine("Safe Delete via a targeted key message passed. The next process will restore it.");
    }

    private static void CheckClipboard(ListBox left, ListBox right, string source, string destination)
    {
        try
        {
            if (Clipboard.GetDataObject()?.GetFormats() is { Length: > 0 })
            {
                Console.WriteLine("Clipboard check skipped because it already contains data.");
                return;
            }
        }
        catch (ExternalException error)
        {
            Console.WriteLine($"Clipboard check skipped because the runner cannot read it. {error.Message}");
            return;
        }

        uint beforeCopy = GetClipboardSequenceNumber();
        uint afterCopy = beforeCopy;
        try
        {
            Key(left, Keys.C, controlPressed: true);
            afterCopy = GetClipboardSequenceNumber();
            var paths = Clipboard.GetFileDropList();
            Expect(paths.Count == 1 && paths[0] == source, "Copy should publish one file to the Windows clipboard.");
            Key(right, Keys.V, controlPressed: true);
            Expect(File.ReadAllText(destination) == Content && File.ReadAllText(source) == Content,
                "Paste from the Windows clipboard should copy the original contents.");
            File.Delete(destination);
            Key(right, Keys.F5);
            Console.WriteLine("The Windows file clipboard passed with targeted Ctrl+C and Ctrl+V messages.");
        }
        finally
        {
            if (afterCopy != beforeCopy && GetClipboardSequenceNumber() == afterCopy)
                Clipboard.Clear();
        }
    }

    private static void Restore(BrowserWindow window, string source)
    {
        Expect(!File.Exists(source), "The original path should still be absent after relaunch.");
        Exception? failure = null;
        bool restored = false;
        using var timer = new System.Windows.Forms.Timer { Interval = 50 };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            var dialog = Application.OpenForms.OfType<RecoveryWindow>().SingleOrDefault();
            try
            {
                Expect(dialog is not null, "The Recovery menu should open the Recovery window.");
                var items = Find<ListBox>(dialog!, box => box.AccessibleName == "Recovery items");
                Expect(items.Items.Count == 1 && items.Items[0].ToString() == source,
                    "Recovery should show the original path after relaunch.");
                var restore = Find<Button>(dialog!, button => button.Text == "Restore");
                restore.PerformClick();
                Expect(File.ReadAllText(source) == "updated source" && items.Items.Count == 0,
                    "Restore should recover the latest contents and clear the Recovery list.");
                restored = true;
            }
            catch (Exception error)
            {
                failure = error;
            }
            finally
            {
                dialog?.Close();
            }
        };
        timer.Start();
        window.MainMenuStrip!.Items.Cast<ToolStripItem>().Single(item => item.Text == "Recovery").PerformClick();
        Expect(restored, failure?.ToString() ?? "The Recovery window closed before the restore.");
        Console.WriteLine("Recovery dialog and restoration passed in a new process.");
    }

    private static T Find<T>(Control root, Predicate<T> matches) where T : Control =>
        Descendants(root).OfType<T>().Single(control => matches(control));

    private static IEnumerable<Control> Descendants(Control root)
    {
        foreach (Control child in root.Controls)
        {
            yield return child;
            foreach (Control descendant in Descendants(child))
                yield return descendant;
        }
    }

    private static void Expect(bool passed, string message)
    {
        if (!passed)
            throw new InvalidOperationException(message);
    }

    private static void Key(Control control, Keys key, bool controlPressed = false)
    {
        const int keyDown = 0x0100;
        control.Select();
        byte[] originalState = new byte[256];
        if (!GetKeyboardState(originalState))
            throw new Win32Exception(Marshal.GetLastPInvokeError());
        byte[] keyboardState = (byte[])originalState.Clone();
        keyboardState[(int)Keys.ControlKey] = controlPressed ? (byte)0x80 : (byte)0;
        if (!SetKeyboardState(keyboardState))
            throw new Win32Exception(Marshal.GetLastPInvokeError());
        try
        {
            var message = Message.Create(control.Handle, keyDown, (nint)key, 1);
            if (control.PreProcessControlMessage(ref message) != PreProcessControlState.MessageProcessed)
                SendMessageW(message.HWnd, (uint)message.Msg, message.WParam, message.LParam);
        }
        finally
        {
            if (!SetKeyboardState(originalState))
                throw new Win32Exception(Marshal.GetLastPInvokeError());
        }
    }

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern nint SendMessageW(nint window, uint message, nint wParam, nint lParam);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern uint GetClipboardSequenceNumber();

    [DllImport("user32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetKeyboardState([Out] byte[] state);

    [DllImport("user32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetKeyboardState(byte[] state);
}
