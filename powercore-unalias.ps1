<#
.SYNOPSIS
    powercore-unalias - binds PowerShell aliases/functions that shadow real executables
    to those exact executables.

.DESCRIPTION
    - Windows PowerShell 5.1 and PowerShell 7+.
    - Packs of shadowed commands:
        Coreutils : ls, cat, cp, rm, mkdir, ... -> Microsoft Coreutils for Windows
        Network   : curl, wget (Windows PowerShell 5.1 only) -> curl.exe / wget.exe found in PATH
    - Startup check: if Coreutils for Windows is not installed, offers to install it
      (winget install --id Microsoft.Coreutils). The Network pack works without it.
    - Edits the profile of the shell it is launched from; optionally the other shell's profile.
    - Writes one block, between "# >>> powercore-unalias >>>" and "# <<< powercore-unalias <<<":
      a table folder -> command names, and a loop that removes each alias/function and binds the
      name to the exact <folder>\<name>.exe. No dependency on PATH order or on PATH at all;
      a missing exe is skipped (the PowerShell alias stays in place). In Windows PowerShell 5.1
      the block also sets $OutputEncoding to UTF-8, so text piped to native programs is not
      reduced to ASCII.
    - The block is read back by parsing it (never by running it): hand edits to the table survive.
    - The rest of the profile is untouched. Encoding and line endings are preserved.
      A backup is written before every change (last 3 kept).
    - Shadowed commands are detected in a clean child shell (-NoProfile), so the list
      does not depend on what the profile already changed in the current session.
    - No administrator rights required (the Coreutils installer itself asks for UAC).

.EXAMPLE
    irm https://raw.githubusercontent.com/baso/powercore-unalias/main/powercore-unalias.ps1 | iex
#>
param([switch]$NoGui)

$script:CuName = 'powercore-unalias'
$script:CuBegin = '# >>> powercore-unalias >>>'
$script:CuEnd = '# <<< powercore-unalias <<<'
$script:CuNameRe = '^[A-Za-z0-9_\-]+$'
$script:CuState = @{}

# Packs, in display order. Coreutils names come from the installed Coreutils (see Get-CuCoreutils);
# the other packs have a fixed name list and bind to the <name>.exe found in PATH.
$script:CuPacks = @(
    [pscustomobject]@{ Id = 'Coreutils'; Desc = 'Microsoft Coreutils for Windows'; Names = @() },
    [pscustomobject]@{ Id = 'Network'; Desc = 'aliases of Invoke-WebRequest, Windows PowerShell 5.1 only'; Names = @('curl', 'wget') }
)

function Get-CuPack {
    # Pack id of a command name. Anything not listed in a fixed pack belongs to Coreutils.
    param([string]$Name)
    foreach ($p in $script:CuPacks) { if (@($p.Names) -contains $Name) { return $p.Id } }
    return 'Coreutils'
}

function Get-CuPackNames {
    # Names of all fixed (non-Coreutils) packs.
    $n = @()
    foreach ($p in $script:CuPacks) { $n += @($p.Names) }
    return $n
}

# =====================================================================
#  PROFILE: read, build new text, write safely
# =====================================================================

function Get-CuAnsiEncoding {
    try { [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance) } catch { }
    try { return [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage) }
    catch { return [System.Text.Encoding]::GetEncoding(28591) }
}

function Read-CuProfile {
    # Reads the file preserving encoding, BOM and line-ending style.
    param([string]$Path)
    $info = [pscustomobject]@{
        Path = $Path; Exists = $false; ReadOnly = $false
        Enc = (New-Object System.Text.UTF8Encoding($false))
        Bom = [byte[]]@(0xEF, 0xBB, 0xBF)
        EncName = 'UTF-8 with BOM (new file)'
        Text = ''; Eol = "`r`n"
    }
    if (-not (Test-Path -LiteralPath $Path)) { return $info }

    $fi = Get-Item -LiteralPath $Path
    $info.Exists = $true
    $info.ReadOnly = $fi.IsReadOnly
    $b = [System.IO.File]::ReadAllBytes($Path)
    $skip = 0
    if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) {
        $info.Bom = [byte[]]@(0xEF, 0xBB, 0xBF); $skip = 3
        $info.EncName = 'UTF-8 with BOM'
    }
    elseif ($b.Length -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) {
        $info.Enc = New-Object System.Text.UnicodeEncoding($false, $false)
        $info.Bom = [byte[]]@(0xFF, 0xFE); $skip = 2
        $info.EncName = 'UTF-16 LE with BOM'
    }
    elseif ($b.Length -ge 2 -and $b[0] -eq 0xFE -and $b[1] -eq 0xFF) {
        $info.Enc = New-Object System.Text.UnicodeEncoding($true, $false)
        $info.Bom = [byte[]]@(0xFE, 0xFF); $skip = 2
        $info.EncName = 'UTF-16 BE with BOM'
    }
    else {
        $info.Bom = [byte[]]@()
        try {
            $strict = New-Object System.Text.UTF8Encoding($false, $true)
            $null = $strict.GetString($b)
            $info.EncName = 'UTF-8 without BOM'
        }
        catch {
            $info.Enc = Get-CuAnsiEncoding
            $info.EncName = 'ANSI'
        }
    }
    $info.Text = $info.Enc.GetString($b, $skip, $b.Length - $skip)
    $crlf = [regex]::Matches($info.Text, "`r`n").Count
    $lf = [regex]::Matches($info.Text, "(?<!`r)`n").Count
    if ($lf -gt $crlf) { $info.Eol = "`n" }
    return $info
}

function ConvertTo-CuQuoted {
    # Single-quoted PowerShell string literal.
    param([string]$Value)
    if ($Value -match "[`r`n]") { throw ('unsupported path (contains a newline): ' + $Value) }
    return ("'" + $Value.Replace("'", "''") + "'")
}

function Split-CuLines {
    # Lines with their line endings, so that joining them gives back the exact text.
    param([string]$Text)
    if ($Text -eq '') { return @() }
    return @([regex]::Split($Text, '(?<=\n)') | Where-Object { $_ -ne '' })
}

function Find-CuBlock {
    # Locates the block in the profile lines. Returns $null if there is none.
    # Throws if the markers are not exactly one begin followed by one end.
    param([string[]]$Lines)
    $begin = @(); $end = @()
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $t = $Lines[$i].Trim()
        if ($t -ieq $script:CuBegin) { $begin += $i }
        elseif ($t -ieq $script:CuEnd) { $end += $i }
    }
    if ($begin.Count -eq 0 -and $end.Count -eq 0) { return $null }
    if ($begin.Count -ne 1 -or $end.Count -ne 1 -or $begin[0] -gt $end[0]) {
        throw ('the ' + $script:CuName + ' block in the profile is damaged (markers missing, repeated or out of order): fix it by hand')
    }
    return [pscustomobject]@{ First = $begin[0]; Last = $end[0] }
}

function Get-CuMarked {
    # Commands listed in the block: Name, Exe (<folder>\<name>.exe). The block is parsed, not run:
    # every string key of the table is a folder, every string in its value is a command name.
    param([string]$Text)
    $lines = Split-CuLines $Text
    $b = Find-CuBlock $lines
    if (-not $b) { return @() }
    $body = ''
    if ($b.Last -gt $b.First + 1) { $body = ($lines[($b.First + 1)..($b.Last - 1)]) -join '' }
    $tok = $null; $err = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($body, [ref]$tok, [ref]$err)
    $res = New-Object System.Collections.ArrayList
    $tables = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true)
    foreach ($ht in $tables) {
        foreach ($pair in $ht.KeyValuePairs) {
            if ($pair.Item1 -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { continue }
            $dir = [string]$pair.Item1.Value
            $strings = $pair.Item2.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)
            foreach ($s in $strings) {
                $name = [string]$s.Value
                if ($name -notmatch $script:CuNameRe) { continue }
                [void]$res.Add([pscustomobject]@{ Kind = 'Alias'; Name = $name; Exe = (Join-Path $dir ($name + '.exe')) })
            }
        }
    }
    return $res.ToArray()
}

