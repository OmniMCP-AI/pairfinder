$ErrorActionPreference = 'Stop'

$sendTo = [Environment]::GetFolderPath([Environment+SpecialFolder]::SendTo)
if (!$sendTo -or ![IO.Directory]::Exists($sendTo)) {
    throw 'Windows did not resolve an existing Send To folder for this account.'
}

$hostPath = (Get-Process -Id $PID).Path
$hostName = [IO.Path]::GetFileName($hostPath)
$id = [guid]::NewGuid().ToString('N')
$tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$fixture = Join-Path $tempRoot "pairfinder-send-to-$id"
$source = Join-Path $fixture "caf$([char]0x00e9) notes [1].txt"
$receiver = Join-Path $fixture 'Receive Send To.ps1'
$receipt = Join-Path $fixture 'received.txt'
$shortcutName = "PairFinder Send To $id.lnk"
$stagedShortcut = Join-Path $fixture $shortcutName
$installedShortcut = Join-Path $sendTo $shortcutName
$shortcutInstalled = $false
$null = New-Item -ItemType Directory -Path $fixture

try {
    Set-Content -LiteralPath $source -Value 'PairFinder Send To fixture'
    Set-Content -LiteralPath $receiver -Value @'
$ErrorActionPreference = 'Stop'
if ($args.Count -ne 1) { throw "Expected one Send To path, received $($args.Count)." }
$pending = Join-Path $PSScriptRoot 'received.tmp'
[IO.File]::WriteAllLines($pending, [string[]]@("$PID", $args[0]))
[IO.File]::Move($pending, (Join-Path $PSScriptRoot 'received.txt'))
'@

    $wsh = New-Object -ComObject WScript.Shell
    $shortcut = $wsh.CreateShortcut($stagedShortcut)
    $shortcut.TargetPath = $hostPath
    $shortcut.Arguments = '-NoProfile -NonInteractive -File "{0}"' -f $receiver
    $shortcut.WorkingDirectory = $fixture
    $shortcut.WindowStyle = 7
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
    while (![IO.File]::Exists($receipt) -and $deadline.Elapsed.TotalSeconds -lt 10) {
        Start-Sleep -Milliseconds 100
    }
    if (![IO.File]::Exists($receipt)) { throw "The Send To shortcut receiver timed out for '$source'." }
    $received = [IO.File]::ReadAllLines($receipt)
    if ($received.Length -ne 2 -or $received[0] -notmatch '^\d+$' -or
        ![string]::Equals($received[1], $source, [StringComparison]::Ordinal)) {
        throw "Expected the exact Send To path '$source'. Receiver wrote: $($received -join ' | ')"
    }
    if (![IO.File]::Exists($source)) { throw "The Send To handoff removed its source '$source'." }
    Write-Output "Windows Shell dropped '$($received[1])' on the Send To shortcut. Receiver process $($received[0]) acknowledged the exact path."
} finally {
    try {
        if ($shortcutInstalled) {
            [IO.File]::Delete($installedShortcut)
            if (Test-Path -LiteralPath $installedShortcut) { throw "Could not remove fixture shortcut '$installedShortcut'." }
        }
    } finally {
        try {
            # Match the unique script path even if the receiver failed before acknowledging it.
            Get-CimInstance -ClassName Win32_Process -Filter "Name = '$hostName'" |
                Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($receiver, [StringComparison]::OrdinalIgnoreCase) -ge 0 } |
                ForEach-Object {
                    $process = Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue
                    if ($process) {
                        try {
                            Write-Output "Stopping Send To receiver process $($process.Id)."
                            Stop-Process -InputObject $process -ErrorAction SilentlyContinue
                            if (!$process.WaitForExit(5000)) { throw "Send To receiver process $($process.Id) did not stop." }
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
