param(
    [string] $App,
    [string] $Worker,
    [ValidateSet('open', 'context-verb', 'explorer')][string] $Stage = 'open'
)

$ErrorActionPreference = 'Stop'

function Get-FixtureExplorerWindows {
    foreach ($candidate in $shell.Windows()) {
        try {
            if ($previousWindows -notcontains $candidate.HWND -and
                [IO.Path]::GetFileName($candidate.FullName) -eq 'explorer.exe' -and
                $candidate.Document.Folder.Self.Path -eq $folder) {
                Write-Output -NoEnumerate $candidate
            }
        } catch {
            # A window can disappear or be between documents while Explorer navigates.
            continue
        }
    }
}

function Get-FixtureExplorerSelection {
    $selectionDeadline = [Diagnostics.Stopwatch]::StartNew()
    $observed = 'No new Explorer window showed the fixture folder.'
    while ($selectionDeadline.Elapsed.TotalSeconds -lt 15) {
        foreach ($candidate in Get-FixtureExplorerWindows) {
            $selection = $candidate.Document.SelectedItems()
            $paths = for ($index = 0; $index -lt $selection.Count; $index++) { $selection.Item($index).Path }
            $observed = "Explorer window $($candidate.HWND) reported $($selection.Count) selected item(s): $($paths -join ', ')"
            if ($selection.Count -ne 1) { continue }
            $item = $selection.Item(0)
            if (![string]::Equals($item.Path, $source, [StringComparison]::OrdinalIgnoreCase)) { continue }

            Write-Host "Explorer window $($candidate.HWND) selected $($item.Path)."
            Write-Output -NoEnumerate $item
            return
        }
        Start-Sleep -Milliseconds 100
    }
    throw "Explorer selection was not verified for '$source' within 15 seconds. $observed"
}

function Invoke-FixtureContextVerb($item) {
    $verbs = $item.Verbs()
    $labels = for ($index = 0; $index -lt $verbs.Count; $index++) { $verbs.Item($index).Name }
    Write-Host "Windows Shell context-menu verbs: $($labels -join ', ')"
    for ($index = 0; $index -lt $verbs.Count; $index++) {
        $verb = $verbs.Item($index)
        if (($verb.Name -replace '&', '') -eq $verbLabel) {
            $verb.DoIt()
            return
        }
    }
    throw "Windows Shell did not expose the fixture verb '$verbLabel'."
}

if ($Stage -ne 'context-verb') {
    if (!$App -or !$Worker) { throw "Pass -App and -Worker for the $Stage stage." }
    $appPath = (Resolve-Path -LiteralPath $App).Path
    $workerPath = (Resolve-Path -LiteralPath $Worker).Path
}
$hostPath = (Get-Process -Id $PID).Path
$hostName = [IO.Path]::GetFileName($hostPath)
$id = [guid]::NewGuid().ToString('N')
$extension = ".pairfinder-$id"
$progId = "PairFinder.ShellFixture.$id"
$tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$fixture = Join-Path $tempRoot "pairfinder-$Stage-$id"
$folder = Join-Path $fixture 'open files'
$source = Join-Path $folder "caf$([char]0x00e9) notes [1]$extension"
$receiver = Join-Path $fixture 'Receive.ps1'
$verbLabel = 'PairFinder Conformance Receiver'
$associationPaths = @($extension, $progId) | ForEach-Object { "HKCU:\Software\Classes\$_" }
foreach ($name in $extension, $progId) {
    if (Test-Path -LiteralPath "Registry::HKEY_CLASSES_ROOT\$name") {
        throw "Fixture association already exists for $name."
    }
}

Add-Type -Namespace PairFinder -Name ShellFixture -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("shell32.dll", ExactSpelling = true)]
public static extern void SHChangeNotify(int eventId, uint flags, IntPtr item1, IntPtr item2);