function New-CuBlock {
    # Block lines (without line endings) for the selected commands. Selected items need Name, Exe;
    # Exe must be <folder>\<Name>.exe. Commands are grouped by folder, in pack order.
    param($Selected)
    $order = @{}
    for ($i = 0; $i -lt $script:CuPacks.Count; $i++) { $order[$script:CuPacks[$i].Id] = $i }
    $groups = [ordered]@{}
    $sorted = @($Selected | Sort-Object @{ Expression = { $order[(Get-CuPack $_.Name)] } }, @{ Expression = { $_.Name } })
    foreach ($s in $sorted) {
        if ($s.Name -notmatch $script:CuNameRe -or -not $s.Exe) { continue }
        if ([System.IO.Path]::GetFileName($s.Exe) -ine ($s.Name + '.exe')) { continue }
        $dir = Split-Path -Parent $s.Exe
        if (-not $groups.Contains($dir)) { $groups[$dir] = New-Object System.Collections.ArrayList }
        if (-not ($groups[$dir] -contains $s.Name)) { [void]$groups[$dir].Add($s.Name) }
    }
    if ($groups.Count -eq 0) { return @() }

    $width = 0
    foreach ($k in $groups.Keys) { $q = ConvertTo-CuQuoted $k; if ($q.Length -gt $width) { $width = $q.Length } }
    $l = New-Object System.Collections.ArrayList
    [void]$l.Add($script:CuBegin)
    [void]$l.Add('# Written by powercore-unalias. The table can be edited by hand; the rest is rewritten on every Apply.')
    [void]$l.Add('$__pcu = [ordered]@{')
    foreach ($k in $groups.Keys) {
        $names = (@($groups[$k]) | ForEach-Object { "'" + $_ + "'" }) -join ', '
        [void]$l.Add('    ' + (ConvertTo-CuQuoted $k).PadRight($width) + ' = ' + $names)
    }
    [void]$l.Add('}')
    [void]$l.Add('foreach ($__pcuDir in $__pcu.Keys) {')
    [void]$l.Add('    foreach ($__pcuName in $__pcu[$__pcuDir]) {')
    [void]$l.Add('        $__pcuExe = Join-Path $__pcuDir "$__pcuName.exe"')
    [void]$l.Add('        if (Test-Path -LiteralPath $__pcuExe) {')
    [void]$l.Add('            Remove-Item "Alias:$__pcuName", "Function:$__pcuName" -Force -ErrorAction SilentlyContinue')
    [void]$l.Add('            Set-Alias -Name $__pcuName -Value $__pcuExe')
    [void]$l.Add('        }')
    [void]$l.Add('    }')
    [void]$l.Add('}')
    [void]$l.Add('# Windows PowerShell 5.1 sends piped text to native programs as ASCII: use UTF-8 instead.')
    [void]$l.Add('if ($PSVersionTable.PSEdition -eq ''Desktop'') { $OutputEncoding = New-Object System.Text.UTF8Encoding($false) }')
    [void]$l.Add('Remove-Variable __pcu, __pcuDir, __pcuName, __pcuExe -ErrorAction SilentlyContinue')
    [void]$l.Add($script:CuEnd)
    return $l.ToArray()
}

function Build-CuText {
    # Replaces the block in place, appends it at the end if there is none, or removes it if
    # nothing is selected. Everything else in the file stays byte-identical.
    param([string]$Text, $Selected, [string]$Eol)
    $lines = @(Split-CuLines $Text)
    $b = Find-CuBlock $lines
    $block = @(New-CuBlock $Selected | ForEach-Object { $_ + $Eol })

    $out = New-Object System.Collections.ArrayList
    if ($b) {
        $stop = $b.First
        # Without a block, also drop the blank line that separated it from the rest.
        if ($block.Count -eq 0 -and $stop -gt 0 -and $lines[$stop - 1].Trim() -eq '') { $stop-- }
        for ($i = 0; $i -lt $stop; $i++) { [void]$out.Add($lines[$i]) }
        foreach ($n in $block) { [void]$out.Add($n) }
        for ($i = $b.Last + 1; $i -lt $lines.Count; $i++) { [void]$out.Add($lines[$i]) }
        if ($block.Count -gt 0 -and $b.Last -eq $lines.Count - 1 -and -not $lines[$b.Last].EndsWith("`n")) {
            # The end marker was the last line without a line ending: keep it that way.
            $out[$out.Count - 1] = ([string]$out[$out.Count - 1]).TrimEnd("`r", "`n")
        }
        return (($out.ToArray()) -join '')
    }
    if ($block.Count -eq 0) { return $Text }
    foreach ($x in $lines) { [void]$out.Add($x) }
    if ($out.Count -gt 0) {
        $li = $out.Count - 1
        $last = [string]$out[$li]
        if (-not $last.EndsWith("`n")) { $out[$li] = $last + $Eol; $last = $last + $Eol }
        if ($last.Trim() -ne '') { [void]$out.Add($Eol) }
    }
    foreach ($n in $block) { [void]$out.Add($n) }
    return (($out.ToArray()) -join '')
}

function Save-CuProfile {
    # Syntax check, backup, temp file, replace, verify.
    param($Info, [string]$NewText)
    $result = [pscustomobject]@{ Path = $Info.Path; Changed = $false; Backup = ''; Message = '' }
    if ($NewText -ceq $Info.Text) { $result.Message = 'no change'; return $result }
    if ($Info.ReadOnly) { throw 'file is read-only' }

    $tok = $null; $e1 = $null; $e2 = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($Info.Text, [ref]$tok, [ref]$e1)
    [void][System.Management.Automation.Language.Parser]::ParseInput($NewText, [ref]$tok, [ref]$e2)
    if (@($e2).Count -gt @($e1).Count) { throw 'new content would have syntax errors: nothing written' }

    $body = $Info.Enc.GetBytes($NewText)
    $all = New-Object byte[] ($Info.Bom.Length + $body.Length)
    [Array]::Copy($Info.Bom, 0, $all, 0, $Info.Bom.Length)
    [Array]::Copy($body, 0, $all, $Info.Bom.Length, $body.Length)

    $dir = Split-Path -Parent $Info.Path
    $leaf = Split-Path -Leaf $Info.Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $bak = ''
    if ($Info.Exists) {
        $bak = $Info.Path + '.powercore-unalias_' + (Get-Date).ToString('yyyyMMdd_HHmmss') + '.bak'
        Copy-Item -LiteralPath $Info.Path -Destination $bak -Force
        # Keep the last 3.
        $baks = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like ($leaf + '.powercore-unalias_*.bak') })
        # Sort by the timestamp in the name: Copy-Item keeps the profile's LastWriteTime on the copy.
        $old = @($baks | Sort-Object { $_.Name.Substring($_.Name.Length - 19, 15) } -Descending | Select-Object -Skip 3)
        foreach ($o in $old) { Remove-Item -LiteralPath $o.FullName -Force -ErrorAction SilentlyContinue }
    }

    $tmp = $Info.Path + '.powercore-unalias.tmp'
    [System.IO.File]::WriteAllBytes($tmp, $all)
    try {
        if ($Info.Exists) { [System.IO.File]::Replace($tmp, $Info.Path, $null) }
        else { [System.IO.File]::Move($tmp, $Info.Path) }
    }
    catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        [System.IO.File]::WriteAllBytes($Info.Path, $all)
    }

    $check = [System.IO.File]::ReadAllBytes($Info.Path)
    if ([Convert]::ToBase64String($check) -cne [Convert]::ToBase64String($all)) {
        if ($bak) { Copy-Item -LiteralPath $bak -Destination $Info.Path -Force }
        throw 'write verification failed: backup restored'
    }
    $result.Changed = $true
    $result.Backup = $bak
    $result.Message = 'updated'
    return $result
}

function Test-CuProfileAccess {
    # Returns '' if the profile can be written, otherwise the reason.
    param([string]$Path)
    try {
        if (Test-Path -LiteralPath $Path) {
            if ((Get-Item -LiteralPath $Path).IsReadOnly) { return 'read-only file' }
            $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::ReadWrite)
            $fs.Close()
            return ''
        }
        $dir = Split-Path -Parent $Path
        while ($dir -and -not (Test-Path -LiteralPath $dir)) { $dir = Split-Path -Parent $dir }
        if (-not $dir) { return 'folder not reachable' }
        $probe = Join-Path $dir ('.cu_' + [guid]::NewGuid().ToString('N') + '.tmp')
        [System.IO.File]::WriteAllText($probe, 'x')
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        return ''
    }
    catch { return $_.Exception.Message }
}

