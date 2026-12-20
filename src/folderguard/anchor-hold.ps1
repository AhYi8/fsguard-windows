param(
    [Parameter(Mandatory = $true)]
    [string]$Path,
    [string]$ReadyFile = '',
    [string]$HoldFile = ''
)

$ErrorActionPreference = 'Stop'

try {
    $fullPath = [System.IO.Path]::GetFullPath($Path.Trim()).TrimEnd('\', '/')
    if (-not (Test-Path -LiteralPath $fullPath -PathType Container)) {
        [Console]::Error.WriteLine("[FsGuard anchor-hold] Directory does not exist: $fullPath")
        exit 1
    }

    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class FsGuardAnchorNative {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateFileW(
        string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition,
        uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool CloseHandle(IntPtr hObject);

    public static IntPtr OpenDirNoDelete(string path) {
        return CreateFileW(path, 0x80000000u, 3u, IntPtr.Zero, 3u, 0x02000000u, IntPtr.Zero);
    }
}
"@ -ErrorAction Stop

    $h = [FsGuardAnchorNative]::OpenDirNoDelete($fullPath)
    if ($h -eq [IntPtr]::Zero -or $h -eq [IntPtr](-1)) {
        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        [Console]::Error.WriteLine("[FsGuard anchor-hold] Failed to open handle on $fullPath (Win32=$err)")
        exit 1
    }

    try {
        if (-not [string]::IsNullOrWhiteSpace($ReadyFile)) {
            [System.IO.File]::WriteAllText($ReadyFile, 'LOCKED')
        }
        [Console]::Out.WriteLine('LOCKED')
        [Console]::Out.Flush()
        if (-not [string]::IsNullOrWhiteSpace($HoldFile)) {
            $swHold = [System.Diagnostics.Stopwatch]::StartNew()
            while ((Test-Path -LiteralPath $HoldFile) -and ($swHold.Elapsed.TotalSeconds -lt 1800)) {
                Start-Sleep -Milliseconds 50
            }
        } else {
            [void][Console]::In.ReadLine()
        }
    } finally {
        [void][FsGuardAnchorNative]::CloseHandle($h)
    }
    exit 0
} catch {
    [Console]::Error.WriteLine("[FsGuard anchor-hold] $($_.Exception.Message)")
    exit 1
}
