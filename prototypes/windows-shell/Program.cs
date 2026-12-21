using System.Collections.Specialized;

namespace PairFinder.Windows;

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        if (args is ["--smoke", var listingProgram])
            return SmokeCheck.Run(new DesktopActions(Path.GetFullPath(listingProgram)));
        if (args is ["--window-smoke", var worker, var fixture, var stage] &&
            stage is "exercise" or "restore" or "open" or "explorer")
        {
            ApplicationConfiguration.Initialize();
            return WindowSmokeCheck.Run(new DesktopActions(Path.GetFullPath(worker)), Path.GetFullPath(fixture), stage);
        }
        string adjacentWorker = Path.Combine(AppContext.BaseDirectory, "pairfinder-list.exe");
        (string? Worker, string? File) launch = args switch
        {
            [] => (adjacentWorker, null),
            ["--select", var file] => (adjacentWorker, file),
            [var path] => (path, null),
            [var path, "--select", var file] => (path, file),
            _ => (null, null)
        };
        if (!File.Exists(launch.Worker))
        {
            Console.Error.WriteLine("Keep pairfinder-list.exe beside PairFinder.Windows.exe or pass its path explicitly.");
            Console.Error.WriteLine("Usage: PairFinder.Windows.exe [pairfinder-list.exe path] [--select <one local file>]");
            return 1;
        }
        ApplicationConfiguration.Initialize();
        var desktop = new DesktopActions(Path.GetFullPath(launch.Worker));
        Application.Run(new BrowserWindow(desktop, RecoveryStore.ForCurrentUser(), launch.File));
        return 0;
    }
}

internal sealed class BrowserWindow : Form
{
    public BrowserWindow(DesktopActions desktop, RecoveryStore recovery, string? initialFile = null)
    {
        Text = "PairFinder";
        ClientSize = new Size(960, 540);
        MinimumSize = new Size(860, 320);

        var status = new ToolStripStatusLabel();
        var statusBar = new StatusStrip();
        statusBar.Items.Add(status);

        var left = new FolderPane("Left pane", desktop, recovery, message => status.Text = message);
        var right = new FolderPane("Right pane", desktop, recovery, message => status.Text = message);
        left.OtherPane = right;
        right.OtherPane = left;
        var panes = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2 };
        panes.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50));
        panes.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50));
        panes.Controls.Add(left, 0, 0);
        panes.Controls.Add(right, 1, 0);
        Controls.Add(panes);
        Controls.Add(statusBar);
        var menu = new MenuStrip();
        menu.Items.Add("Recovery", null, (_, _) =>
        {
            using var window = new RecoveryWindow(recovery);
            window.ShowDialog(this);
            if (window.RestoredFile)
            {
                left.RefreshIfOpen();
                right.RefreshIfOpen();
            }
        });
        MainMenuStrip = menu;
        Controls.Add(menu);

        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        Shown += (_, _) =>
        {
            if (initialFile is null)
                left.OpenFolder(home);
            right.OpenFolder(home);
            if (initialFile is not null)
                left.SelectFile(initialFile);
        };
    }
}

internal sealed class FolderPane : GroupBox
{
    private readonly DesktopActions desktop;
    private readonly RecoveryStore recovery;
    private readonly Action<string> report;
    private readonly TextBox address = new() { Dock = DockStyle.Fill, AccessibleName = "Folder path" };
    private readonly ListBox entries = new() { Dock = DockStyle.Fill, AllowDrop = true };
    private string? location;
    private Rectangle dragBounds;
    private ListedEntry? dragEntry;

