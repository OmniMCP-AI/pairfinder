param(
    [Parameter(Mandatory)][string] $App,
    [Parameter(Mandatory)][string] $Worker
)

$ErrorActionPreference = 'Stop'

$sendTo = [Environment]::GetFolderPath([Environment+SpecialFolder]::SendTo)
if (!$sendTo -or ![IO.Directory]::Exists($sendTo)) {
    throw 'Windows did not resolve an existing Send To folder for this account.'
}

# Observe the normal app window through its native controls without moving the pointer.
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace PairFinder
{
    public static class SendToWindow
    {
        private const uint GetText = 0x000D;
        private const uint ListGetCurrentSelection = 0x0188;
        private const uint ListGetText = 0x0189;
        private const uint ListGetTextLength = 0x018A;
        private const uint AbortIfHung = 0x0002;

        private delegate bool ChildWindowCallback(IntPtr child, IntPtr state);

        [DllImport("user32.dll")]
        private static extern bool EnumChildWindows(IntPtr parent, ChildWindowCallback callback, IntPtr state);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetClassName(IntPtr window, StringBuilder name, int capacity);

        [DllImport("user32.dll")]
        private static extern IntPtr GetParent(IntPtr window);

        [DllImport("user32.dll", EntryPoint = "SendMessageTimeoutW", ExactSpelling = true)]
        private static extern IntPtr SendNumber(IntPtr window, uint message, IntPtr argument, IntPtr buffer,
            uint flags, uint timeout, out IntPtr result);

        [DllImport("user32.dll", EntryPoint = "SendMessageTimeoutW", ExactSpelling = true, CharSet = CharSet.Unicode)]
        private static extern IntPtr SendText(IntPtr window, uint message, IntPtr argument, StringBuilder buffer,
            uint flags, uint timeout, out IntPtr result);

        public static bool ShowsFolder(IntPtr window, string folder, string fileName)
        {
            var addresses = new List<IntPtr>();
            var lists = new List<IntPtr>();
            EnumChildWindows(window, (child, _) =>
            {
                var className = new StringBuilder(256);
                GetClassName(child, className, className.Capacity);
                string name = className.ToString();
                if (name.Contains(".EDIT.", StringComparison.OrdinalIgnoreCase)) addresses.Add(child);
                if (name.Contains(".LISTBOX.", StringComparison.OrdinalIgnoreCase)) lists.Add(child);
                return true;
            }, IntPtr.Zero);

            if (string.IsNullOrEmpty(fileName))
            {
                return addresses.Count == 2 && addresses.TrueForAll(address =>
                    MatchesText(address, GetText, new IntPtr(folder.Length + 2), folder));
            }

            foreach (IntPtr list in lists)
            {
                if (SendNumber(list, ListGetCurrentSelection, IntPtr.Zero, IntPtr.Zero,
                        AbortIfHung, 500, out IntPtr index) == IntPtr.Zero || index.ToInt64() < 0 ||
                    SendNumber(list, ListGetTextLength, index, IntPtr.Zero,
                        AbortIfHung, 500, out IntPtr length) == IntPtr.Zero || length.ToInt64() != fileName.Length ||
                    !MatchesText(list, ListGetText, index, fileName))
                    continue;

                foreach (IntPtr address in addresses)
                {
                    if (GetParent(address) == GetParent(list) &&
                        MatchesText(address, GetText, new IntPtr(folder.Length + 2), folder))
                        return true;
                }
            }
            return false;
        }

        private static bool MatchesText(IntPtr window, uint message, IntPtr argument, string expected)
        {
            var text = new StringBuilder(expected.Length + 2);
            return SendText(window, message, argument, text, AbortIfHung, 500, out _) != IntPtr.Zero &&
                string.Equals(text.ToString(), expected, StringComparison.Ordinal);
        }
    }
}
'@

$hostPath = (Get-Process -Id $PID).Path
$appPath = (Resolve-Path -LiteralPath $App).Path
$workerPath = (Resolve-Path -LiteralPath $Worker).Path
$id = [guid]::NewGuid().ToString('N')
$tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$fixture = Join-Path $tempRoot "pairfinder-send-to-$id"
$appFolder = Join-Path $fixture 'app files'
$fixtureApp = Join-Path $appFolder ([IO.Path]::GetFileName($appPath))
$fixtureWorker = Join-Path $appFolder 'pairfinder-list.exe'
$folder = Join-Path $fixture 'selected files'
$source = Join-Path $folder "caf$([char]0x00e9) notes [1].txt"
$sibling = Join-Path $folder 'another file.txt'
$shortcutName = "PairFinder Send To $id.lnk"
$stagedShortcut = Join-Path $fixture $shortcutName
$installedShortcut = Join-Path $sendTo $shortcutName
$shortcutInstalled = $false

function Get-FixtureProcess([string] $path) {
    Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($path)) -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -eq $path }
}