# =====================================================================
#  DETECTION: shells, Coreutils, shadowed commands
# =====================================================================

function Find-CuPwsh {
    # PowerShell 7: PATH first, then the standard install dirs (MSI) and the Store alias.
    # Returns '' if not found (it can still exist elsewhere, e.g. zip install without PATH).
    $cmd = Get-Command pwsh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return [string]$cmd.Source }
    if ($env:ProgramFiles) {
        $root = Join-Path $env:ProgramFiles 'PowerShell'
        if (Test-Path -LiteralPath $root) {
            $dirs = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object @{ Expression = { $_.Name -match '^\d+$' }; Descending = $true }, @{ Expression = { $_.Name }; Descending = $true })
            foreach ($d in $dirs) {
                $c = Join-Path $d.FullName 'pwsh.exe'
                if (Test-Path -LiteralPath $c) { return $c }
            }
        }
    }
    if ($env:LOCALAPPDATA) {
        $c = Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Microsoft') 'WindowsApps') 'pwsh.exe'
        if (Test-Path -LiteralPath $c) { return $c }
    }
    return ''
}

function Get-CuContext {
    $isCore = ($PSVersionTable.PSEdition -eq 'Core')
    $curDir = Split-Path -Parent $PROFILE.CurrentUserCurrentHost
    $curPath = Join-Path $curDir 'Microsoft.PowerShell_profile.ps1'
    $parent = Split-Path -Parent $curDir
    $curExe = [string](Get-Process -Id $PID).Path
    $otherExe = ''
    if ($isCore) {
        $curLabel = 'PowerShell ' + $PSVersionTable.PSVersion.Major + ' (current)'
        $otherLabel = 'Windows PowerShell 5.1'
        $otherPath = Join-Path (Join-Path $parent 'WindowsPowerShell') 'Microsoft.PowerShell_profile.ps1'
        if ($env:SystemRoot) {
            $c = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            if (Test-Path -LiteralPath $c) { $otherExe = $c }
        }
    }
    else {
        $curLabel = 'Windows PowerShell 5.1 (current)'
        $otherLabel = 'PowerShell 7'
        $otherPath = Join-Path (Join-Path $parent 'PowerShell') 'Microsoft.PowerShell_profile.ps1'
        $otherExe = Find-CuPwsh
    }
    $avail = [bool]$otherExe
    $reason = ''
    if (-not $avail) { $reason = 'not found' }
    return [pscustomobject]@{
        Current = [pscustomobject]@{ Label = $curLabel; Path = $curPath; Exe = $curExe; Available = $true; Reason = '' }
        Other = [pscustomobject]@{ Label = $otherLabel; Path = $otherPath; Exe = $otherExe; Available = $avail; Reason = $reason }
    }
}

function Invoke-CuQuick {
    # Runs a program with timeout and closed stdin. Returns the output text or $null.
    param([string]$File, [string[]]$Arguments = @(), [int]$TimeoutSec = 10)
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $File
        $psi.Arguments = ($Arguments -join ' ')
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.RedirectStandardInput = $true
        $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $p.StandardInput.Close()
        $o = $p.StandardOutput.ReadToEndAsync()
        $null = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($TimeoutSec * 1000)) { try { $p.Kill() } catch { }; return $null }
        $p.WaitForExit()
        if ($p.ExitCode -ne 0) { return $null }
        return [string]$o.Result
    }
    catch { return $null }
}

function Find-CuManager {
    # Locates coreutils-manager.exe: PATH, default install dir, then the uninstall registry
    # (covers custom install dirs and installs that are not in PATH). Returns '' if not found.
    $mgr = Get-Command coreutils-manager -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($mgr) { return [string]$mgr.Source }
    if ($env:ProgramFiles) {
        $c = Join-Path (Join-Path (Join-Path $env:ProgramFiles 'coreutils') 'bin') 'coreutils-manager.exe'
        if (Test-Path -LiteralPath $c) { return $c }
    }
    foreach ($key in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*') {
        try {
            foreach ($e in @(Get-ItemProperty -Path $key -ErrorAction SilentlyContinue)) {
                if (([string]$e.DisplayName -like 'Coreutils for Windows*') -and $e.InstallLocation) {
                    foreach ($rel in 'bin\coreutils-manager.exe', 'coreutils-manager.exe') {
                        $c = Join-Path ([string]$e.InstallLocation) $rel
                        if (Test-Path -LiteralPath $c) { return $c }
                    }
                }
            }
        }
        catch { }
    }
    return ''
}

function Get-CuCoreutils {
    # Installed = coreutils-manager.exe located. Names = enabled utilities
    # ("coreutils-manager status" first, then the bin folder).
    $mgrPath = Find-CuManager
    $bin = ''
    if ($mgrPath) { $bin = Split-Path -Parent $mgrPath }

    $names = @(); $source = ''
    if ($mgrPath) {
        $out = Invoke-CuQuick $mgrPath @('status') 10
        if ($out) {
            $names = @($out -split "`n" | ForEach-Object { if ($_ -match '^\s*(\S+)\s+enabled\s*$') { $Matches[1] } })
            if ($names.Count -gt 0) { $source = 'coreutils-manager status' }
        }
    }
    if ($names.Count -eq 0 -and $bin -and (Test-Path -LiteralPath $bin)) {
        $names = @(Get-ChildItem -LiteralPath $bin -Filter *.exe -File -ErrorAction SilentlyContinue | ForEach-Object { $_.BaseName } | Where-Object { $_ -ne 'coreutils' -and $_ -ne 'coreutils-manager' })
        if ($names.Count -gt 0) { $source = 'bin folder' }
    }
    $names = @($names | Where-Object { $_ -match $script:CuNameRe } | Sort-Object -Unique)
    return [pscustomobject]@{ Installed = [bool]$mgrPath; Names = $names; Source = $source; Bin = $bin; Found = ($names.Count -gt 0) }
}

function Show-CuMessage {
    # Themed modal dialog. Buttons: OK | YesNoCancel. Icon: Information | Warning | Error.
    # Labels (YesNoCancel only): hashtable overriding the button captions (Yes/No/Cancel).
    # Returns 'OK' | 'Yes' | 'No' | 'Cancel' (closing the window = the safe default).
    param([string]$Text, [string]$Buttons = 'OK', [string]$Icon = 'Information', [string]$Code = '', [string]$Note = '', $Labels = $null)
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    $base = Get-CuTheme
    $theme = @{}
    foreach ($k in $base.Keys) { $theme[$k] = $base[$k] }
    $glyph = 'i'; $bgKey = 'Accent'
    if ($Icon -eq 'Warning') { $glyph = '!'; $bgKey = 'Warn' }
    elseif ($Icon -eq 'Error') { $glyph = 'x'; $bgKey = 'Bad' }
    $theme['IconBg'] = $base[$bgKey]
    $theme['IconFg'] = $base['Bg']
    $theme['IconChar'] = $glyph

    $xml = New-Object System.Xml.XmlDocument
    $xml.LoadXml((Get-CuDialogXaml $theme))
    $win = [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xml))
    $brush = New-Object System.Windows.Media.BrushConverter
    $tb = $win.FindName('DlgText')
    $lines = @($Text -split "`n")
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $run = New-Object System.Windows.Documents.Run
        $run.Text = $lines[$i]
        if ($i -eq 0) { $run.FontWeight = [System.Windows.FontWeights]::SemiBold }
        [void]$tb.Inlines.Add($run)
        if ($i -lt ($lines.Count - 1)) { [void]$tb.Inlines.Add((New-Object System.Windows.Documents.LineBreak)) }
    }
    if ($Code) {
        $win.FindName('DlgCode').Text = $Code
        $win.FindName('DlgCodeBox').Visibility = [System.Windows.Visibility]::Visible
    }
    $noteTb = $win.FindName('DlgNote')
    if ($Note) { $noteTb.Text = $Note } else { $noteTb.Visibility = [System.Windows.Visibility]::Collapsed }

    # left to right: Cancel, No, Yes (primary on the right)
    if ($Buttons -eq 'YesNoCancel') {
        $lab = @{ Yes = 'Yes'; No = 'No'; Cancel = 'Cancel' }
        if ($Labels) { foreach ($k in @($Labels.Keys)) { $lab[$k] = [string]$Labels[$k] } }
        $specs = @(@($lab['Cancel'], 'Cancel', $false), @($lab['No'], 'No', $false), @($lab['Yes'], 'Yes', $true))
        $script:CuDlgDefault = 'Cancel'
    }
    else {
        $specs = @(, @('OK', 'OK', $true))
        $script:CuDlgDefault = 'OK'
    }
    $script:CuDlgResult = $script:CuDlgDefault
    $script:CuDlgWin = $win
    $panel = $win.FindName('DlgButtons')
    foreach ($sp in $specs) {
        $b = New-Object System.Windows.Controls.Button
        $b.Content = $sp[0]
        $b.Tag = $sp[1]
        if ($sp[2]) {
            $b.IsDefault = $true
            $b.Background = $brush.ConvertFromString([string]$theme['Accent'])
            $b.Foreground = $brush.ConvertFromString([string]$theme['AccentFg'])
            $b.BorderBrush = $brush.ConvertFromString([string]$theme['Accent'])
        }
        $b.Add_Click({ $script:CuDlgResult = [string]$args[0].Tag; $script:CuDlgWin.Close() })
        [void]$panel.Children.Add($b)
    }
    $win.Add_KeyDown({ if ($args[1].Key -eq [System.Windows.Input.Key]::Escape) { $script:CuDlgResult = $script:CuDlgDefault; $script:CuDlgWin.Close() } })
    [void]$win.ShowDialog()
    return [string]$script:CuDlgResult
}

