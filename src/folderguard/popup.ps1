param(
    [Parameter(Mandatory = $true)]
    [string]$MessageBase64,
    [string]$Title = 'FsGuard 递归删除拦截',
    [int]$TimeoutMs = 60000,
    [string]$TargetPath = '',
    [string]$FsGuardScript = ''
)

try {
    if ($TimeoutMs -lt 500) { $TimeoutMs = 500 }
    if ($TimeoutMs -gt 300000) { $TimeoutMs = 300000 }

    if ([string]::IsNullOrWhiteSpace($FsGuardScript)) {
        if ($env:FOLDERGUARD_DATA_DIR) {
            $FsGuardScript = Join-Path $env:FOLDERGUARD_DATA_DIR 'fs-guard.ps1'
        } else {
            $parentDir = Split-Path $PSScriptRoot -Parent
            $cand = Join-Path $parentDir 'FolderGuard\fs-guard.ps1'
            if (Test-Path -LiteralPath $cand) {
                $FsGuardScript = $cand
            } else {
                $FsGuardScript = Join-Path $PSScriptRoot 'fs-guard.ps1'
            }
        }
    }

    $bytes = [System.Convert]::FromBase64String($MessageBase64)
    $msg = [System.Text.Encoding]::UTF8.GetString($bytes)

    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    Add-Type -AssemblyName System.Drawing -ErrorAction Stop
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $candidates = New-Object System.Collections.Generic.List[PSObject]
    if (-not [string]::IsNullOrWhiteSpace($TargetPath)) {
        try {
            $cur = [System.IO.Path]::GetFullPath($TargetPath.Trim()).TrimEnd('\', '/')
            $root = [System.IO.Path]::GetPathRoot($cur).TrimEnd('\', '/')
            for ($lvl = 1; $lvl -le 5; $lvl++) {
                $parent = [System.IO.Path]::GetDirectoryName($cur)
                if ([string]::IsNullOrWhiteSpace($parent)) { break }
                $pNorm = $parent.TrimEnd('\', '/')
                if ($pNorm.Equals($root, [System.StringComparison]::OrdinalIgnoreCase)) { break }
                $candidates.Add([PSCustomObject]@{
                    Label = "上 $lvl 级: $parent"
                    Path  = $parent
                })
                $cur = $parent
            }
        } catch {}
    }
    $candidates.Add([PSCustomObject]@{
        Label = '(不加临时止损锚点)'
        Path  = ''
    })

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.Width = 560
    $form.Height = 360
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true
    $form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)

    $txtMsg = New-Object System.Windows.Forms.TextBox
    $txtMsg.Multiline = $true
    $txtMsg.ReadOnly = $true
    $txtMsg.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $txtMsg.BackColor = $form.BackColor
    $txtMsg.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
    $txtMsg.Text = ($msg -replace "`r?`n", "`r`n")
    $txtMsg.Left = 18
    $txtMsg.Top = 14
    $txtMsg.Width = 510
    $txtMsg.Height = 148
    $txtMsg.TabStop = $false
    $form.Controls.Add($txtMsg)

    $lblAnchor = New-Object System.Windows.Forms.Label
    $lblAnchor.Text = '临时止损锚点（防向上越级删除，删完自动释放句柄）:'
    $lblAnchor.Left = 18
    $lblAnchor.Top = 170
    $lblAnchor.Width = 510
    $lblAnchor.Height = 20
    $form.Controls.Add($lblAnchor)

    $cmbAnchor = New-Object System.Windows.Forms.ComboBox
    $cmbAnchor.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $cmbAnchor.Left = 18
    $cmbAnchor.Top = 194
    $cmbAnchor.Width = 510
    foreach ($c in $candidates) {
        [void]$cmbAnchor.Items.Add($c.Label)
    }
    $cmbAnchor.SelectedIndex = 0
    $form.Controls.Add($cmbAnchor)

    $chkTrust = New-Object System.Windows.Forms.CheckBox
    $chkTrust.Text = '同时将所选止损目录加入信任区（后续删其子目录免弹窗，并挂载防向上句柄）'
    $chkTrust.Left = 18
    $chkTrust.Top = 228
    $chkTrust.Width = 510
    $chkTrust.Height = 24
    $chkTrust.Enabled = (-not [string]::IsNullOrWhiteSpace($candidates[0].Path))
    $form.Controls.Add($chkTrust)

    $cmbAnchor.Add_SelectedIndexChanged({
        $idx = $cmbAnchor.SelectedIndex
        if ($idx -ge 0 -and $idx -lt $candidates.Count -and -not [string]::IsNullOrWhiteSpace($candidates[$idx].Path)) {
            $chkTrust.Enabled = $true
        } else {
            $chkTrust.Checked = $false
            $chkTrust.Enabled = $false
        }
    })

    $btnAllow = New-Object System.Windows.Forms.Button
    $btnAllow.Text = '是 / 允许删除(&Y)'
    $btnAllow.Left = 290
    $btnAllow.Top = 268
    $btnAllow.Width = 115
    $btnAllow.Height = 32
    $btnAllow.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btnAllow)

    $remainSec = [Math]::Ceiling($TimeoutMs / 1000.0)
    $btnDeny = New-Object System.Windows.Forms.Button
    $btnDeny.Text = "否 / 拒绝 (${remainSec}s)"
    $btnDeny.Left = 413
    $btnDeny.Top = 268
    $btnDeny.Width = 115
    $btnDeny.Height = 32
    $btnDeny.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($btnDeny)

    $form.AcceptButton = $btnAllow
    $form.CancelButton = $btnDeny

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 500
    $timer.Add_Tick({
        $remMs = $TimeoutMs - $sw.ElapsedMilliseconds
        if ($remMs -le 0) {
            $timer.Stop()
            $form.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
            $form.Close()
        } else {
            $s = [Math]::Ceiling($remMs / 1000.0)
            $btnDeny.Text = "否 / 拒绝 (${s}s)"
        }
    })

    $form.Add_Shown({
        $form.Activate()
        $btnDeny.Focus()
        $timer.Start()
    })

    $dr = $form.ShowDialog()
    $timer.Stop()
    $timer.Dispose()

    if ($dr -eq [System.Windows.Forms.DialogResult]::OK) {
        $idx = $cmbAnchor.SelectedIndex
        $anchorPath = ''
        if ($idx -ge 0 -and $idx -lt $candidates.Count) {
            $anchorPath = [string]$candidates[$idx].Path
        }
        $trustedAdded = $false
        if ($chkTrust.Checked -and -not [string]::IsNullOrWhiteSpace($anchorPath) -and (Test-Path -LiteralPath $FsGuardScript)) {
            try {
                & $FsGuardScript trust $anchorPath *> $null
                if ($LASTEXITCODE -eq 0) { $trustedAdded = $true }
            } catch {}
        }
        $resultObj = [PSCustomObject]@{
            allowed      = $true
            anchorPath   = $anchorPath
            trustedAdded = $trustedAdded
        }
        $jsonLine = $resultObj | ConvertTo-Json -Compress
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        [Console]::Out.WriteLine("FSGUARD_POPUP_RESULT:$jsonLine")
        [Console]::Out.Flush()
        exit 0
    }
    exit 2
} catch {
    [Console]::Error.WriteLine("[FsGuard popup.ps1] $($_.Exception.Message)")
    exit 1
}