$null = New-Item -ItemType Directory -Path $fixture
try {
    $null = New-Item -ItemType Directory -Path $folder, $appFolder
    Get-ChildItem -LiteralPath ([IO.Path]::GetDirectoryName($appPath)) -File |
        Copy-Item -Destination $appFolder
    Copy-Item -LiteralPath $workerPath -Destination $fixtureWorker
    $content = 'PairFinder Send To fixture'
    $otherContent = 'A different file'
    [IO.File]::WriteAllText($source, $content)
    [IO.File]::WriteAllText($sibling, $otherContent)

    $launch = Start-Process -FilePath $fixtureApp -WorkingDirectory $folder -PassThru -NoNewWindow
    try {
        Write-Output "Started PairFinder process $($launch.Id) with no arguments from a different working directory."
        $profile = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
        $deadline = [Diagnostics.Stopwatch]::StartNew()
        $showedPanes = $false
        while (!$showedPanes -and !$launch.HasExited -and $deadline.Elapsed.TotalSeconds -lt 15) {
            $launch.Refresh()
            $handle = $launch.MainWindowHandle
            $showedPanes = $handle -ne [IntPtr]::Zero -and [PairFinder.SendToWindow]::ShowsFolder($handle, $profile, '')
            if (!$showedPanes) { Start-Sleep -Milliseconds 100 }
        }
        if (!$showedPanes) { throw 'Launching PairFinder without arguments did not open both panes.' }
        Write-Output 'Launching PairFinder without arguments opened both panes using the adjacent listing worker.'
    } finally {
        $launch.Dispose()
    }

    $wsh = New-Object -ComObject WScript.Shell
    $shortcut = $wsh.CreateShortcut($stagedShortcut)
    $shortcut.TargetPath = $fixtureApp
    $shortcut.Arguments = '--select'
    $shortcut.WorkingDirectory = $folder
    $shortcut.Save()
    # The two-argument move will refuse to replace an existing Send To entry.
    [IO.File]::Move($stagedShortcut, $installedShortcut)
    $shortcutInstalled = $true

    $dropScript = Join-Path $PSScriptRoot 'InvokeShellDrop.ps1'
    $arguments = '-NoProfile -NonInteractive -Sta -File "{0}" "{1}" "{2}"' -f $dropScript, $source, $installedShortcut
    $drop = Start-Process -FilePath $hostPath -ArgumentList $arguments -PassThru -NoNewWindow
    try {
        Write-Output "Started Windows Shell drop process $($drop.Id) for '$installedShortcut'."
        if (!$drop.WaitForExit(30000)) { throw 'The Windows Shell drop process timed out.' }
        if ($drop.ExitCode -ne 0) { throw "The Windows Shell drop process exited with code $($drop.ExitCode)." }
    } finally {
        try {
            if (!$drop.HasExited) {
                Stop-Process -InputObject $drop -ErrorAction SilentlyContinue
                if (!$drop.WaitForExit(5000)) { throw "Windows Shell drop process $($drop.Id) did not stop." }
            }
        } finally {
            $drop.Dispose()
        }
    }

    $deadline = [Diagnostics.Stopwatch]::StartNew()
    $selectedBy = $null
    while (!$selectedBy -and $deadline.Elapsed.TotalSeconds -lt 25) {
        foreach ($window in Get-FixtureProcess $fixtureApp) {
            try {
                $handle = $window.MainWindowHandle
                if ($handle -ne [IntPtr]::Zero -and
                    [PairFinder.SendToWindow]::ShowsFolder($handle, $folder, [IO.Path]::GetFileName($source))) {
                    $selectedBy = $window.Id
                }
            } finally {
                $window.Dispose()
            }
        }
        if (!$selectedBy) { Start-Sleep -Milliseconds 100 }
    }
    if (!$selectedBy) { throw "The Send To handoff did not open PairFinder with '$source' selected." }
    if ([IO.File]::ReadAllText($source) -cne $content -or [IO.File]::ReadAllText($sibling) -cne $otherContent) {
        throw 'The Send To handoff changed the contents of a fixture file.'
    }
    Write-Output "Windows Shell dropped '$source' on the Send To shortcut. PairFinder process $selectedBy displayed the selected file."
} finally {
    try {
        if ($shortcutInstalled) {
            [IO.File]::Delete($installedShortcut)
            if (Test-Path -LiteralPath $installedShortcut) { throw "Could not remove fixture shortcut '$installedShortcut'." }
        }
    } finally {
        try {
            # Match the staged executables, including launches with missing or incorrect arguments.
            foreach ($path in $fixtureApp, $fixtureWorker) {
                foreach ($process in Get-FixtureProcess $path) {
                    try {
                        Write-Output "Stopping Send To fixture process $($process.Id)."
                        if (!$process.HasExited) {
                            try { $process.Kill($true) } catch { if (!$process.HasExited) { throw } }
                            if (!$process.WaitForExit(5000)) { throw "Send To fixture process $($process.Id) did not stop." }
                        }
                    } finally {
                        $process.Dispose()
                    }
                }
            }
        } finally {
            Remove-Item -LiteralPath $fixture -Recurse -Force
            if (Test-Path -LiteralPath $fixture) { throw "Could not remove fixture '$fixture'." }
        }
    }
}