[System.Runtime.InteropServices.DllImport("user32.dll", ExactSpelling = true)]
[return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.Bool)]
public static extern bool IsWindow(IntPtr handle);
'@
$associationChanged = 0x08000000
$shell = $null
$null = New-Item -ItemType Directory -Path $fixture
try {
    $null = New-Item -ItemType Directory -Path $folder
    Set-Content -LiteralPath $source -Value 'PairFinder fixture'
    Set-Content -LiteralPath $receiver -Value @'
param([Parameter(Mandatory)][string] $Source, [ValidateSet('open', 'context-verb')][string] $Verb)
$ErrorActionPreference = 'Stop'
$receipt = if ($Verb -eq 'context-verb') { 'context-verb-received.txt' } else { 'received.txt' }
$pending = Join-Path $PSScriptRoot "$receipt.tmp"
[IO.File]::WriteAllLines($pending, [string[]]@("$PID", $Source))
[IO.File]::Move($pending, (Join-Path $PSScriptRoot $receipt))
'@
    $verbRoot = "$($associationPaths[1])\shell"
    $command = "$verbRoot\open\command"
    $null = New-Item -Path $command -Force
    $receiverCommand = '"{0}" -NoProfile -NonInteractive -File "{1}" -Source "%1" -Verb ' -f $hostPath, $receiver
    Set-Item -LiteralPath $command -Value ($receiverCommand + 'open')
    Set-Item -LiteralPath $verbRoot -Value 'open'
    if ($Stage -ne 'open') {
        $command = "$verbRoot\pairfinder-fixture\command"
        $null = New-Item -Path $command -Force
        Set-Item -LiteralPath "$verbRoot\pairfinder-fixture" -Value $verbLabel
        Set-Item -LiteralPath $command -Value ($receiverCommand + 'context-verb')

        $shell = New-Object -ComObject Shell.Application
    }
    if ($Stage -eq 'explorer') {
        Write-Host "Explorer fixture session $((Get-Process -Id $PID).SessionId)."
        $previousWindows = @($shell.Windows() | ForEach-Object { $_.HWND })
    }
    $null = New-Item -Path $associationPaths[0]
    Set-Item -LiteralPath $associationPaths[0] -Value $progId
    [PairFinder.ShellFixture]::SHChangeNotify($associationChanged, 0, 0, 0)

    if ($Stage -ne 'context-verb') {
        $arguments = '--window-smoke "{0}" "{1}" {2}' -f $workerPath, $fixture, $Stage
        $window = Start-Process -FilePath $appPath -ArgumentList $arguments -NoNewWindow -PassThru
        try {
            Write-Output "Started WinForms $Stage fixture process $($window.Id)."
            if (!$window.WaitForExit(60000)) { throw "The WinForms $Stage fixture timed out." }
            if ($window.ExitCode -ne 0) { throw "The WinForms $Stage fixture exited with code $($window.ExitCode)." }
        } finally {
            if (!$window.HasExited) {
                try { $window.Kill($true) } catch { if (!$window.HasExited) { throw } }
                if (!$window.WaitForExit(5000)) { throw "WinForms process $($window.Id) did not stop." }
            }
            $window.Dispose()
        }
    }
    if ($Stage -ne 'open') {
        $receipt = Join-Path $fixture 'context-verb-received.txt'
        if (Test-Path -LiteralPath $receipt) { throw 'The receiver ran before invoking the fixture context-menu verb.' }
        if ($Stage -eq 'explorer') {
            $item = Get-FixtureExplorerSelection
        } else {
            Write-Host "Checking a Windows Shell namespace verb. Interactive Explorer selection requires -Stage explorer."
            $shellFolder = $shell.NameSpace($folder)
            if ($null -eq $shellFolder) { throw "Windows Shell could not open the fixture namespace '$folder'." }
            $item = $shellFolder.ParseName([IO.Path]::GetFileName($source))
            if ($null -eq $item -or ![string]::Equals($item.Path, $source, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Windows Shell could not resolve the fixture item '$source'."
            }
        }
        Invoke-FixtureContextVerb $item
        $receiptDeadline = [Diagnostics.Stopwatch]::StartNew()
        while (!(Test-Path -LiteralPath $receipt) -and $receiptDeadline.Elapsed.TotalSeconds -lt 10) {
            Start-Sleep -Milliseconds 100
        }
        if (!(Test-Path -LiteralPath $receipt)) { throw 'The Windows Shell context-menu verb receiver timed out.' }
        $received = [IO.File]::ReadAllLines($receipt)
        if ($received.Length -ne 2 -or $received[0] -notmatch '^\d+$' -or
            ![string]::Equals($received[1], $source, [StringComparison]::Ordinal)) {
            throw "The Windows Shell context-menu verb receiver did not receive the exact path '$source'."
        }
        if (Test-Path -LiteralPath (Join-Path $fixture 'received.txt')) {
            throw 'The context-menu handoff unexpectedly ran the default Open handler.'
        }
        Write-Output "Windows Shell invoked '$verbLabel', process $($received[0]), for $($received[1])."
    }
} finally {
    try {
        try {
            if ($Stage -eq 'explorer' -and $null -ne $shell) {
                $handles = foreach ($candidate in Get-FixtureExplorerWindows) {
                    $handle = [IntPtr]$candidate.HWND
                    Write-Host "Closing fixture Explorer window $handle."
                    try { $null = $candidate.Quit() } catch { Write-Warning "Explorer window ${handle}: $_" }
                    $handle
                }
                $closeDeadline = [Diagnostics.Stopwatch]::StartNew()
                $leftovers = @($handles | Where-Object { [PairFinder.ShellFixture]::IsWindow($_) })
                while ($leftovers.Count -gt 0 -and $closeDeadline.Elapsed.TotalSeconds -lt 5) {
                    Start-Sleep -Milliseconds 100
                    $leftovers = @($leftovers | Where-Object { [PairFinder.ShellFixture]::IsWindow($_) })
                }
                if ($leftovers.Count -gt 0) { throw "Explorer windows $leftovers for '$folder' did not close." }
            }
        } finally {
            foreach ($path in $associationPaths) {
                if (Test-Path -LiteralPath $path) {
                    Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Continue
                }
            }
            $remaining = $associationPaths | Where-Object { Test-Path -LiteralPath $_ }
            if ($remaining) { throw "Could not remove fixture associations $remaining." }
        }
    } finally {
        [PairFinder.ShellFixture]::SHChangeNotify($associationChanged, 0, 0, 0)
        try {
            # Match the owned script even if the receiver failed before writing its PID.
            Get-CimInstance -ClassName Win32_Process -Filter "Name = '$hostName'" |
                Where-Object { $_.CommandLine -and $_.CommandLine.Contains('"' + $receiver + '"') } |
                ForEach-Object {
                    $process = Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue
                    if ($process) {
                        try {
                            Write-Output "Stopping $Stage receiver process $($process.Id)."
                            Stop-Process -InputObject $process -ErrorAction SilentlyContinue
                            if (!$process.WaitForExit(5000)) { throw "$Stage receiver process $($process.Id) did not stop." }
                        } finally {
                            $process.Dispose()
                        }
                    }
                }
        } finally {
            Remove-Item -LiteralPath $fixture -Recurse -Force
            if (Test-Path -LiteralPath $fixture) { throw "Could not remove fixture $fixture." }
        }
    }
}