function Get-CuWinget {
    $w = Get-Command winget -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($w) { return [string]$w.Source }
    return ''
}

function Install-CuCoreutils {
    # winget install runs in the current console (progress visible). Returns the exit code.
    param([string]$WingetPath)
    $a = @('install', '--id', 'Microsoft.Coreutils', '--exact', '--source', 'winget', '--accept-package-agreements', '--accept-source-agreements')
    Write-Host ('> winget ' + ($a -join ' ')) -ForegroundColor DarkGray
    & $WingetPath @a | Out-Host
    return [int]$LASTEXITCODE
}

function Confirm-CuCoreutils {
    # Startup check. Returns the (possibly refreshed) Get-CuCoreutils object,
    # or $null if the program should exit.
    param($Cu)
    if ($Cu.Installed) { return $Cu }
    $text = "Coreutils for Windows is not installed.`n" +
    "checked: coreutils-manager in PATH, %ProgramFiles%\coreutils\bin, uninstall registry`n`n" +
    "Install now?"
    $note = "Install: UAC prompt (the installer needs administrator rights).`n" +
    "Continue without: the Network pack still works; Coreutils lines can only be removed."
    $labels = @{ Yes = 'Install'; No = 'Continue without'; Cancel = 'Exit' }
    $answer = Show-CuMessage $text 'YesNoCancel' 'Warning' 'winget install --id Microsoft.Coreutils --exact --source winget' $note $labels
    if ($answer -eq 'Cancel') { return $null }
    if ($answer -ne 'Yes') { return $Cu }

    $w = Get-CuWinget
    if (-not $w) {
        [void](Show-CuMessage "winget not found.`nInstall 'App Installer' from the Microsoft Store, or download the installer from:`nhttps://github.com/microsoft/coreutils/releases" 'OK' 'Error')
        return $null
    }
    $code = Install-CuCoreutils $w
    $Cu2 = Get-CuCoreutils
    if (-not $Cu2.Installed) {
        [void](Show-CuMessage ("winget exit code 0x{0:X8}.`nCoreutils still not detected.`nIf the UAC prompt was cancelled, run powercore-unalias again." -f $code) 'OK' 'Error')
        return $null
    }
    $Cu2 | Add-Member -NotePropertyName JustInstalled -NotePropertyValue $true -Force
    return $Cu2
}

function Get-CuConflicts {
    # Aliases/functions in the CURRENT session (fallback if the clean-shell check fails).
    param([string[]]$Names)
    $items = @{}
    if ($Names.Count -eq 0) { return $items }
    foreach ($c in @(Get-Command -Name $Names -CommandType Alias, Function -ErrorAction SilentlyContinue)) {
        $kind = [string]$c.CommandType
        if ($items.ContainsKey($c.Name) -and $items[$c.Name].Kind -eq 'Alias') { continue }
        $target = 'function'
        if ($kind -eq 'Alias') { $target = [string]$c.Definition }
        $items[$c.Name] = [pscustomobject]@{ Name = $c.Name; Kind = $kind; Target = $target; Locked = ([string]$c.Options -match 'Constant') }
    }
    return $items
}

function Start-CuProbe {
    # Starts (without waiting) a clean child shell (-NoProfile) that reports its profile
    # path, effective execution policy and default aliases/functions for the given names.
    param([string]$ShellExe, [string[]]$Names)
    try {
        if (-not $ShellExe -or -not (Test-Path -LiteralPath $ShellExe)) { return $null }
        if (@($Names).Count -eq 0) { return $null }
        $list = (@($Names) | ForEach-Object { "'" + $_ + "'" }) -join ','
        $tpl = @'
$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'
$names = @(__NAMES__)
'VER=' + $PSVersionTable.PSVersion.ToString()
'ED=' + $PSVersionTable.PSEdition
'PROFILE=' + (Join-Path (Split-Path -Parent $PROFILE.CurrentUserCurrentHost) 'Microsoft.PowerShell_profile.ps1')
$pol = 'Undefined'
foreach ($e in @(Get-ExecutionPolicy -List)) {
    if ([string]$e.Scope -ne 'Process' -and [string]$e.ExecutionPolicy -ne 'Undefined') { $pol = [string]$e.ExecutionPolicy; break }
}
if ($pol -eq 'Undefined') { if ($PSVersionTable.PSEdition -eq 'Core') { $pol = 'RemoteSigned' } else { $pol = 'Restricted' } }
'POLICY=' + $pol
foreach ($c in @(Get-Command -Name $names -CommandType Alias, Function)) {
    $t = 'function'
    if ($c.CommandType -eq 'Alias') { $t = [string]$c.Definition }
    'CMD=' + $c.Name + '|' + [string]$c.CommandType + '|' + $t + '|' + [string]$c.Options
}
'@
        $script = $tpl.Replace('__NAMES__', $list)
        $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script))
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $ShellExe
        $psi.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' + $enc
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.RedirectStandardInput = $true
        $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $p.StandardInput.Close()
        return [pscustomobject]@{ Proc = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
    }
    catch { return $null }
}

function Receive-CuProbe {
    # Collects the result of Start-CuProbe. Returns $null if anything is off.
    param($Probe, [int]$TimeoutSec = 20)
    if (-not $Probe) { return $null }
    try {
        if (-not $Probe.Proc.WaitForExit($TimeoutSec * 1000)) { try { $Probe.Proc.Kill() } catch { }; return $null }
        $Probe.Proc.WaitForExit()
        $r = [pscustomobject]@{ Version = ''; Edition = ''; Profile = ''; Policy = ''; Cmds = @{} }
        foreach ($raw in ([string]$Probe.Out.Result -split "`n")) {
            $l = $raw.Trim()
            if ($l.StartsWith('VER=')) { $r.Version = $l.Substring(4) }
            elseif ($l.StartsWith('ED=')) { $r.Edition = $l.Substring(3) }
            elseif ($l.StartsWith('PROFILE=')) { $r.Profile = $l.Substring(8) }
            elseif ($l.StartsWith('POLICY=')) { $r.Policy = $l.Substring(7) }
            elseif ($l.StartsWith('CMD=')) {
                $f = $l.Substring(4).Split('|')
                if ($f.Count -ge 4 -and $f[0] -match $script:CuNameRe -and ($f[1] -eq 'Alias' -or $f[1] -eq 'Function')) {
                    $r.Cmds[$f[0]] = [pscustomobject]@{ Name = $f[0]; Kind = $f[1]; Target = $f[2]; Locked = ($f[3] -match 'Constant') }
                }
            }
        }
        if (-not $r.Profile -or -not $r.Policy) { return $null }
        if (-not [System.IO.Path]::IsPathRooted($r.Profile)) { return $null }
        if ([System.IO.Path]::GetFileName($r.Profile) -ne 'Microsoft.PowerShell_profile.ps1') { return $null }
        return $r
    }
    catch { return $null }
}