    public FolderPane(string label, DesktopActions desktop, RecoveryStore recovery, Action<string> report)
    {
        this.desktop = desktop;
        this.recovery = recovery;
        this.report = report;
        Text = label;
        Dock = DockStyle.Fill;
        entries.AccessibleName = label + " entries";

        var buttons = new FlowLayoutPanel { Dock = DockStyle.Fill, AutoSize = true, WrapContents = false };
        AddButton("Up", GoUp);
        AddButton("Refresh", RefreshListing);
        AddButton("Copy to other pane", CopyToOtherPane);
        AddButton("Show in Explorer", ShowInExplorer);
        void AddButton(string text, Action action)
        {
            var button = new Button { Text = text, AutoSize = true };
            button.Click += (_, _) => Run(action);
            buttons.Controls.Add(button);
        }

        var layout = new TableLayoutPanel { Dock = DockStyle.Fill, RowCount = 3, ColumnCount = 1 };
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        layout.Controls.Add(address, 0, 0);
        layout.Controls.Add(buttons, 0, 1);
        layout.Controls.Add(entries, 0, 2);
        Controls.Add(layout);

        address.KeyDown += (_, e) =>
        {
            if (e.KeyData == Keys.Enter)
            {
                OpenFolder(address.Text);
                e.SuppressKeyPress = true;
            }
        };
        entries.KeyDown += HandleKey;
        entries.MouseDoubleClick += (_, e) =>
        {
            if (e.Button == MouseButtons.Left && entries.IndexFromPoint(e.Location) >= 0)
                Run(OpenSelection);
        };
        entries.MouseDown += (_, e) =>
        {
            int index = entries.IndexFromPoint(e.Location);
            dragEntry = null;
            if (e.Button == MouseButtons.Right)
                entries.SelectedIndex = index;
            if (e.Button == MouseButtons.Left && index >= 0)
            {
                dragEntry = (ListedEntry)entries.Items[index];
                var size = SystemInformation.DragSize;
                dragBounds = new Rectangle(e.X - size.Width / 2, e.Y - size.Height / 2,
                    size.Width, size.Height);
            }
        };
        entries.MouseMove += (_, e) =>
        {
            if (e.Button != MouseButtons.Left || dragEntry is not { Kind: "file" } item ||
                dragBounds.Contains(e.Location))
                return;
            dragEntry = null;
            Run(() =>
            {
                string source = Path.Combine(CurrentFolder, item.Name);
                DesktopActions.RequireRegularFile(source);
                var data = new DataObject(DataFormats.FileDrop, new[] { source });
                entries.DoDragDrop(data, DragDropEffects.Copy);
            });
        };
        entries.DragEnter += CheckDrop;
        entries.DragOver += CheckDrop;
        entries.DragDrop += (_, e) =>
        {
            CheckDrop(this, e);
            if (e.Effect == DragDropEffects.Copy && DropFile(e.Data) is string source &&
                !Run(() => CopyIntoPane(source)))
                e.Effect = DragDropEffects.None;
        };

        var context = new ContextMenuStrip();
        context.Items.Add("Open", null, (_, _) => Run(OpenSelection));
        context.Items.Add("Show in Explorer", null, (_, _) => Run(ShowInExplorer));
        context.Items.Add("Safe Delete", null, (_, _) => Run(SafeDelete));
        entries.ContextMenuStrip = context;
        Disposed += (_, _) => context.Dispose();
    }

    public FolderPane? OtherPane { get; set; }

    public void OpenFolder(string path) => Run(() => Navigate(path));

    public void SelectFile(string path) => Run(() =>
    {
        string source = DesktopActions.RequireRegularFile(path);
        Navigate(Path.GetDirectoryName(source)!);
        string name = Path.GetFileName(source);
        int index = entries.Items.IndexOf(new ListedEntry(name, "file"));
        if (index < 0)
            throw new IOException($"The folder listing did not contain {name}.");
        entries.SelectedIndex = index;
        entries.Focus();
        report($"Selected {name}.");
    });

    public void RefreshIfOpen()
    {
        if (location is not null)
            Run(RefreshListing);
    }

    private string CurrentFolder => location ?? throw new IOException("Open a folder first.");
    private ListedEntry? Selection => entries.SelectedItem as ListedEntry;
    private string SelectedFile() => Selection is { Kind: "file" } file
        ? Path.Combine(CurrentFolder, file.Name)
        : throw new IOException("Select a regular file.");

    private void Navigate(string path)
    {
        string fullPath = DesktopActions.LocalFolder(path);
        var listing = desktop.List(fullPath);
        entries.BeginUpdate();
        try
        {
            entries.Items.Clear();
            entries.Items.AddRange(listing);
            location = fullPath;
            address.Text = fullPath;
            report(string.Empty);
        }
        finally
        {
            entries.EndUpdate();
        }
    }

    private void GoUp()
    {
        if (Directory.GetParent(CurrentFolder) is { } parent)
            Navigate(parent.FullName);
    }

    private void RefreshListing() => Navigate(CurrentFolder);

