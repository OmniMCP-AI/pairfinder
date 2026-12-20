param(
    [Parameter(Mandatory)][string] $App,
    [Parameter(Mandatory)][string] $Worker
)

$ErrorActionPreference = 'Stop'
$appPath = (Resolve-Path -LiteralPath $App).Path
$workerPath = (Resolve-Path -LiteralPath $Worker).Path
$hostPath = (Get-Process -Id $PID).Path
$hostName = [IO.Path]::GetFileName($hostPath)
$id = [guid]::NewGuid().ToString('N')
$extension = ".pairfinder-$id"
$progId = "PairFinder.OpenFixture.$id"
$fixture = Join-Path $env:RUNNER_TEMP "pairfinder-open-$id"
$receiver = Join-Path $fixture 'Receive.ps1'
$associationPaths = @($extension, $progId) | ForEach-Object { "HKCU:\Software\Classes\$_" }
foreach ($name in $extension, $progId) {
    if (Test-Path -LiteralPath "Registry::HKEY_CLASSES_ROOT\$name") {
        throw "Fixture association already exists for $name."
    }
}

Add-Type -Namespace PairFinder -Name ShellAssociation -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("shell32.dll", ExactSpelling = true)]
public static extern void SHChangeNotify(int eventId, uint flags, IntPtr item1, IntPtr item2);
'@
$associationChanged = 0x08000000
$null = New-Item -ItemType Directory -Path $fixture
try {
    $folder = Join-Path $fixture 'open files'
    $null = New-Item -ItemType Directory -Path $folder
    Set-Content -LiteralPath (Join-Path $folder "caf$([char]0x00e9) notes [1]$extension") -Value 'PairFinder fixture'
    Set-Content -LiteralPath $receiver -Value @'
param([Parameter(Mandatory)][string] $Source)
$ErrorActionPreference = 'Stop'
$pending = Join-Path $PSScriptRoot 'received.tmp'
[IO.File]::WriteAllLines($pending, [string[]]@("$PID", $Source))
[IO.File]::Move($pending, (Join-Path $PSScriptRoot 'received.txt'))
'@
    $command = "$($associationPaths[1])\shell\open\command"
    $null = New-Item -Path $command -Force
    Set-Item -LiteralPath $command -Value ('"{0}" -NoProfile -NonInteractive -File "{1}" "%1"' -f $hostPath, $receiver)
    $null = New-Item -Path $associationPaths[0]
    Set-Item -LiteralPath $associationPaths[0] -Value $progId
    [PairFinder.ShellAssociation]::SHChangeNotify($associationChanged, 0, 0, 0)

    $arguments = '--window-smoke "{0}" "{1}" open' -f $workerPath, $fixture
    $window = Start-Process -FilePath $appPath -ArgumentList $arguments -NoNewWindow -PassThru
    try {
        Write-Output "Started WinForms Open fixture process $($window.Id)."
        if (!$window.WaitForExit(60000)) { throw 'The WinForms Open fixture timed out.' }
        if ($window.ExitCode -ne 0) { throw "The WinForms Open fixture exited with code $($window.ExitCode)." }
    } finally {
        if (!$window.HasExited) {
            try { $window.Kill($true) } catch { if (!$window.HasExited) { throw } }
            if (!$window.WaitForExit(5000)) { throw "WinForms process $($window.Id) did not stop." }
        }
        $window.Dispose()
    }
} finally {
    try {
        foreach ($path in $associationPaths) {
            if (Test-Path -LiteralPath $path) {
                Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Continue
            }
        }
        $remaining = $associationPaths | Where-Object { Test-Path -LiteralPath $_ }
        if ($remaining) { throw "Could not remove fixture associations $remaining." }
    } finally {
        [PairFinder.ShellAssociation]::SHChangeNotify($associationChanged, 0, 0, 0)
        try {
            # Match the owned script even if the receiver failed before writing its PID.
            Get-CimInstance -ClassName Win32_Process -Filter "Name = '$hostName'" |
                Where-Object { $_.CommandLine -and $_.CommandLine.Contains('"' + $receiver + '"') } |
                ForEach-Object {
                    $process = Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue
                    if ($process) {
                        try {
                            Write-Output "Stopping Open receiver process $($process.Id)."
                            Stop-Process -InputObject $process -ErrorAction SilentlyContinue
                            if (!$process.WaitForExit(5000)) { throw "Open receiver process $($process.Id) did not stop." }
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
