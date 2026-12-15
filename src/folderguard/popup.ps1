param(
    [Parameter(Mandatory = $true)]
    [string]$MessageBase64,
    [string]$Title = 'FsGuard 递归删除拦截',
    [int]$TimeoutMs = 60000
)

try {
    if ($TimeoutMs -lt 500) { $TimeoutMs = 500 }
    if ($TimeoutMs -gt 300000) { $TimeoutMs = 300000 }

    $bytes = [System.Convert]::FromBase64String($MessageBase64)
    $msg = [System.Text.Encoding]::UTF8.GetString($bytes)

    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class FsGuardMsgBox {
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern int MessageBoxTimeoutW(IntPtr hwnd, string text, string caption, uint type, ushort wLanguageId, int milliseconds);
}
'@ -ErrorAction Stop

    # 0x50134 = MB_YESNO (0x4) | MB_ICONWARNING (0x30) | MB_DEFBUTTON2 (0x100) | MB_SYSTEMMODAL (0x1000) | MB_SETFOREGROUND (0x10000) | MB_TOPMOST (0x40000)
    $res = [FsGuardMsgBox]::MessageBoxTimeoutW([IntPtr]::Zero, $msg, $Title, [uint32]0x50134, [uint16]0, $TimeoutMs)
    if ($res -eq 6) {
        exit 0
    }
    exit 2
} catch {
    [Console]::Error.WriteLine("[FsGuard popup.ps1] $($_.Exception.Message)")
    exit 1
}
