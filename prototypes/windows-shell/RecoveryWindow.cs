namespace PairFinder.Windows;

internal sealed class RecoveryWindow : Form
{
    private readonly RecoveryStore recovery;
    private readonly ListBox items = new()
    {
        Dock = DockStyle.Fill,
        AccessibleName = "Recovery items",
        HorizontalScrollbar = true
    };
    private readonly ToolStripStatusLabel status = new();
    private readonly Button restore = new() { Text = "Restore", AutoSize = true };
    private readonly Button restoreAs = new() { Text = "Restore As…", AutoSize = true };

    public RecoveryWindow(RecoveryStore recovery)
    {
        this.recovery = recovery;
        Text = "Recovery";
        ClientSize = new Size(720, 350);
        MinimumSize = new Size(520, 240);
        StartPosition = FormStartPosition.CenterParent;
        ShowInTaskbar = false;

        var buttons = new FlowLayoutPanel { Dock = DockStyle.Top, AutoSize = true };
        var close = new Button { Text = "Close", AutoSize = true, DialogResult = DialogResult.Cancel };
        buttons.Controls.AddRange([restore, restoreAs, close]);
        CancelButton = close;
        var statusBar = new StatusStrip();
        statusBar.Items.Add(status);
        Controls.Add(items);
        Controls.Add(buttons);
        Controls.Add(statusBar);

        restore.Click += (_, _) => Run(() => Restore());
        restoreAs.Click += (_, _) => Run(RestoreAs);
        items.SelectedIndexChanged += (_, _) => UpdateButtons();
        UpdateButtons();
        Shown += (_, _) => Run(() => RefreshItems());
    }

    public bool RestoredFile { get; private set; }

    private RecoveryItem? Selection => items.SelectedItem as RecoveryItem;

    private void UpdateButtons() =>
        restore.Enabled = restoreAs.Enabled = Selection?.OriginalPath is not null;

    private void RefreshItems(string? message = null)
    {
        RecoveryItem[] records = recovery.List();
        items.Items.Clear();
        items.Items.AddRange(records);
        if (records.Length > 0)
            items.SelectedIndex = 0;
        UpdateButtons();
        status.Text = message ?? (records.Length == 0 ? "No items in Recovery." : string.Empty);
    }

    private void Restore(string? destination = null)
    {
        if (Selection is not { OriginalPath: string original } item)
            return;
        recovery.Restore(item.Id, destination);
        RestoredFile = true;
        string message = "Restored " + Path.GetFileName(destination ?? original);
        try
        {
            RefreshItems(message);
        }
        catch (Exception error) when (IsActionError(error))
        {
            status.Text = $"{message}. Refresh failed. {error.Message}";
            restore.Enabled = restoreAs.Enabled = false;
        }
    }

    private void RestoreAs()
    {
        if (Selection?.OriginalPath is not string original)
            return;
        using var dialog = new SaveFileDialog
        {
            Title = "Choose an unused restore path",
            FileName = Path.GetFileName(original),
            InitialDirectory = Path.GetDirectoryName(original),
            AddExtension = false,
            OverwritePrompt = false
        };
        if (dialog.ShowDialog(this) == DialogResult.OK)
            Restore(dialog.FileName);
    }

    private void Run(Action action)
    {
        try
        {
            action();
        }
        catch (Exception error) when (IsActionError(error))
        {
            status.Text = error.Message;
        }
    }

    private static bool IsActionError(Exception error) =>
        error is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException;
}