    private void OpenSelection()
    {
        if (Selection is { } item)
        {
            string path = Path.Combine(CurrentFolder, item.Name);
            switch (item.Kind)
            {
                case "directory":
                    Navigate(path);
                    break;
                case "file":
                    DesktopActions.Open(path);
                    break;
                default:
                    throw new IOException("Use Explorer to open this item.");
            }
        }
    }

    private async void ShowInExplorer()
    {
        var item = Selection;
        string? folder = location;
        try
        {
            if (item is null)
            {
                DesktopActions.Open(CurrentFolder);
                return;
            }

            string path = Path.Combine(CurrentFolder, item.Name);
            nint owner = FindForm()?.Handle ?? 0;
            report(string.Empty);
            bool selected = await ExplorerReveal.ShowAsync(path, owner);
            if (IsCurrentSelection())
                report(selected ? $"Selected {item.Name} in Explorer." :
                    $"Explorer could not confirm selection of {item.Name}.");
        }
        catch (Exception error) when (IsActionError(error))
        {
            if (IsCurrentSelection())
                report(error.Message);
        }

        bool IsCurrentSelection() => !IsDisposed && location == folder && ReferenceEquals(Selection, item);
    }

    private void CopyToOtherPane()
    {
        if (OtherPane is { } target)
            target.CopyIntoPane(SelectedFile());
    }

    private void CopySelection()
    {
        string path = SelectedFile();
        DesktopActions.RequireRegularFile(path);
        Clipboard.SetFileDropList(new StringCollection { path });
        report("Copied to clipboard: " + Path.GetFileName(path));
    }

    private void SafeDelete()
    {
        string path = SelectedFile();
        recovery.Move(path);
        if (OtherPane is { } other && string.Equals(location, other.location, StringComparison.OrdinalIgnoreCase))
            other.RefreshIfOpen();
        try
        {
            RefreshListing();
        }
        catch (Exception error) when (IsActionError(error))
        {
            report($"Moved {Path.GetFileName(path)} to Recovery. Refresh failed. {error.Message}");
            return;
        }
        report($"Moved {Path.GetFileName(path)} to Recovery.");
    }

    private void PasteFile() => CopyIntoPane(DropFile(Clipboard.GetDataObject())
        ?? throw new IOException("Copy one regular file to the clipboard first."));

    private void CopyIntoPane(string source)
    {
        DesktopActions.CopyFile(source, CurrentFolder);
        try
        {
            RefreshListing();
        }
        catch (Exception error) when (IsActionError(error))
        {
            report($"Copied {Path.GetFileName(source)}. Refresh failed: {error.Message}");
            return;
        }
        report("Copied " + Path.GetFileName(source));
    }

    private static string? DropFile(IDataObject? data) =>
        data?.GetData(DataFormats.FileDrop, autoConvert: false) is string[] { Length: 1 } paths
            ? paths[0] : null;

    private void CheckDrop(object? _, DragEventArgs e)
    {
        e.Effect = DragDropEffects.None;
        if ((e.AllowedEffect & DragDropEffects.Copy) != 0 && location is not null)
        {
            Run(() =>
            {
                if (DropFile(e.Data) is string source)
                {
                    DesktopActions.RequireRegularFile(source);
                    e.Effect = DragDropEffects.Copy;
                }
            });
        }
    }

    private void HandleKey(object? _, KeyEventArgs e)
    {
        Action? action = e.KeyData switch
        {
            Keys.Enter => OpenSelection,
            Keys.Alt | Keys.Up => GoUp,
            Keys.F5 => RefreshListing,
            Keys.Control | Keys.C => CopySelection,
            Keys.Control | Keys.V => PasteFile,
            Keys.Control | Keys.E => ShowInExplorer,
            Keys.Delete => SafeDelete,
            _ => null
        };
        if (action is not null)
        {
            Run(action);
            e.SuppressKeyPress = true;
        }
    }

    private bool Run(Action action)
    {
        try
        {
            action();
            return true;
        }
        catch (Exception error) when (IsActionError(error))
        {
            report(error.Message);
            return false;
        }
    }

    private static bool IsActionError(Exception error) => error is IOException or
        UnauthorizedAccessException or ArgumentException or NotSupportedException or
        System.Runtime.InteropServices.ExternalException or System.Text.Json.JsonException;
}