function Get-CuEffectivePolicy {
    # Execution policy of the current shell, ignoring the Process scope (fallback).
    try {
        foreach ($e in @(Get-ExecutionPolicy -List)) {
            if ([string]$e.Scope -eq 'Process') { continue }
            if ([string]$e.ExecutionPolicy -ne 'Undefined') { return [string]$e.ExecutionPolicy }
        }
    }
    catch { return 'Unknown' }
    if ($PSVersionTable.PSEdition -eq 'Core') { return 'RemoteSigned' }
    return 'Restricted'
}

function Find-CuApp {
    # Full path of <Name>.exe as PATH resolves it (what would run without the alias), or ''.
    param([string]$Name)
    $c = Get-Command -Name ($Name + '.exe') -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return [string]$c.Source }
    return ''
}

function Get-CuRows {
    # Merges the default shadows of the shells with the lines already in the profile.
    # Rows are ordered by pack (as in $CuPacks), then by name.
    param($Conflicts, $Marked, [string]$BinDir = '')
    $rows = @{}
    foreach ($k in $Conflicts.Keys) {
        $c = $Conflicts[$k]
        $rows[$k] = @{ Name = $k; Kind = $c.Kind; Target = $c.Target; InProfile = $false; Locked = $c.Locked; ProfExe = '' }
    }
    foreach ($m in @($Marked)) {
        if ($rows.ContainsKey($m.Name)) { $rows[$m.Name].InProfile = $true; $rows[$m.Name].ProfExe = $m.Exe }
        else { $rows[$m.Name] = @{ Name = $m.Name; Kind = $m.Kind; Target = '-'; InProfile = $true; Locked = $false; ProfExe = $m.Exe } }
    }
    $order = @{}
    for ($i = 0; $i -lt $script:CuPacks.Count; $i++) { $order[$script:CuPacks[$i].Id] = $i }
    $list = New-Object System.Collections.ArrayList
    foreach ($n in @($rows.Keys | Sort-Object @{ Expression = { $order[(Get-CuPack $_)] } }, @{ Expression = { $_ } })) {
        $r = $rows[$n]
        $pack = Get-CuPack $n
        $exe = ''
        if ($pack -ne 'Coreutils') { $exe = Find-CuApp $n }
        elseif ($BinDir) { $exe = Join-Path $BinDir ($n + '.exe') }
        if (-not $exe -and $r.ProfExe) { $exe = $r.ProfExe }
        $exeOk = ($exe -ne '' -and (Test-Path -LiteralPath $exe))
        $blocked = ((-not $r.InProfile) -and ($r.Locked -or -not $exeOk))
        $target = $r.Target
        if ($r.Kind -eq 'Function') { $target = 'function' }
        if ($r.InProfile) { $status = 'Applied'; $level = 'Ok' }
        elseif ($blocked -and $r.Locked) { $status = 'Blocked: constant alias'; $level = 'Muted' }
        elseif ($blocked) { $status = 'Blocked: exe not found'; $level = 'Muted' }
        else { $status = 'Not applied'; $level = 'Warn' }
        [void]$list.Add([pscustomobject]@{
                Name = $n; Pack = $pack; Kind = $r.Kind; Target = $target; InProfile = $r.InProfile
                Blocked = $blocked; Exe = $exe; Status = $status; Level = $level
            })
    }
    return $list.ToArray()
}

# =====================================================================
#  GUI (WPF)
# =====================================================================

