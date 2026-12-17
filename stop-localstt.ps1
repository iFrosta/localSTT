# Stops every LocalSTT process started from this folder: the native executables and,
# for the Python rollback, an interpreter running localstt.main.
$ErrorActionPreference = "Continue"
. (Join-Path $PSScriptRoot "_env.ps1")

$root = Get-LocalSttRoot
$native = @()
try {
    $native = @((Get-LocalSttNative), (Get-LocalSttNative -Console))
} catch {
    # Nothing built here yet; a Python instance may still be running.
}
Get-CimInstance Win32_Process |
    Where-Object {
        ($_.ExecutablePath -and $native -contains $_.ExecutablePath) -or
        # A LocalSTT started as administrator hides its path from a non-elevated shell.
        ((-not $_.ExecutablePath) -and ($_.Name -in @("LocalSTT.exe", "localstt-cli.exe"))) -or
        (($_.Name -in @("python.exe", "pythonw.exe")) -and
         ($_.CommandLine -like "*localstt.main*" -or $_.CommandLine -like "*$root*"))
    } |
    Sort-Object ProcessId -Unique |
    ForEach-Object {
        try {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction Stop
            # Stop-Process returns before Windows releases the executable; wait, so that copying a new
            # LocalSTT.exe over it right after this script does not fail with "used by another process".
            Wait-Process -Id $_.ProcessId -Timeout 15 -ErrorAction SilentlyContinue
            "Stopped LocalSTT process $($_.ProcessId)"
        } catch {
            if (Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue) {
                "Could not stop LocalSTT process $($_.ProcessId): it was probably started as administrator. Run this script from an administrator PowerShell."
            } else {
                "LocalSTT process $($_.ProcessId) was already stopped"
            }
        }
    }

# Windows releases the executable file a moment after the process is gone (antivirus scans on close),
# so copying a new build right after this script could still fail with "used by another process".
# Wait until each executable can be opened for writing, up to 15 seconds.
foreach ($exe in $native) {
    if (-not (Test-Path $exe)) { continue }
    $deadline = (Get-Date).AddSeconds(15)
    while ($true) {
        try {
            [System.IO.File]::Open($exe, "Open", "ReadWrite", "None").Dispose()
            break
        } catch {
            if ((Get-Date) -ge $deadline) {
                "$exe is still in use; wait a moment before replacing it"
                break
            }
            Start-Sleep -Milliseconds 250
        }
    }
}