function Get-CuTheme {
    $light = $true
    try {
        $v = (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme
        if ($v -eq 0) { $light = $false }
    }
    catch { }
    if ($light) {
        return @{ Bg = '#FFF3F3F3'; Panel = '#FFFFFFFF'; Fg = '#FF1B1B1B'; Muted = '#FF666666'; Border = '#FFCFCFCF'; Btn = '#FFE9E9E9'; BtnFg = '#FF1B1B1B'; Accent = '#FF0F6CBD'; AccentFg = '#FFFFFFFF'; Ok = '#FF107C10'; Warn = '#FF9D5D00'; Bad = '#FFC42B1C'; BannerBg = '#FFFFF4CE' }
    }
    return @{ Bg = '#FF1F1F1F'; Panel = '#FF2B2B2B'; Fg = '#FFEDEDED'; Muted = '#FFA0A0A0'; Border = '#FF454545'; Btn = '#FF3A3A3A'; BtnFg = '#FFEDEDED'; Accent = '#FF3B8EEA'; AccentFg = '#FFFFFFFF'; Ok = '#FF6CCB5F'; Warn = '#FFFCCB4A'; Bad = '#FFFF7B72'; BannerBg = '#FF4A3B12' }
}

function Get-CuButtonStyle {
    return @'
<Style TargetType="Button">
      <Setter Property="Background" Value="@@Btn@@"/>
      <Setter Property="Foreground" Value="@@BtnFg@@"/>
      <Setter Property="BorderBrush" Value="@@Border@@"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="16,6"/>
      <Setter Property="Margin" Value="8,0,0,0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="4" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Opacity" Value="0.85"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="bd" Property="Opacity" Value="0.45"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
'@
}

function Get-CuDialogXaml {
    param($Theme)
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="powercore-unalias" SizeToContent="WidthAndHeight" MinWidth="440" MaxWidth="580"
        WindowStartupLocation="CenterScreen" ResizeMode="NoResize" Topmost="True"
        Background="@@Bg@@" Foreground="@@Fg@@" FontFamily="Segoe UI" FontSize="13" UseLayoutRounding="True">
  <Window.Resources>
    @@ButtonStyle@@
  </Window.Resources>
  <Grid Margin="22">
    <Grid.ColumnDefinitions>
      <ColumnDefinition Width="Auto"/>
      <ColumnDefinition Width="*"/>
    </Grid.ColumnDefinitions>
    <Border Grid.Column="0" Width="34" Height="34" CornerRadius="17" Background="@@IconBg@@" VerticalAlignment="Top" Margin="0,2,16,0">
      <TextBlock Text="@@IconChar@@" FontWeight="Bold" FontSize="18" Foreground="@@IconFg@@" HorizontalAlignment="Center" VerticalAlignment="Center"/>
    </Border>
    <StackPanel Grid.Column="1">
      <TextBlock x:Name="DlgText" TextWrapping="Wrap"/>
      <Border x:Name="DlgCodeBox" Visibility="Collapsed" Background="@@Panel@@" BorderBrush="@@Border@@" BorderThickness="1" CornerRadius="4" Padding="10,7" Margin="0,12,0,0">
        <TextBox x:Name="DlgCode" IsReadOnly="True" BorderThickness="0" Background="Transparent" Foreground="@@Fg@@" FontFamily="Consolas" FontSize="12" TextWrapping="Wrap"/>
      </Border>
      <TextBlock x:Name="DlgNote" Foreground="@@Muted@@" TextWrapping="Wrap" FontSize="12" Margin="0,12,0,0"/>
      <StackPanel x:Name="DlgButtons" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0"/>
    </StackPanel>
  </Grid>
</Window>
'@
    $x = $x.Replace('@@ButtonStyle@@', (Get-CuButtonStyle))
    foreach ($k in $Theme.Keys) { $x = $x.Replace('@@' + $k + '@@', [string]$Theme[$k]) }
    return $x
}

function Get-CuXaml {
    param($Theme)
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="powercore-unalias" Width="820" SizeToContent="Height" MinWidth="680" MinHeight="360"
        WindowStartupLocation="CenterScreen" Background="@@Bg@@" Foreground="@@Fg@@"
        FontFamily="Segoe UI" FontSize="13" UseLayoutRounding="True">
  <Window.Resources>
    @@ButtonStyle@@
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="@@Fg@@"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>
  </Window.Resources>
  <Grid Margin="16">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <Grid Grid.Row="0" Margin="0,0,0,10">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <StackPanel>
        <TextBlock Text="powercore-unalias" FontFamily="Consolas" FontSize="20" FontWeight="SemiBold"/>
        <TextBlock x:Name="SubTitle" Foreground="@@Muted@@" FontFamily="Consolas" FontSize="12" Margin="0,3,12,0" TextWrapping="Wrap"/>
      </StackPanel>
      <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Top">
        <Button x:Name="BtnNone" Content="Deselect all"/>
        <Button x:Name="BtnAll" Content="Select all"/>
      </StackPanel>
    </Grid>

    <Border Grid.Row="1" x:Name="Banner" Visibility="Collapsed" Background="@@BannerBg@@" CornerRadius="4" Padding="10,7" Margin="0,0,0,10">
      <TextBlock x:Name="BannerText" TextWrapping="Wrap" FontSize="12"/>
    </Border>

    <Border Grid.Row="2" Background="@@Panel@@" BorderBrush="@@Border@@" BorderThickness="1" CornerRadius="6">
      <Grid>
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="*"/>
        </Grid.RowDefinitions>
        <Grid x:Name="HeaderRow" Margin="12,8,12,5">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="120"/>
            <ColumnDefinition Width="230"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <TextBlock Grid.Column="0" Text="Command" FontWeight="SemiBold" Foreground="@@Muted@@"/>
          <TextBlock Grid.Column="1" Text="Shadowed by" FontWeight="SemiBold" Foreground="@@Muted@@"/>
          <TextBlock Grid.Column="2" Text="Status" FontWeight="SemiBold" Foreground="@@Muted@@"/>
        </Grid>
        <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto">
          <StackPanel x:Name="RowsPanel" Margin="0,0,0,5"/>
        </ScrollViewer>
      </Grid>
    </Border>

    <StackPanel Grid.Row="3" Margin="0,12,0,0">
      <TextBlock Text="Target profiles" FontWeight="SemiBold" Margin="0,0,0,3"/>
      <CheckBox x:Name="ChkCurrent" Margin="0,2,0,0"/>
      <CheckBox x:Name="ChkOther" Margin="0,2,0,0"/>
    </StackPanel>

    <StackPanel Grid.Row="4" Margin="0,10,0,0">
      <TextBlock x:Name="NoteText1" Foreground="@@Muted@@" TextWrapping="Wrap" FontSize="12"/>
      <TextBlock x:Name="NoteText2" Foreground="@@Muted@@" TextWrapping="Wrap" FontSize="12" Margin="0,2,0,0"/>
    </StackPanel>

    <Grid Grid.Row="5" Margin="0,12,0,0">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <TextBlock x:Name="StatusText" VerticalAlignment="Center" TextWrapping="Wrap" Margin="0,0,12,0" FontSize="12"/>
      <StackPanel Grid.Column="1" Orientation="Horizontal">
        <Button x:Name="BtnCancel" Content="Cancel"/>
        <Button x:Name="BtnApply" Content="Apply" Background="@@Accent@@" Foreground="@@AccentFg@@" BorderBrush="@@Accent@@"/>
      </StackPanel>
    </Grid>
  </Grid>
</Window>
'@
    $x = $x.Replace('@@ButtonStyle@@', (Get-CuButtonStyle))
    foreach ($k in $Theme.Keys) { $x = $x.Replace('@@' + $k + '@@', [string]$Theme[$k]) }
    return $x
}

function Set-CuStatus {
    param([string]$Text, [string]$Level = 'Muted')
    $st = $script:CuState
    $st.Ui.StatusText.Text = $Text
    $st.Ui.StatusText.Foreground = $st.Brush.ConvertFromString([string]$st.Theme[$Level])
}

function New-CuText {
    param([string]$Text, [string]$Level = 'Fg', [int]$Col = -1, [string]$Font = '')
    $st = $script:CuState
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $Text
    $tb.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    $tb.Foreground = $st.Brush.ConvertFromString([string]$st.Theme[$Level])
    $tb.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
    if ($Text) { $tb.ToolTip = $Text }
    if ($Font) { $tb.FontFamily = New-Object System.Windows.Media.FontFamily($Font) }
    if ($Col -ge 0) { [System.Windows.Controls.Grid]::SetColumn($tb, $Col) }
    return $tb
}

function Add-CuRowUi {
    param($Item)
    $st = $script:CuState
    $g = New-Object System.Windows.Controls.Grid
    $g.Margin = New-Object System.Windows.Thickness -ArgumentList 12, 4, 12, 4
    foreach ($w in 120, 230) {
        $cd = New-Object System.Windows.Controls.ColumnDefinition
        $cd.Width = New-Object System.Windows.GridLength -ArgumentList $w
        [void]$g.ColumnDefinitions.Add($cd)
    }
    $cd3 = New-Object System.Windows.Controls.ColumnDefinition
    $cd3.Width = New-Object System.Windows.GridLength -ArgumentList 1, ([System.Windows.GridUnitType]::Star)
    [void]$g.ColumnDefinitions.Add($cd3)

    $chk = New-Object System.Windows.Controls.CheckBox
    $chk.Content = $Item.Name
    $chk.FontFamily = New-Object System.Windows.Media.FontFamily('Consolas')
    $chk.FontWeight = [System.Windows.FontWeights]::SemiBold
    $chk.IsChecked = [bool]$Item.InProfile
    $chk.IsEnabled = (-not $Item.Blocked)
    if ($Item.Exe) { $chk.ToolTip = 'binds to ' + $Item.Exe }
    [System.Windows.Controls.Grid]::SetColumn($chk, 0)

    [void]$g.Children.Add($chk)
    [void]$g.Children.Add((New-CuText $Item.Target 'Fg' 1 'Consolas'))
    [void]$g.Children.Add((New-CuText $Item.Status $Item.Level 2))
    [void]$st.Ui.RowsPanel.Children.Add($g)
    [void]$st.Rows.Add(@{ Item = $Item; Check = $chk })
}

function Add-CuPackHeader {
    # Section title in the command list: pack name + short description.
    param([string]$PackId, [bool]$First)
    $st = $script:CuState
    $desc = ''
    foreach ($p in $script:CuPacks) { if ($p.Id -eq $PackId) { $desc = $p.Desc } }
    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Orientation = [System.Windows.Controls.Orientation]::Horizontal
    $top = 10
    if ($First) { $top = 2 }
    $sp.Margin = New-Object System.Windows.Thickness -ArgumentList 12, $top, 12, 2
    $a = New-CuText $PackId 'Accent'
    $a.FontWeight = [System.Windows.FontWeights]::SemiBold
    [void]$sp.Children.Add($a)
    if ($desc) {
        $b = New-CuText $desc 'Muted'
        $b.FontSize = 12
        $b.Margin = New-Object System.Windows.Thickness -ArgumentList 10, 0, 0, 0
        [void]$sp.Children.Add($b)
    }
    [void]$st.Ui.RowsPanel.Children.Add($sp)
}

function New-CuTargetContent {
    param([string]$Label, [string]$Path, [string]$Extra)
    $st = $script:CuState
    $muted = $st.Brush.ConvertFromString([string]$st.Theme['Muted'])
    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Orientation = [System.Windows.Controls.Orientation]::Horizontal
    $a = New-Object System.Windows.Controls.TextBlock
    $a.Text = $Label
    $a.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    [void]$sp.Children.Add($a)
    if ($Path) {
        $b = New-Object System.Windows.Controls.TextBlock
        $b.Text = $Path
        $b.ToolTip = $Path
        $b.Margin = New-Object System.Windows.Thickness -ArgumentList 14, 0, 0, 0
        $b.Foreground = $muted
        $b.FontFamily = New-Object System.Windows.Media.FontFamily('Consolas')
        $b.FontSize = 11
        $b.MaxWidth = 400
        $b.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
        $b.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
        [void]$sp.Children.Add($b)
    }
    if ($Extra) {
        $c = New-Object System.Windows.Controls.TextBlock
        $c.Text = $Extra
        $c.Margin = New-Object System.Windows.Thickness -ArgumentList 14, 0, 0, 0
        $c.Foreground = $muted
        $c.FontSize = 12
        $c.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
        [void]$sp.Children.Add($c)
    }
    return $sp
}

function Update-CuApplyState {
    # Apply is enabled only if at least one usable profile is ticked.
    $st = $script:CuState
    $ui = $st.Ui
    $ok = (($ui.ChkCurrent.IsEnabled -and ($ui.ChkCurrent.IsChecked -eq $true)) -or ($ui.ChkOther.IsEnabled -and ($ui.ChkOther.IsChecked -eq $true)))
    $ui.BtnApply.IsEnabled = [bool]$ok
}

function Update-CuTargets {
    $st = $script:CuState
    $ctx = $st.Ctx
    foreach ($pair in @(@($st.Ui.ChkCurrent, $ctx.Current), @($st.Ui.ChkOther, $ctx.Other))) {
        $chk = $pair[0]; $t = $pair[1]
        if (-not $t.Available) {
            $chk.Content = New-CuTargetContent $t.Label '' ('unavailable: ' + $t.Reason)
            $chk.IsEnabled = $false
            $chk.IsChecked = $false
            continue
        }
        $acc = Test-CuProfileAccess $t.Path
        if ($acc) {
            $chk.Content = New-CuTargetContent $t.Label $t.Path ('not writable: ' + $acc)
            $chk.IsEnabled = $false
            $chk.IsChecked = $false
            continue
        }
        $n = '?'
        try { $n = [string]@(Get-CuMarked (Read-CuProfile $t.Path).Text).Count } catch { }
        $chk.Content = New-CuTargetContent $t.Label $t.Path ('commands: ' + $n)
        $chk.IsEnabled = $true
    }
    Update-CuApplyState
}

function Update-CuRows {
    $st = $script:CuState
    $st.Ui.RowsPanel.Children.Clear()
    $st.Rows = New-Object System.Collections.ArrayList
    $marked = @()
    try {
        $info = Read-CuProfile $st.Ctx.Current.Path
        $marked = @(Get-CuMarked $info.Text)
    }
    catch { Set-CuStatus ('Cannot read profile: ' + $_.Exception.Message) 'Bad' }
    $items = @(Get-CuRows $st.Conflicts $marked $st.Cu.Bin)
    $lastPack = ''
    foreach ($it in $items) {
        if ($it.Pack -ne $lastPack) { Add-CuPackHeader $it.Pack ($lastPack -eq ''); $lastPack = $it.Pack }
        Add-CuRowUi $it
    }
    if ($items.Count -eq 0) {
        $msg = New-CuText 'No command is shadowed by a PowerShell alias or function.' 'Muted'
        $msg.Margin = New-Object System.Windows.Thickness -ArgumentList 12, 10, 12, 10
        [void]$st.Ui.RowsPanel.Children.Add($msg)
    }
}

function Invoke-CuApply {
    $st = $script:CuState
    $ui = $st.Ui
    $sel = @()
    foreach ($r in $st.Rows) {
        if ($r.Check.IsChecked -ne $true) { continue }
        $it = $r.Item
        $sel += [pscustomobject]@{ Kind = $it.Kind; Name = $it.Name; Exe = $it.Exe }
    }
    $sel = @($sel | Sort-Object Name)

    $targets = New-Object System.Collections.ArrayList
    if ($ui.ChkCurrent.IsChecked -eq $true) { [void]$targets.Add($st.Ctx.Current) }
    if ($ui.ChkOther.IsChecked -eq $true -and $st.Ctx.Other.Available) { [void]$targets.Add($st.Ctx.Other) }
    if ($targets.Count -eq 0) { Set-CuStatus 'No target profile selected.' 'Warn'; return }

    $msgs = New-Object System.Collections.ArrayList
    $failed = $false
    $changed = $false
    foreach ($t in $targets) {
        try {
            $info = Read-CuProfile $t.Path
            $new = Build-CuText $info.Text $sel $info.Eol
            $r = Save-CuProfile $info $new
            if ($r.Changed) { $changed = $true; $st.Changed = $true }
            [void]$msgs.Add($t.Label.Replace(' (current)', '') + ': ' + $r.Message)
        }
        catch {
            $failed = $true
            [void]$msgs.Add($t.Label.Replace(' (current)', '') + ': ERROR - ' + $_.Exception.Message)
        }
    }
    $level = 'Ok'
    if ($failed) { $level = 'Bad' }
    $text = ($msgs -join '  |  ')
    if ($changed -and -not $failed) { $text = $text + '  |  effective in new sessions' }
    Set-CuStatus $text $level
    Update-CuRows
    Update-CuTargets
    $ui.BtnCancel.Content = 'Close'
}

function Resolve-CuDetection {
    # Collects the clean-shell results and builds the list of DEFAULT shadows,
    # independent of what the profile already removed in this session.
    $st = $script:CuState
    $names = @($st.ProbeNames)
    $cur = Receive-CuProbe $st.PCur
    $oth = Receive-CuProbe $st.POth

    $conf = @{}
    if ($cur) { foreach ($k in $cur.Cmds.Keys) { $conf[$k] = $cur.Cmds[$k] } }
    else {
        $sess = Get-CuConflicts $names
        foreach ($k in $sess.Keys) { $conf[$k] = $sess[$k] }
        try {
            foreach ($m in @(Get-CuMarked (Read-CuProfile $st.Ctx.Current.Path).Text)) {
                if (-not $conf.ContainsKey($m.Name)) {
                    $conf[$m.Name] = [pscustomobject]@{ Name = $m.Name; Kind = $m.Kind; Target = '-'; Locked = $false }
                }
            }
        }
        catch { }
    }
    if ($oth) { foreach ($k in $oth.Cmds.Keys) { if (-not $conf.ContainsKey($k)) { $conf[$k] = $oth.Cmds[$k] } } }
    $st.Conflicts = $conf

    $st.PolicyCur = ''
    if ($cur) { $st.PolicyCur = $cur.Policy } else { $st.PolicyCur = Get-CuEffectivePolicy }
    $st.PolicyOth = ''
    $ctx = $st.Ctx
    if ($ctx.Other.Available) {
        if ($oth) {
            $ctx.Other.Path = $oth.Profile
            $st.PolicyOth = $oth.Policy
            if ($oth.Edition -eq 'Core') {
                $v = @($oth.Version -split '\.')
                if ($v.Count -ge 2) { $ctx.Other.Label = 'PowerShell ' + $v[0] + '.' + $v[1] }
            }
        }
        else { $ctx.Other.Available = $false; $ctx.Other.Reason = 'check failed' }
    }
}

function Show-CuGui {
    $st = $script:CuState
    $xml = New-Object System.Xml.XmlDocument
    $xml.LoadXml((Get-CuXaml $st.Theme))
    $reader = New-Object System.Xml.XmlNodeReader $xml
    $win = [System.Windows.Markup.XamlReader]::Load($reader)
    $st.Win = $win
    $st.Brush = New-Object System.Windows.Media.BrushConverter
    $ui = @{}
    foreach ($n in 'SubTitle', 'Banner', 'BannerText', 'RowsPanel', 'ChkCurrent', 'ChkOther', 'NoteText1', 'NoteText2', 'StatusText', 'BtnNone', 'BtnAll', 'BtnCancel', 'BtnApply') {
        $ui[$n] = $win.FindName($n)
    }
    $st.Ui = $ui
    $st.Rows = New-Object System.Collections.ArrayList
    $win.MaxHeight = [System.Windows.SystemParameters]::WorkArea.Height - 20

    Resolve-CuDetection

    $ui.NoteText1.Text = 'One block in the profile (# >>> powercore-unalias >>>) binds each command to the exact exe shown in its tooltip. Independent of PATH; a missing exe is skipped. In Windows PowerShell 5.1 it also makes text piped to programs UTF-8. Backup kept (last 3). Effective in new sessions.'
    $ui.NoteText2.Text = 'Bound commands run the native binaries: PowerShell parameters (-Recurse) and object pipelines (ls | Where-Object ...) no longer apply.'

    Update-CuRows
    Update-CuTargets
    if ($ui.ChkCurrent.IsEnabled) { $ui.ChkCurrent.IsChecked = $true }
    Update-CuApplyState

    $sub = $st.Ctx.Current.Label.Replace(' (current)', '') + '  |  utilities: ' + $st.Cu.Names.Count
    if ($st.Cu.Source) { $sub = $sub + ' (' + $st.Cu.Source + ')' }
    $sub = $sub + '  |  shadowed: ' + @($st.Conflicts.Keys).Count
    $ui.SubTitle.Text = $sub

    $warn = New-Object System.Collections.ArrayList
    foreach ($w in @($st.Warnings)) { if ($w) { [void]$warn.Add([string]$w) } }
    if (-not $st.Cu.Installed) { [void]$warn.Add('Coreutils not installed: Coreutils lines can only be removed from the profile. The Network pack still works.') }
    elseif (-not $st.Cu.Found) { [void]$warn.Add('Coreutils installed but no enabled utilities (see: coreutils-manager status).') }
    foreach ($pp in @(@($st.Ctx.Current.Label.Replace(' (current)', ''), $st.PolicyCur), @($st.Ctx.Other.Label, $st.PolicyOth))) {
        if ($pp[1] -eq 'Restricted' -or $pp[1] -eq 'AllSigned') {
            [void]$warn.Add($pp[0] + ': execution policy ' + $pp[1] + ' blocks profile loading. Fix (in that shell): Set-ExecutionPolicy RemoteSigned -Scope CurrentUser')
        }
    }
    if ($warn.Count -gt 0) {
        $ui.BannerText.Text = ($warn -join "`n")
        $ui.Banner.Visibility = [System.Windows.Visibility]::Visible
    }

    if ($st.Cu.PSObject.Properties['JustInstalled']) { Set-CuStatus 'Coreutils installed via winget. PATH not required: aliases bind to the exe.' 'Ok' }

    $ui.ChkCurrent.Add_Click({ Update-CuApplyState })
    $ui.ChkOther.Add_Click({ Update-CuApplyState })
    $ui.BtnAll.Add_Click({ foreach ($r in $script:CuState.Rows) { if ($r.Check.IsEnabled) { $r.Check.IsChecked = $true } } })
    $ui.BtnNone.Add_Click({ foreach ($r in $script:CuState.Rows) { if ($r.Check.IsEnabled) { $r.Check.IsChecked = $false } } })
    $ui.BtnCancel.Add_Click({ $script:CuState.Win.Close() })
    $ui.BtnApply.Add_Click({
            try { Invoke-CuApply }
            catch { Set-CuStatus ('Error: ' + $_.Exception.Message) 'Bad' }
        })
    $win.Add_KeyDown({ if ($args[1].Key -eq [System.Windows.Input.Key]::Escape) { $script:CuState.Win.Close() } })

    [void]$win.ShowDialog()
}

# =====================================================================
#  ENTRY POINT
# =====================================================================

function Get-CuBannerLines {
    # 73-column ASCII banner (figlet "small"); falls back to a plain title on a narrower console.
    param([int]$Width = 0)
    $art = @'
                                                            _ _
 _ __  _____ __ _____ _ _ __ ___ _ _ ___ ___ _  _ _ _  __ _| (_)__ _ ___
| '_ \/ _ \ V  V / -_) '_/ _/ _ \ '_/ -_)___| || | ' \/ _` | | / _` (_-<
| .__/\___/\_/\_/\___|_| \__\___/_| \___|    \_,_|_||_\__,_|_|_\__,_/__/
|_|
'@
    $lines = @($art -split "`r?`n" | Where-Object { $_ -ne '' })
    $max = 0
    foreach ($l in $lines) { if ($l.Length -gt $max) { $max = $l.Length } }
    if ($Width -gt 0 -and $Width -le $max) { return @($script:CuName) }
    return $lines
}

function Get-CuConsoleWidth {
    try { return [int]$Host.UI.RawUI.WindowSize.Width } catch { return 0 }
}

function Write-CuBanner {
    Write-Host ''
    foreach ($l in (Get-CuBannerLines (Get-CuConsoleWidth))) { Write-Host $l -ForegroundColor Cyan }
    Write-Host ''
}

function Write-CuLog {
    # Boot-log line: [ok] label : text
    param([string]$Tag, [string]$Label, [string]$Text)
    $color = 'Gray'
    if ($Tag -eq 'ok') { $color = 'Green' } elseif ($Tag -eq '!!') { $color = 'Yellow' } elseif ($Tag -eq '..') { $color = 'DarkGray' }
    Write-Host ('[' + $Tag + '] ' + $Label.PadRight(11) + ': ' + $Text) -ForegroundColor $color
}

function Get-CuExitMessage {
    param([bool]$Changed, [bool]$Aborted = $false)
    if ($Aborted) { return 'aborted, nothing changed.' }
    if ($Changed) {
        return (Get-Random -InputObject @(
                'profile updated. open a new session: ls is now the real ls.',
                'done. Get-ChildItem was only here for the ride. exit 0',
                'aliases rebound, cmdlets weep softly. exit 0',
                'curl is curl again. Invoke-WebRequest takes the day off. exit 0'))
    }
    return (Get-Random -InputObject @(
            'nothing changed. no aliases were harmed. exit 0',
            'bye. may your pipes stay binary-clean. exit 0',
            'rm -rf responsibly. exit 0'))
}

function Write-CuExit {
    param([bool]$Changed, [bool]$Aborted = $false)
    $color = 'Gray'
    if ($Changed) { $color = 'Green' }
    Write-Host ''
    Write-Host ($script:CuName + ': ' + (Get-CuExitMessage $Changed $Aborted)) -ForegroundColor $color
}

function Test-CuSta {
    return ([System.Threading.Thread]::CurrentThread.GetApartmentState() -eq [System.Threading.ApartmentState]::STA)
}

function Import-CuWpf {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
}

function Write-CuBootLog {
    # Boot log for Coreutils and the other shell. A missing other shell is a warning only.
    param($St)
    $n = [string]@($St.Cu.Names).Count
    if (-not $St.Cu.Installed) { Write-CuLog '!!' 'coreutils' 'not installed (continuing without)' }
    elseif ($St.Cu.PSObject.Properties['JustInstalled']) { Write-CuLog 'ok' 'coreutils' ('installed via winget, ' + $n + ' utilities - ' + $St.Cu.Bin) }
    else { Write-CuLog 'ok' 'coreutils' ($n + ' utilities enabled - ' + $St.Cu.Bin) }

    if ($St.Ctx.Other.Available) { Write-CuLog 'ok' 'other shell' ($St.Ctx.Other.Label + ' - ' + $St.Ctx.Other.Exe) }
    else {
        $w = $St.Ctx.Other.Label + ' not found (PATH, %ProgramFiles%\PowerShell, WindowsApps alias). If it is installed elsewhere, run this tool from inside that shell to edit its profile.'
        [void]$St.Warnings.Add($w)
        Write-CuLog '!!' 'other shell' $w
    }
}

function Start-CuUnalias {
    $ErrorActionPreference = 'Stop'
    try {
        if (-not (Test-CuSta)) {
            # Relaunch once in an STA shell; the env flag prevents a relaunch loop.
            if ($PSCommandPath -and $env:CU_RELAUNCHED -ne '1') {
                $env:CU_RELAUNCHED = '1'
                try { & (Get-Process -Id $PID).Path -STA -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath }
                finally { Remove-Item Env:CU_RELAUNCHED -ErrorAction SilentlyContinue }
                return
            }
            Write-Host 'powercore-unalias: an STA session is required. Start PowerShell with:  powershell -STA' -ForegroundColor Yellow
            return
        }
        Write-CuBanner
        $st = $script:CuState
        $st.Changed = $false
        $st.Warnings = New-Object System.Collections.ArrayList
        $st.Ctx = Get-CuContext
        Write-CuLog 'ok' 'shell' ($st.Ctx.Current.Label.Replace(' (current)', '') + ' (current)')

        # 1. Is Coreutils installed? If not: alert, offer winget install.
        $st.Cu = Confirm-CuCoreutils (Get-CuCoreutils)
        if ($null -eq $st.Cu) { Write-CuExit $false $true; return }
        Write-CuBootLog $st

        # 3. Clean-shell checks start now and run while WPF loads.
        Write-CuLog '..' 'probe' 'clean-shell check, loading WPF'
        $st.ProbeNames = @(@($st.Cu.Names) + @(Get-CuPackNames) | Sort-Object -Unique)
        $st.PCur = Start-CuProbe $st.Ctx.Current.Exe $st.ProbeNames
        $st.POth = $null
        if ($st.Ctx.Other.Available) { $st.POth = Start-CuProbe $st.Ctx.Other.Exe $st.ProbeNames }
        Import-CuWpf
        $st.Theme = Get-CuTheme
        Show-CuGui
        Write-CuExit $st.Changed $false
    }
    catch {
        Write-Host ($script:CuName + ': error: ' + $_.Exception.Message) -ForegroundColor Red
        try { [void][System.Windows.MessageBox]::Show($_.Exception.Message, $script:CuName, 'OK', 'Error') } catch { }
    }
}

if (-not $NoGui) { Start-CuUnalias }
