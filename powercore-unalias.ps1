<#
.SYNOPSIS
    powercore-unalias - binds PowerShell aliases/functions that shadow real executables
    to those exact executables.

.DESCRIPTION
    - Windows PowerShell 5.1 and PowerShell 7+.
    - Packs of shadowed commands:
        Coreutils : ls, cat, cp, rm, mkdir, ... -> Microsoft Coreutils for Windows
        Network   : curl, wget (Windows PowerShell 5.1 only) -> curl.exe / wget.exe found in PATH
    - One tab per shell (Windows PowerShell 5.1, PowerShell 7), each editing that shell's profile.
    - Missing components (Coreutils for Windows, wget, PowerShell 7) can be installed from the
      list with winget; the list reloads when the install ends. The Network pack works without Coreutils.
    - Writes one block, between "# >>> powercore-unalias >>>" and "# <<< powercore-unalias <<<":
      a table folder -> command names, and a loop that removes each alias/function and binds the
      name to the exact <folder>\<name>.exe. No dependency on PATH order or on PATH at all;
      a missing exe is skipped (the PowerShell alias stays in place). In Windows PowerShell 5.1
      the block also sets $OutputEncoding to UTF-8, so text piped to native programs is not
      reduced to ASCII.
    - The block is read back by parsing it (never by running it): hand edits to the table survive.
    - The rest of the profile is untouched. Encoding and line endings are preserved.
      A backup is written before every change: the last 3 are kept, plus the original profile.
    - Shadowed commands are detected in a clean child shell (-NoProfile), so the list
      does not depend on what the profile already changed in the current session.
    - No administrator rights required (the Coreutils installer itself asks for UAC).

.EXAMPLE
    irm https://github.com/baso/powercore-unalias/releases/latest/download/powercore-unalias.ps1 | iex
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

function Get-CuMode {
    # Mode written in the block ($__pcuMode = 'Prompt' | 'Everywhere'), read by parsing it.
    # '' if there is no block; 'Everywhere' for a block without the line (older blocks bound everywhere).
    param([string]$Text)
    $lines = Split-CuLines $Text
    $b = Find-CuBlock $lines
    if (-not $b) { return '' }
    $body = ''
    if ($b.Last -gt $b.First + 1) { $body = ($lines[($b.First + 1)..($b.Last - 1)]) -join '' }
    $tok = $null; $err = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($body, [ref]$tok, [ref]$err)
    $as = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)
    foreach ($a in $as) {
        if ($a.Left -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
        if ($a.Left.VariablePath.UserPath -ne '__pcuMode') { continue }
        $v = $a.Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | Select-Object -First 1
        if ($v -and [string]$v.Value -ieq 'Prompt') { return 'Prompt' }
        return 'Everywhere'
    }
    return 'Everywhere'
}

function New-CuBlock {
    # Block lines (without line endings) for the selected commands. Selected items need Name, Exe;
    # Exe must be <folder>\<Name>.exe. Commands are grouped by folder, in pack order.
    # Mode: 'Prompt' (only what is typed at the prompt gets the programs) or 'Everywhere'.
    param($Selected, [string]$Mode = 'Prompt')
    if ($Mode -ne 'Everywhere') { $Mode = 'Prompt' }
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
    [void]$l.Add('# Prompt: only commands typed at the prompt run the programs; scripts, functions and modules')
    [void]$l.Add('# keep the PowerShell commands. Everywhere: they run the programs too.')
    [void]$l.Add('$__pcuMode = ''' + $Mode + '''')
    [void]$l.Add('# Prompt mode: scripts, functions and modules get a function that runs the original command.')
    [void]$l.Add('$__pcuProxy = ''begin { $__pcuArgs = $args; $__pcuStep = { & ''''@CMD@'''' @__pcuArgs }.GetSteppablePipeline($MyInvocation.CommandOrigin); $__pcuStep.Begin($MyInvocation.ExpectingInput) } process { if ($MyInvocation.ExpectingInput) { $__pcuStep.Process($_) } } end { $__pcuStep.End() }''')
    [void]$l.Add('foreach ($__pcuDir in $__pcu.Keys) {')
    [void]$l.Add('    foreach ($__pcuName in $__pcu[$__pcuDir]) {')
    [void]$l.Add('        $__pcuExe = Join-Path $__pcuDir "$__pcuName.exe"')
    [void]$l.Add('        if (-not (Test-Path -LiteralPath $__pcuExe)) { continue }')
    [void]$l.Add('        $__pcuOld = Get-Alias -Name $__pcuName -ErrorAction SilentlyContinue')
    [void]$l.Add('        if ($__pcuOld -and $__pcuOld.Definition -eq $__pcuExe) { $__pcuOld = $null }')
    [void]$l.Add('        $__pcuFn = Get-Item "Function:$__pcuName" -ErrorAction SilentlyContinue')
    [void]$l.Add('        # Aliases of this name (md -> mkdir) keep the PowerShell command.')
    [void]$l.Add('        foreach ($__pcuAl in @(Get-Alias | Where-Object { $_.Definition -eq $__pcuName })) {')
    [void]$l.Add('            Remove-Item "Alias:$($__pcuAl.Name)" -Force -ErrorAction SilentlyContinue')
    [void]$l.Add('            if ($__pcuOld) { Set-Alias -Name $__pcuAl.Name -Value $__pcuOld.Definition -Scope Global }')
    [void]$l.Add('            elseif ($__pcuFn) { Set-Item "Function:global:$($__pcuAl.Name)" $__pcuFn.ScriptBlock }')
    [void]$l.Add('        }')
    [void]$l.Add('        if ($__pcuMode -eq ''Prompt'') {')
    [void]$l.Add('            if ($__pcuOld) { Set-Item "Function:global:$__pcuName" ([scriptblock]::Create($__pcuProxy.Replace(''@CMD@'', $__pcuOld.Definition.Replace("''", "''''")))) }')
    [void]$l.Add('            # A private alias is seen only at the prompt.')
    [void]$l.Add('            Remove-Item "Alias:$__pcuName" -Force -ErrorAction SilentlyContinue')
    [void]$l.Add('            Set-Alias -Name $__pcuName -Value $__pcuExe -Option Private')
    [void]$l.Add('        }')
    [void]$l.Add('        else {')
    [void]$l.Add('            Remove-Item "Alias:$__pcuName", "Function:$__pcuName" -Force -ErrorAction SilentlyContinue')
    [void]$l.Add('            Set-Alias -Name $__pcuName -Value $__pcuExe')
    [void]$l.Add('        }')
    [void]$l.Add('    }')
    [void]$l.Add('}')
    [void]$l.Add('# Windows PowerShell 5.1 sends piped text to native programs as ASCII: use UTF-8 instead.')
    [void]$l.Add('if ($PSVersionTable.PSEdition -eq ''Desktop'') { $OutputEncoding = New-Object System.Text.UTF8Encoding($false) }')
    [void]$l.Add('Remove-Variable __pcu, __pcuMode, __pcuProxy, __pcuDir, __pcuName, __pcuExe, __pcuOld, __pcuFn, __pcuAl -ErrorAction SilentlyContinue')
    [void]$l.Add($script:CuEnd)
    return $l.ToArray()
}

function Build-CuText {
    # Replaces the block in place, appends it at the end if there is none, or removes it if
    # nothing is selected. Everything else in the file stays byte-identical.
    param([string]$Text, $Selected, [string]$Eol, [string]$Mode = 'Prompt')
    $lines = @(Split-CuLines $Text)
    $b = Find-CuBlock $lines
    $block = @(New-CuBlock $Selected $Mode | ForEach-Object { $_ + $Eol })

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
        # The profile as it was before the first change is kept for good.
        $orig = $Info.Path + '.powercore-unalias_original.bak'
        if (-not (Test-Path -LiteralPath $orig)) { Copy-Item -LiteralPath $Info.Path -Destination $orig }
        $bak = $Info.Path + '.powercore-unalias_' + (Get-Date).ToString('yyyyMMdd_HHmmss') + '.bak'
        Copy-Item -LiteralPath $Info.Path -Destination $bak -Force
        # Keep the last 3.
        $baks = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like ($leaf + '.powercore-unalias_*.bak') -and $_.Name -ne (Split-Path -Leaf $orig) })
        # Sort by the timestamp in the name: Copy-Item keeps the profile's LastWriteTime on the copy.
        $old = @($baks | Sort-Object { $_.Name.Substring($_.Name.Length - 19, 15) } -Descending | Select-Object -Skip 3)
        foreach ($o in $old) { Remove-Item -LiteralPath $o.FullName -Force -ErrorAction SilentlyContinue }
    }

    $tmp = $Info.Path + '.powercore-unalias.tmp'
    [System.IO.File]::WriteAllBytes($tmp, $all)
    try {
        # [NullString]::Value: a plain $null would reach .NET as '' and make Replace throw.
        if ($Info.Exists) { [System.IO.File]::Replace($tmp, $Info.Path, [NullString]::Value) }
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

function Get-CuShells {
    # The two shells, in tab order: Windows PowerShell 5.1, then PowerShell 7.
    # Profile = Microsoft.PowerShell_profile.ps1 of the current user (the probe confirms the path).
    $isCore = ($PSVersionTable.PSEdition -eq 'Core')
    $docs = Split-Path -Parent (Split-Path -Parent $PROFILE.CurrentUserCurrentHost)
    $winExe = Find-CuWinPs
    $coreExe = ''
    if ($isCore) { $coreExe = [string](Get-Process -Id $PID).Path } else { $coreExe = Find-CuPwsh }
    $list = New-Object System.Collections.ArrayList
    $defs = @(
        @('Desktop', 'Windows PowerShell 5.1', 'WindowsPowerShell', $winExe, (-not $isCore)),
        @('Core', 'PowerShell 7', 'PowerShell', $coreExe, $isCore))
    foreach ($d in $defs) {
        $reason = ''
        if (-not $d[3]) { $reason = 'not installed' }
        [void]$list.Add(@{
                Key = $d[0]; Label = $d[1]; Exe = [string]$d[3]; Available = [bool]$d[3]; Reason = $reason; IsCurrent = [bool]$d[4]
                Path = (Join-Path (Join-Path $docs $d[2]) 'Microsoft.PowerShell_profile.ps1')
                Probe = $null; Cmds = @{}; Policy = ''; PolicyScope = ''; Access = ''; Pending = 0; Mode = ''; SavedMode = ''; ModeRadios = @()
                Rows = (New-Object System.Collections.ArrayList); Packs = @{}; Collapsed = @{}; Page = $null; TabButton = $null
            })
    }
    return $list.ToArray()
}

function Find-CuWinPs {
    if ($env:SystemRoot) {
        $c = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (Test-Path -LiteralPath $c) { return $c }
    }
    return ''
}

function Invoke-CuQuick {
    # Runs a program with timeout and closed stdin. Returns the output text or $null.
    param([string]$File, [string[]]$Arguments = @(), [int]$TimeoutSec = 10)
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $File
        $psi.Arguments = ($Arguments -join ' ')
        [void]$psi.EnvironmentVariables.Remove('PSModulePath')  # see Start-CuProbe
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

# winget package ids of the components that can be installed from the list.
$script:CuWingetIds = @{ Coreutils = 'Microsoft.Coreutils'; pwsh = 'Microsoft.PowerShell'; wget = 'JernejSimoncic.Wget' }

function Get-CuWinget {
    $w = Get-Command winget -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($w) { return [string]$w.Source }
    return ''
}

function Update-CuPath {
    # A program installed after this session started is not in its PATH: add the new entries
    # of the machine and user PATH, keeping the session's own entries.
    $have = @{}
    $parts = New-Object System.Collections.ArrayList
    foreach ($p in @(([string]$env:Path) -split ';')) { if ($p -and -not $have.ContainsKey($p)) { $have[$p] = $true; [void]$parts.Add($p) } }
    foreach ($scope in 'Machine', 'User') {
        $v = [string][Environment]::GetEnvironmentVariable('Path', $scope)
        foreach ($p in @($v -split ';')) {
            if (-not $p) { continue }
            $p = [Environment]::ExpandEnvironmentVariables($p)
            if (-not $have.ContainsKey($p)) { $have[$p] = $true; [void]$parts.Add($p) }
        }
    }
    $env:Path = ($parts.ToArray() -join ';')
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
$pol = 'Undefined'; $scope = 'Default'
foreach ($e in @(Get-ExecutionPolicy -List)) {
    if ([string]$e.Scope -ne 'Process' -and [string]$e.ExecutionPolicy -ne 'Undefined') { $pol = [string]$e.ExecutionPolicy; $scope = [string]$e.Scope; break }
}
if ($pol -eq 'Undefined') { if ($PSVersionTable.PSEdition -eq 'Core') { $pol = 'RemoteSigned' } else { $pol = 'Restricted' } }
'POLICY=' + $pol
'POLSCOPE=' + $scope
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
        # A 5.1 child started from PowerShell 7 (or vice versa) must not inherit PSModulePath,
        # or it loads the other edition's modules (Get-ExecutionPolicy then fails).
        [void]$psi.EnvironmentVariables.Remove('PSModulePath')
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
        $r = [pscustomobject]@{ Version = ''; Edition = ''; Profile = ''; Policy = ''; PolicyScope = ''; Cmds = @{} }
        foreach ($raw in ([string]$Probe.Out.Result -split "`n")) {
            $l = $raw.Trim()
            if ($l.StartsWith('VER=')) { $r.Version = $l.Substring(4) }
            elseif ($l.StartsWith('ED=')) { $r.Edition = $l.Substring(3) }
            elseif ($l.StartsWith('PROFILE=')) { $r.Profile = $l.Substring(8) }
            elseif ($l.StartsWith('POLICY=')) { $r.Policy = $l.Substring(7) }
            elseif ($l.StartsWith('POLSCOPE=')) { $r.PolicyScope = $l.Substring(9) }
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
    # Execution policy of the current shell and the scope it comes from, ignoring the Process scope (fallback).
    try {
        foreach ($e in @(Get-ExecutionPolicy -List)) {
            if ([string]$e.Scope -eq 'Process') { continue }
            if ([string]$e.ExecutionPolicy -ne 'Undefined') { return [pscustomobject]@{ Policy = [string]$e.ExecutionPolicy; Scope = [string]$e.Scope } }
        }
    }
    catch { return [pscustomobject]@{ Policy = 'Unknown'; Scope = '' } }
    $p = 'Restricted'
    if ($PSVersionTable.PSEdition -eq 'Core') { $p = 'RemoteSigned' }
    return [pscustomobject]@{ Policy = $p; Scope = 'Default' }
}

function Find-CuApp {
    # Full path of <Name>.exe as PATH resolves it (what would run without the alias), or ''.
    param([string]$Name)
    $c = Get-Command -Name ($Name + '.exe') -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return [string]$c.Source }
    return ''
}

function Get-CuRows {
    # Rows of one shell: its default shadows, the commands in its profile and the $Extra names
    # (fixed packs, commands shadowed in the other shell). A name this shell has no alias for is
    # shown but not selectable. Rows are ordered by pack (as in $CuPacks), then by name.
    param($Conflicts, $Marked, [string]$BinDir = '', [string[]]$Extra = @(), [string]$ShellLabel = 'This shell')
    $prof = @{}
    foreach ($m in @($Marked)) { if ($m) { $prof[$m.Name] = $m } }
    $all = @{}
    foreach ($k in $Conflicts.Keys) { $all[$k] = $true }
    foreach ($k in $prof.Keys) { $all[$k] = $true }
    foreach ($k in @($Extra)) { if ($k) { $all[$k] = $true } }
    $order = @{}
    for ($i = 0; $i -lt $script:CuPacks.Count; $i++) { $order[$script:CuPacks[$i].Id] = $i }
    $list = New-Object System.Collections.ArrayList
    foreach ($n in @($all.Keys | Sort-Object @{ Expression = { $order[(Get-CuPack $_)] } }, @{ Expression = { $_ } })) {
        $c = $null; if ($Conflicts.ContainsKey($n)) { $c = $Conflicts[$n] }
        $m = $null; if ($prof.ContainsKey($n)) { $m = $prof[$n] }
        $pack = Get-CuPack $n
        $exe = ''
        if ($pack -ne 'Coreutils') { $exe = Find-CuApp $n }
        elseif ($BinDir) { $exe = Join-Path $BinDir ($n + '.exe') }
        if (-not $exe -and $m) { $exe = $m.Exe }
        $exeOk = ($exe -ne '' -and (Test-Path -LiteralPath $exe))
        $inProfile = ($null -ne $m)
        $kind = 'Alias'; $target = '-'; $locked = $false
        if ($c) {
            $kind = $c.Kind; $target = $c.Target; $locked = [bool]$c.Locked
            if ($kind -eq 'Function') { $target = 'function' }
        }
        $blocked = $false; $reason = ''; $install = ''
        if ($inProfile) { $status = 'Applied'; $level = 'Ok' }
        elseif (-not $c) {
            $blocked = $true; $status = 'No alias here'; $level = 'Muted'
            $reason = $ShellLabel + ' has no alias for ' + $n + ': typing ' + $n + ' already runs ' + $n + '.exe.'
        }
        elseif ($locked) { $blocked = $true; $status = 'Blocked: constant alias'; $level = 'Muted' }
        elseif (-not $exeOk) {
            $blocked = $true; $level = 'Muted'
            if ($script:CuWingetIds.ContainsKey($n)) {
                $status = 'Not installed'; $install = $script:CuWingetIds[$n]
                $reason = $n + '.exe was not found: Windows does not include it.'
            }
            else { $status = 'Blocked: exe not found'; $reason = $n + '.exe was not found.' }
        }
        else { $status = 'Not applied'; $level = 'Warn' }
        [void]$list.Add([pscustomobject]@{
                Name = $n; Pack = $pack; Kind = $kind; Target = $target; InProfile = $inProfile; Shadowed = [bool]$c
                Blocked = $blocked; Exe = $exe; Status = $status; Level = $level; Reason = $reason; Install = $install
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
        Title="powercore-unalias" Width="840" Height="800" MinWidth="700" MinHeight="420"
        WindowStartupLocation="CenterScreen" Background="@@Bg@@" Foreground="@@Fg@@"
        FontFamily="Segoe UI" FontSize="13" UseLayoutRounding="True">
  <Window.Resources>
    @@ButtonStyle@@
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="@@Fg@@"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>
    <Style x:Key="TabBtn" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="@@Muted@@"/>
      <Setter Property="BorderBrush" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0,0,0,2"/>
      <Setter Property="Padding" Value="14,7"/>
      <Setter Property="Margin" Value="0,0,4,-1"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" Padding="{TemplateBinding Padding}">
              <ContentPresenter VerticalAlignment="Center"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="FlatBtn" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="@@Muted@@"/>
      <Setter Property="Width" Value="20"/>
      <Setter Property="Margin" Value="0,0,2,0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border Background="{TemplateBinding Background}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Grid Margin="16">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <StackPanel Grid.Row="0" Margin="0,0,0,10">
      <TextBlock Text="powercore-unalias" FontFamily="Consolas" FontSize="20" FontWeight="SemiBold"/>
      <TextBlock x:Name="SubTitle" Foreground="@@Muted@@" FontFamily="Consolas" FontSize="12" Margin="0,3,0,0" TextWrapping="Wrap"/>
    </StackPanel>

    <Border Grid.Row="1" x:Name="Banner" Visibility="Collapsed" Background="@@BannerBg@@" CornerRadius="4" Padding="10,7" Margin="0,0,0,10">
      <TextBlock x:Name="BannerText" TextWrapping="Wrap" FontSize="12"/>
    </Border>

    <Border Grid.Row="2" BorderBrush="@@Border@@" BorderThickness="0,0,0,1" Margin="0,0,0,10">
      <StackPanel x:Name="TabBar" Orientation="Horizontal"/>
    </Border>

    <ContentControl Grid.Row="3" x:Name="PageHost" Focusable="False"/>

    <TextBlock Grid.Row="4" x:Name="NoteText" Foreground="@@Muted@@" TextWrapping="Wrap" FontSize="12" Margin="0,10,0,0"/>

    <Grid Grid.Row="5" Margin="0,12,0,0">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <TextBlock x:Name="StatusText" VerticalAlignment="Center" TextWrapping="Wrap" Margin="0,0,12,0" FontSize="12"/>
      <StackPanel Grid.Column="1" Orientation="Horizontal">
        <Button x:Name="BtnClose" Content="Close"/>
        <Button x:Name="BtnApply" Content="Apply" MinWidth="96" Background="@@Accent@@" Foreground="@@AccentFg@@" BorderBrush="@@Accent@@"/>
      </StackPanel>
    </Grid>
  </Grid>
</Window>
'@
    $x = $x.Replace('@@ButtonStyle@@', (Get-CuButtonStyle))
    foreach ($k in $Theme.Keys) { $x = $x.Replace('@@' + $k + '@@', [string]$Theme[$k]) }
    return $x
}

# --- small UI helpers ------------------------------------------------

function Get-CuBrush {
    param([string]$Level)
    $st = $script:CuState
    return $st.Brush.ConvertFromString([string]$st.Theme[$Level])
}

function New-CuThickness {
    param([double]$L, [double]$T, [double]$R, [double]$B)
    return (New-Object System.Windows.Thickness -ArgumentList $L, $T, $R, $B)
}

function New-CuText {
    param([string]$Text, [string]$Level = 'Fg', [int]$Col = -1, [string]$Font = '')
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $Text
    $tb.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    $tb.Foreground = Get-CuBrush $Level
    $tb.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
    if ($Text) { $tb.ToolTip = $Text }
    if ($Font) { $tb.FontFamily = New-Object System.Windows.Media.FontFamily($Font) }
    if ($Col -ge 0) { [System.Windows.Controls.Grid]::SetColumn($tb, $Col) }
    return $tb
}

function New-CuNote {
    # Wrapped note line; with -Warn it starts with a warning sign in the Warn colour.
    param([string]$Text, [switch]$Warn)
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.TextWrapping = [System.Windows.TextWrapping]::Wrap
    $tb.FontSize = 12
    $tb.Margin = New-CuThickness 0 4 0 0
    if ($Warn) {
        $r = New-Object System.Windows.Documents.Run -ArgumentList ([string][char]0x26A0 + '  ')
        $r.Foreground = Get-CuBrush 'Warn'
        [void]$tb.Inlines.Add($r)
    }
    [void]$tb.Inlines.Add((New-Object System.Windows.Documents.Run -ArgumentList $Text))
    $tb.Foreground = Get-CuBrush 'Muted'
    return $tb
}

function New-CuSmallButton {
    param([string]$Text, $Tag, [scriptblock]$OnClick)
    $b = New-Object System.Windows.Controls.Button
    $b.Content = $Text
    $b.Tag = $Tag
    $b.FontSize = 12
    $b.Padding = New-CuThickness 10 2 10 2
    $b.Margin = New-CuThickness 10 0 0 0
    $b.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    $b.Add_Click($OnClick)
    return $b
}

function New-CuInstallButton {
    # [Install with winget] for a component; Tag = @{ Id = winget id; What = display name }.
    param([string]$Id, [string]$What)
    $b = New-CuSmallButton 'Install with winget' @{ Id = $Id; What = $What } { Start-CuInstall $args[0].Tag.Id $args[0].Tag.What }
    $b.ToolTip = 'winget install --id ' + $Id + ' --exact'
    return $b
}

function New-CuRowGrid {
    # Three columns: command, shadowed by, status.
    $g = New-Object System.Windows.Controls.Grid
    foreach ($w in 160, 220) {
        $cd = New-Object System.Windows.Controls.ColumnDefinition
        $cd.Width = New-Object System.Windows.GridLength -ArgumentList $w
        [void]$g.ColumnDefinitions.Add($cd)
    }
    $cd3 = New-Object System.Windows.Controls.ColumnDefinition
    $cd3.Width = New-Object System.Windows.GridLength -ArgumentList 1, ([System.Windows.GridUnitType]::Star)
    [void]$g.ColumnDefinitions.Add($cd3)
    return $g
}

function Set-CuStatus {
    # Status line; optional link that opens a folder in Explorer with a file selected.
    param([string]$Text, [string]$Level = 'Muted', [string]$LinkText = '', [string]$LinkPath = '')
    $tb = $script:CuState.Ui.StatusText
    $tb.Inlines.Clear()
    [void]$tb.Inlines.Add((New-Object System.Windows.Documents.Run -ArgumentList $Text))
    if ($LinkPath) {
        [void]$tb.Inlines.Add((New-Object System.Windows.Documents.Run -ArgumentList '  '))
        $h = New-Object System.Windows.Documents.Hyperlink
        [void]$h.Inlines.Add((New-Object System.Windows.Documents.Run -ArgumentList $LinkText))
        $h.Tag = $LinkPath
        $h.Foreground = Get-CuBrush 'Accent'
        $h.ToolTip = $LinkPath
        $h.Add_Click({ try { Start-Process explorer.exe ('/select,"' + [string]$args[0].Tag + '"') } catch { } })
        [void]$tb.Inlines.Add($h)
    }
    $tb.Foreground = Get-CuBrush $Level
}

# --- shells, packs and rows ------------------------------------------

function Get-CuProbeNames {
    return @(@($script:CuState.Cu.Names) + @(Get-CuPackNames) | Sort-Object -Unique)
}

function Resolve-CuDetection {
    # Collects the clean-shell results: default shadows, profile path and execution policy of each shell.
    $st = $script:CuState
    foreach ($sh in $st.Shells) {
        $sh.Cmds = @{}; $sh.Policy = ''; $sh.PolicyScope = ''
        if (-not $sh.Available) { $sh.Probe = $null; continue }
        $r = Receive-CuProbe $sh.Probe
        $sh.Probe = $null
        if ($r) {
            $sh.Cmds = $r.Cmds; $sh.Path = $r.Profile; $sh.Policy = $r.Policy; $sh.PolicyScope = $r.PolicyScope
            if ($r.Edition -eq 'Core') {
                $v = @($r.Version -split '\.')
                if ($v.Count -ge 2) { $sh.Label = 'PowerShell ' + $v[0] + '.' + $v[1] }
            }
        }
        elseif ($sh.IsCurrent) {
            # Fallback: this session (the profile may already have removed some aliases).
            $sess = Get-CuConflicts @($st.ProbeNames)
            foreach ($k in $sess.Keys) { $sh.Cmds[$k] = $sess[$k] }
            $pol = Get-CuEffectivePolicy
            $sh.Policy = $pol.Policy; $sh.PolicyScope = $pol.Scope
        }
        else { $sh.Available = $false; $sh.Reason = 'check failed' }
    }
}

function Add-CuPackHeader {
    # Pack title: collapse arrow, group checkbox (three states), description, pack warning,
    # install button when the pack's program is missing. Returns the pack entry.
    # Inactive: this shell has none of the pack's aliases, so the whole pack is dimmed.
    param($Sh, $Pack, $Panel, [bool]$NeedInstall, [bool]$First, [bool]$Inactive = $false)
    $st = $script:CuState
    $entry = @{ Id = $Pack.Id; Shell = $Sh; Rows = (New-Object System.Collections.ArrayList); Check = $null; Arrow = $null }
    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Orientation = [System.Windows.Controls.Orientation]::Horizontal
    $top = 10
    if ($First) { $top = 4 }
    $sp.Margin = New-CuThickness 6 $top 12 3

    $arrow = New-Object System.Windows.Controls.Button
    $arrow.Style = $st.Win.FindResource('FlatBtn')
    $arrow.Tag = $entry
    $arrow.ToolTip = 'Collapse / expand'
    $arrow.Add_Click({ Switch-CuPack $args[0].Tag })
    [void]$sp.Children.Add($arrow)

    $gc = New-Object System.Windows.Controls.CheckBox
    $gc.IsThreeState = $false
    $gc.Tag = $entry
    $name = New-CuText $Pack.Id 'Accent'
    $name.FontWeight = [System.Windows.FontWeights]::SemiBold
    $name.ToolTip = $null
    $gc.Content = $name
    $gc.ToolTip = 'Select / deselect the whole pack'
    $gc.Add_Click({
            $c = $args[0]
            $v = ($c.IsChecked -eq $true)
            foreach ($r in $c.Tag.Rows) { if ($r.Check.IsEnabled) { $r.Check.IsChecked = $v } }
            Update-CuApplyState
        })
    [void]$sp.Children.Add($gc)

    if ($Pack.Desc) {
        $d = New-CuText $Pack.Desc 'Muted'
        $d.FontSize = 12
        $d.Margin = New-CuThickness 10 0 0 0
        [void]$sp.Children.Add($d)
    }
    if ($Inactive) {
        $sp.Opacity = 0.5
        $sp.ToolTip = $Sh.Label + ' has no alias for these commands: they already run the real programs. Nothing to do here.'
        $ni = New-CuText ('not needed in ' + $Sh.Label) 'Muted'
        $ni.FontSize = 12
        $ni.FontStyle = [System.Windows.FontStyles]::Italic
        $ni.Margin = New-CuThickness 14 0 0 0
        $ni.ToolTip = $null
        [void]$sp.Children.Add($ni)
    }
    if ($Pack.Id -eq 'Coreutils' -and -not $NeedInstall) {
        $w = New-CuText ([string][char]0x26A0 + ' wildcards are expanded even inside quotes') 'Warn'
        $w.FontSize = 12
        $w.Margin = New-CuThickness 14 0 0 0
        $w.Cursor = [System.Windows.Input.Cursors]::Help
        $w.ToolTip = "Coreutils expands * ? [ ] in every argument, even when it is quoted or comes from a variable.`n" +
        "ls 'a[1].txt' lists a1.txt, so rm 'a[1].txt' deletes a1.txt instead. rm '*' deletes everything.`n" +
        "Microsoft's own integration (PowerShell 7.4+) protects what you type at the prompt; these aliases do not."
        [void]$sp.Children.Add($w)
    }
    if ($NeedInstall) {
        $n = New-CuText 'not installed' 'Warn'
        $n.FontSize = 12
        $n.Margin = New-CuThickness 14 0 0 0
        [void]$sp.Children.Add($n)
        $ib = New-CuInstallButton $script:CuWingetIds['Coreutils'] 'Coreutils for Windows'
        $ib.ToolTip = 'winget install --id ' + $script:CuWingetIds['Coreutils'] + ' --exact  (the installer asks for UAC)'
        [void]$sp.Children.Add($ib)
    }
    $entry.Check = $gc
    $entry.Arrow = $arrow
    $Sh.Packs[$Pack.Id] = $entry
    [void]$Panel.Children.Add($sp)
    return $entry
}

function Set-CuPackView {
    param($Entry)
    $collapsed = [bool]$Entry.Shell.Collapsed[$Entry.Id]
    if ($collapsed) { $Entry.Arrow.Content = [string][char]0x25B8 } else { $Entry.Arrow.Content = [string][char]0x25BE }
    foreach ($r in $Entry.Rows) {
        if ($collapsed) { $r.Grid.Visibility = [System.Windows.Visibility]::Collapsed }
        else { $r.Grid.Visibility = [System.Windows.Visibility]::Visible }
    }
}

function Switch-CuPack {
    param($Entry)
    $Entry.Shell.Collapsed[$Entry.Id] = -not [bool]$Entry.Shell.Collapsed[$Entry.Id]
    Set-CuPackView $Entry
}

function Add-CuRowUi {
    param($Sh, $Entry, $Item, $Panel)
    $g = New-CuRowGrid
    $g.Margin = New-CuThickness 12 3 12 3
    $g.Background = [System.Windows.Media.Brushes]::Transparent
    # No alias in this shell and nothing in the profile: dimmed, not just disabled.
    if (-not $Item.Shadowed -and -not $Item.InProfile) { $g.Opacity = 0.5 }

    $chk = New-Object System.Windows.Controls.CheckBox
    $chk.Content = $Item.Name
    $chk.Margin = New-CuThickness 22 0 0 0
    $chk.FontFamily = New-Object System.Windows.Media.FontFamily('Consolas')
    $chk.FontWeight = [System.Windows.FontWeights]::SemiBold
    $chk.IsChecked = [bool]$Item.InProfile
    $chk.IsEnabled = ((-not $Item.Blocked) -and (-not $Sh.Access))
    $tip = $Item.Reason
    if (-not $tip -and $Item.Exe) { $tip = 'binds to ' + $Item.Exe }
    if ($tip) {
        $chk.ToolTip = $tip
        $g.ToolTip = $tip
        [System.Windows.Controls.ToolTipService]::SetShowOnDisabled($chk, $true)
    }
    $chk.Add_Click({ Update-CuApplyState })
    [System.Windows.Controls.Grid]::SetColumn($chk, 0)
    [void]$g.Children.Add($chk)

    $tl = 'Fg'
    if (-not $Item.Shadowed) { $tl = 'Muted' }
    [void]$g.Children.Add((New-CuText $Item.Target $tl 1 'Consolas'))

    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Orientation = [System.Windows.Controls.Orientation]::Horizontal
    $s = New-CuText $Item.Status $Item.Level
    if ($Item.Reason) { $s.ToolTip = $Item.Reason }
    [void]$sp.Children.Add($s)
    if ($Item.Install) { [void]$sp.Children.Add((New-CuInstallButton $Item.Install $Item.Name)) }
    [System.Windows.Controls.Grid]::SetColumn($sp, 2)
    [void]$g.Children.Add($sp)

    [void]$Panel.Children.Add($g)
    $row = @{ Item = $Item; Check = $chk; Grid = $g }
    [void]$Sh.Rows.Add($row)
    [void]$Entry.Rows.Add($row)
}

function New-CuPolicyBanner {
    # Execution policy warning for one shell, with [Fix] unless the policy comes from Group Policy.
    param($Sh)
    $b = New-Object System.Windows.Controls.Border
    $b.Background = Get-CuBrush 'BannerBg'
    $b.CornerRadius = New-Object System.Windows.CornerRadius -ArgumentList 4
    $b.Padding = New-CuThickness 10 7 10 7
    $b.Margin = New-CuThickness 0 0 0 8
    $dp = New-Object System.Windows.Controls.DockPanel
    $msg = 'Execution policy ' + $Sh.Policy + ': this profile is not loaded at all, so the commands below have no effect.'
    if ($Sh.PolicyScope -eq 'MachinePolicy' -or $Sh.PolicyScope -eq 'UserPolicy') {
        $msg = $msg + ' It is set by Group Policy (' + $Sh.PolicyScope + ') and cannot be changed here.'
    }
    else {
        $fix = New-CuSmallButton 'Fix' $Sh.Key { Invoke-CuPolicyFix ([string]$args[0].Tag) }
        $fix.ToolTip = 'Runs in ' + $Sh.Label + ':  Set-ExecutionPolicy RemoteSigned -Scope CurrentUser'
        [System.Windows.Controls.DockPanel]::SetDock($fix, [System.Windows.Controls.Dock]::Right)
        [void]$dp.Children.Add($fix)
    }
    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = $msg
    $t.TextWrapping = [System.Windows.TextWrapping]::Wrap
    $t.FontSize = 12
    $t.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    [void]$dp.Children.Add($t)
    $b.Child = $dp
    return $b
}

function New-CuModeChoice {
    # Where the ticked commands run the programs: at the prompt only, or everywhere.
    param($Sh)
    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Orientation = [System.Windows.Controls.Orientation]::Horizontal
    $sp.Margin = New-CuThickness 2 0 0 8
    $lab = New-CuText 'Programs run' 'Muted'
    $lab.ToolTip = $null
    [void]$sp.Children.Add($lab)
    $opts = @(
        @('Prompt', 'at the prompt only', 'Only commands you type at the prompt run the programs. Scripts, functions and modules keep the PowerShell commands, so scripts written for PowerShell keep working.'),
        @('Everywhere', 'everywhere', 'Scripts, functions and modules run the programs too. Scripts written for PowerShell that use ls, cat, rm... may break.'))
    $radios = @()
    foreach ($o in $opts) {
        $rb = New-Object System.Windows.Controls.RadioButton
        $rb.GroupName = 'Mode' + $Sh.Key
        $rb.Content = $o[1]
        $rb.Tag = @{ Shell = $Sh; Mode = $o[0] }
        $rb.ToolTip = $o[2]
        $rb.Foreground = Get-CuBrush 'Fg'
        $rb.Margin = New-CuThickness 14 0 0 0
        $rb.VerticalContentAlignment = [System.Windows.VerticalAlignment]::Center
        $rb.IsChecked = ($Sh.Mode -eq $o[0])
        $rb.IsEnabled = (-not $Sh.Access)
        $rb.Add_Click({ $args[0].Tag.Shell.Mode = $args[0].Tag.Mode; Update-CuApplyState })
        [void]$sp.Children.Add($rb)
        $radios += $rb
    }
    $Sh.ModeRadios = $radios
    return $sp
}

function Build-CuPage {
    # Tab content of one shell: policy banner, profile line, command list, notes.
    param($Sh, [string[]]$Extra)
    $st = $script:CuState
    $Sh.Rows = New-Object System.Collections.ArrayList
    $Sh.Packs = @{}
    $Sh.Access = ''
    $page = New-Object System.Windows.Controls.Grid
    foreach ($h in 'Auto', 'Auto', 'Star', 'Auto') {
        $rd = New-Object System.Windows.Controls.RowDefinition
        if ($h -eq 'Star') { $rd.Height = New-Object System.Windows.GridLength -ArgumentList 1, ([System.Windows.GridUnitType]::Star) }
        else { $rd.Height = [System.Windows.GridLength]::Auto }
        [void]$page.RowDefinitions.Add($rd)
    }

    if (-not $Sh.Available) {
        $box = New-Object System.Windows.Controls.StackPanel
        $box.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Center
        $box.Margin = New-CuThickness 0 40 0 0
        $line = New-Object System.Windows.Controls.StackPanel
        $line.Orientation = [System.Windows.Controls.Orientation]::Horizontal
        if ($Sh.Reason -eq 'not installed') {
            [void]$line.Children.Add((New-CuText ($Sh.Label + ' is not installed.')))
            if ($Sh.Key -eq 'Core') { [void]$line.Children.Add((New-CuInstallButton $script:CuWingetIds['pwsh'] 'PowerShell 7')) }
            [void]$box.Children.Add($line)
            if ($Sh.Key -eq 'Core') {
                [void]$box.Children.Add((New-CuNote 'Looked in PATH, %ProgramFiles%\PowerShell and the WindowsApps alias. If it is installed elsewhere, run this tool from inside it.'))
            }
        }
        else {
            [void]$line.Children.Add((New-CuText ($Sh.Label + ': ' + $Sh.Reason + '.') 'Bad'))
            [void]$box.Children.Add($line)
        }
        [System.Windows.Controls.Grid]::SetRow($box, 2)
        [void]$page.Children.Add($box)
        return $page
    }

    if ($Sh.Policy -eq 'Restricted' -or $Sh.Policy -eq 'AllSigned') {
        $pb = New-CuPolicyBanner $Sh
        [System.Windows.Controls.Grid]::SetRow($pb, 0)
        [void]$page.Children.Add($pb)
    }

    $marked = @()
    $Sh.SavedMode = ''
    try {
        $ptext = (Read-CuProfile $Sh.Path).Text
        $marked = @(Get-CuMarked $ptext)
        $Sh.SavedMode = Get-CuMode $ptext
    }
    catch { $Sh.Access = 'cannot read it: ' + $_.Exception.Message }
    if (-not $Sh.Access) {
        $acc = Test-CuProfileAccess $Sh.Path
        if ($acc) { $Sh.Access = 'not writable: ' + $acc }
    }
    $pl = New-Object System.Windows.Controls.StackPanel
    $pl.Orientation = [System.Windows.Controls.Orientation]::Horizontal
    $pl.Margin = New-CuThickness 2 0 0 8
    [void]$pl.Children.Add((New-CuText 'Profile' 'Muted'))
    $pp = New-CuText $Sh.Path 'Muted' -1 'Consolas'
    $pp.FontSize = 11
    $pp.Margin = New-CuThickness 10 0 0 0
    [void]$pl.Children.Add($pp)
    if ($Sh.Access) {
        $pa = New-CuText $Sh.Access 'Bad'
        $pa.Margin = New-CuThickness 12 0 0 0
        [void]$pl.Children.Add($pa)
    }
    if (-not $Sh.Mode) { $Sh.Mode = $Sh.SavedMode }
    if (-not $Sh.Mode) { $Sh.Mode = 'Prompt' }
    $top = New-Object System.Windows.Controls.StackPanel
    [void]$top.Children.Add($pl)
    [void]$top.Children.Add((New-CuModeChoice $Sh))
    [System.Windows.Controls.Grid]::SetRow($top, 1)
    [void]$page.Children.Add($top)

    # Command list.
    $border = New-Object System.Windows.Controls.Border
    $border.Background = Get-CuBrush 'Panel'
    $border.BorderBrush = Get-CuBrush 'Border'
    $border.BorderThickness = New-CuThickness 1 1 1 1
    $border.CornerRadius = New-Object System.Windows.CornerRadius -ArgumentList 6
    $inner = New-Object System.Windows.Controls.DockPanel
    $hdr = New-CuRowGrid
    $hdr.Margin = New-CuThickness 12 8 12 5
    $i = 0
    foreach ($t in 'Command', 'Shadowed by', 'Status') {
        $tb = New-CuText $t 'Muted' $i
        $tb.FontWeight = [System.Windows.FontWeights]::SemiBold
        if ($i -eq 0) { $tb.Margin = New-CuThickness 22 0 0 0 }
        [void]$hdr.Children.Add($tb)
        $i++
    }
    [System.Windows.Controls.DockPanel]::SetDock($hdr, [System.Windows.Controls.Dock]::Top)
    [void]$inner.Children.Add($hdr)
    $sv = New-Object System.Windows.Controls.ScrollViewer
    $sv.VerticalScrollBarVisibility = [System.Windows.Controls.ScrollBarVisibility]::Auto
    $rows = New-Object System.Windows.Controls.StackPanel
    $rows.Margin = New-CuThickness 0 0 0 6
    $sv.Content = $rows
    [void]$inner.Children.Add($sv)
    $border.Child = $inner
    [System.Windows.Controls.Grid]::SetRow($border, 2)
    [void]$page.Children.Add($border)

    $items = @(Get-CuRows $Sh.Cmds $marked $st.Cu.Bin $Extra $Sh.Label)
    $first = $true
    foreach ($p in $script:CuPacks) {
        $pi = @($items | Where-Object { $_.Pack -eq $p.Id })
        $needInstall = ($p.Id -eq 'Coreutils' -and -not $st.Cu.Installed)
        if ($pi.Count -eq 0 -and -not $needInstall) { continue }
        $inactive = ($pi.Count -gt 0 -and @($pi | Where-Object { $_.Shadowed -or $_.InProfile }).Count -eq 0)
        $entry = Add-CuPackHeader $Sh $p $rows $needInstall $first $inactive
        $first = $false
        foreach ($it in $pi) { Add-CuRowUi $Sh $entry $it $rows }
        Set-CuPackView $entry
    }
    if ($first) {
        $msg = New-CuText 'No command is shadowed by a PowerShell alias or function.' 'Muted'
        $msg.Margin = New-CuThickness 12 10 12 10
        [void]$rows.Children.Add($msg)
    }

    # Notes that apply to every command of this shell.
    $notes = New-Object System.Windows.Controls.StackPanel
    $notes.Margin = New-CuThickness 2 6 0 0
    [void]$notes.Children.Add((New-CuNote -Warn 'Bound commands are native programs: they return text, not objects (ls | Where-Object Length -gt 1MB stops working) and take their own options (ls -la, not ls -Recurse).'))
    if ($Sh.Key -eq 'Desktop') {
        [void]$notes.Children.Add((New-CuNote -Warn ('Windows PowerShell 5.1 drops the double quotes inside the arguments of every native program: echo ''say "hi"'' prints  say hi. PowerShell 7 passes them correctly.')))
    }
    [System.Windows.Controls.Grid]::SetRow($notes, 3)
    [void]$page.Children.Add($notes)
    return $page
}

function Build-CuPages {
    # (Re)builds every tab. Ticks that differ from the profile survive the rebuild.
    $st = $script:CuState
    $keep = @{}
    foreach ($sh in $st.Shells) {
        $k = @{}
        foreach ($r in $sh.Rows) {
            $on = ($r.Check.IsChecked -eq $true)
            if ($on -ne [bool]$r.Item.InProfile) { $k[$r.Item.Name] = $on }
        }
        $keep[$sh.Key] = $k
    }
    $any = @{}
    foreach ($sh in $st.Shells) { foreach ($n in $sh.Cmds.Keys) { $any[$n] = $true } }
    $extra = @(@(Get-CuPackNames) + @($any.Keys) | Sort-Object -Unique)
    foreach ($sh in $st.Shells) {
        $sh.Page = Build-CuPage $sh $extra
        $k = $keep[$sh.Key]
        foreach ($r in $sh.Rows) {
            if ($k.ContainsKey($r.Item.Name) -and $r.Check.IsEnabled) { $r.Check.IsChecked = $k[$r.Item.Name] }
        }
    }
    Show-CuTab $st.Tab
}

function Update-CuTabs {
    $st = $script:CuState
    foreach ($sh in $st.Shells) {
        $b = $sh.TabButton
        if (-not $b) { continue }
        $sel = ($sh.Key -eq $st.Tab)
        $tb = New-Object System.Windows.Controls.TextBlock
        $r = New-Object System.Windows.Documents.Run -ArgumentList $sh.Label
        if ($sel) { $r.FontWeight = [System.Windows.FontWeights]::SemiBold }
        [void]$tb.Inlines.Add($r)
        if ($sh.IsCurrent) {
            $c = New-Object System.Windows.Documents.Run -ArgumentList '  this shell'
            $c.FontSize = 11
            $c.Foreground = Get-CuBrush 'Muted'
            [void]$tb.Inlines.Add($c)
        }
        if ($sh.Pending -gt 0) {
            $d = New-Object System.Windows.Documents.Run -ArgumentList ('  ' + [char]0x2022)
            $d.Foreground = Get-CuBrush 'Accent'
            $d.FontWeight = [System.Windows.FontWeights]::Bold
            [void]$tb.Inlines.Add($d)
            $b.ToolTip = [string]$sh.Pending + ' change(s) not applied'
        }
        else { $b.ToolTip = $sh.Path }
        $b.Content = $tb
        if ($sel) { $b.BorderBrush = Get-CuBrush 'Accent'; $b.Foreground = Get-CuBrush 'Fg' }
        else { $b.BorderBrush = [System.Windows.Media.Brushes]::Transparent; $b.Foreground = Get-CuBrush 'Muted' }
    }
}

function Show-CuTab {
    param([string]$Key)
    $st = $script:CuState
    $st.Tab = $Key
    foreach ($sh in $st.Shells) { if ($sh.Key -eq $Key) { $st.Ui.PageHost.Content = $sh.Page } }
    Update-CuTabs
}

function Update-CuApplyState {
    # Pending changes per shell (ticks that differ from the profile), group checkboxes,
    # tab markers and the Apply (n) button.
    $st = $script:CuState
    $total = 0
    foreach ($sh in $st.Shells) {
        $n = 0
        $on = 0
        foreach ($r in $sh.Rows) {
            if ($r.Check.IsChecked -eq $true) { $on++ }
            if (($r.Check.IsChecked -eq $true) -ne [bool]$r.Item.InProfile) { $n++ }
        }
        # A different mode is a change only if a block exists and stays.
        if ($sh.SavedMode -and $on -gt 0 -and $sh.Mode -ne $sh.SavedMode) { $n++ }
        $sh.Pending = $n
        $total += $n
        foreach ($e in $sh.Packs.Values) {
            $en = @($e.Rows | Where-Object { $_.Check.IsEnabled })
            if ($en.Count -eq 0) { $e.Check.IsEnabled = $false; $e.Check.IsChecked = $false; continue }
            $e.Check.IsEnabled = $true
            $on = @($en | Where-Object { $_.Check.IsChecked -eq $true }).Count
            if ($on -eq 0) { $e.Check.IsChecked = $false }
            elseif ($on -eq $en.Count) { $e.Check.IsChecked = $true }
            else { $e.Check.IsChecked = $null }
        }
    }
    $st.Pending = $total
    Update-CuTabs
    $ui = $st.Ui
    if ($total -gt 0) { $ui.BtnApply.Content = 'Apply (' + $total + ')' } else { $ui.BtnApply.Content = 'Apply' }
    $ui.BtnApply.IsEnabled = (($total -gt 0) -and (-not $st.Busy))
}

function Update-CuHeader {
    $st = $script:CuState
    $cu = $st.Cu
    if (-not $cu.Installed) { $sub = 'Coreutils for Windows: not installed' }
    else {
        $sub = 'Coreutils for Windows: ' + @($cu.Names).Count + ' utilities enabled'
        if ($cu.Source) { $sub = $sub + ' (' + $cu.Source + ')' }
    }
    $st.Ui.SubTitle.Text = $sub
    $warn = New-Object System.Collections.ArrayList
    if ($cu.Installed -and -not $cu.Found) { [void]$warn.Add('Coreutils is installed but no utility is enabled (see: coreutils-manager status).') }
    if ($warn.Count -gt 0) {
        $st.Ui.BannerText.Text = ($warn -join "`n")
        $st.Ui.Banner.Visibility = [System.Windows.Visibility]::Visible
    }
    else { $st.Ui.Banner.Visibility = [System.Windows.Visibility]::Collapsed }
}

# --- actions ------------------------------------------------------------

function Set-CuBusy {
    param([bool]$On, [string]$Text = '')
    $st = $script:CuState
    $st.Busy = $On
    $st.Ui.PageHost.IsEnabled = (-not $On)
    if ($Text) { Set-CuStatus $Text 'Muted' }
    Update-CuApplyState
}

function Start-CuWait {
    # Polls $Test on the UI thread every 400 ms (the window stays responsive); runs $Done once.
    param([scriptblock]$Test, [scriptblock]$Done)
    $st = $script:CuState
    $st.WaitTest = $Test
    $st.WaitDone = $Done
    if (-not $st.Timer) {
        $t = New-Object System.Windows.Threading.DispatcherTimer
        $t.Interval = [TimeSpan]::FromMilliseconds(400)
        $t.Add_Tick({
                $s = $script:CuState
                $ready = $true
                try { $ready = [bool](& $s.WaitTest) } catch { $ready = $true }
                if (-not $ready) { return }
                $s.Timer.Stop()
                try { & $s.WaitDone }
                catch { Set-CuBusy $false; Set-CuStatus ('Error: ' + $_.Exception.Message) 'Bad' }
            })
        $st.Timer = $t
    }
    $st.Timer.Start()
}

function Start-CuReload {
    # After an install or a policy change: refresh PATH, detect again, rebuild the tabs.
    param([string]$Message, [string]$Level = 'Ok')
    $st = $script:CuState
    Update-CuPath
    $st.Cu = Get-CuCoreutils
    foreach ($sh in $st.Shells) {
        if ($sh.Available) { continue }
        $exe = ''
        if ($sh.Key -eq 'Core') { $exe = Find-CuPwsh } else { $exe = Find-CuWinPs }
        if ($exe) { $sh.Exe = $exe; $sh.Available = $true; $sh.Reason = '' }
    }
    $st.ProbeNames = Get-CuProbeNames
    foreach ($sh in $st.Shells) {
        $sh.Probe = $null
        if ($sh.Available) { $sh.Probe = Start-CuProbe $sh.Exe $st.ProbeNames }
    }
    $st.ReloadMsg = $Message
    $st.ReloadLevel = $Level
    $st.WaitUntil = (Get-Date).AddSeconds(25)
    Set-CuBusy $true 'Checking the shells again...'
    Start-CuWait {
        $s = $script:CuState
        if ((Get-Date) -gt $s.WaitUntil) { return $true }
        foreach ($sh in $s.Shells) { if ($sh.Probe -and -not $sh.Probe.Proc.HasExited) { return $false } }
        return $true
    } {
        $s = $script:CuState
        Resolve-CuDetection
        Build-CuPages
        Update-CuHeader
        Set-CuBusy $false
        Set-CuStatus $s.ReloadMsg $s.ReloadLevel
    }
}

function Start-CuInstall {
    # winget runs in its own console window; the GUI stays usable and reloads when it ends.
    param([string]$Id, [string]$What)
    $st = $script:CuState
    if ($st.Busy) { return }
    $w = Get-CuWinget
    if (-not $w) {
        [void](Show-CuMessage ("winget not found.`nInstall 'App Installer' from the Microsoft Store, then run:") 'OK' 'Error' ('winget install --id ' + $Id + ' --exact'))
        return
    }
    $a = 'install --id ' + $Id + ' --exact --source winget --accept-package-agreements --accept-source-agreements'
    try { $p = Start-Process -FilePath $w -ArgumentList $a -PassThru }
    catch { Set-CuStatus ('winget could not start: ' + $_.Exception.Message) 'Bad'; return }
    $null = $p.Handle  # keeps the handle, so that ExitCode is available later
    $st.InstallProc = $p
    $st.InstallWhat = $What
    Set-CuBusy $true ('Installing ' + $What + ' with winget: see its console window.')
    Start-CuWait { $script:CuState.InstallProc.HasExited } {
        $s = $script:CuState
        $code = 0
        try { $code = [int]$s.InstallProc.ExitCode } catch { }
        if ($code -eq 0) { Start-CuReload ($s.InstallWhat + ' installed.') 'Ok' }
        else { Start-CuReload (('winget ended with code 0x{0:X8}: ' -f $code) + $s.InstallWhat + ' may not be installed.') 'Warn' }
    }
}

function Invoke-CuPolicyFix {
    # Set-ExecutionPolicy must run inside the shell it is for: 5.1 and 7 store it separately.
    param([string]$Key)
    $st = $script:CuState
    if ($st.Busy) { return }
    $sh = $null
    foreach ($s in $st.Shells) { if ($s.Key -eq $Key) { $sh = $s } }
    if (-not $sh) { return }
    $out = Invoke-CuQuick $sh.Exe @('-NoProfile', '-NonInteractive', '-Command', '"Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser -Force -ErrorAction Stop"') 30
    if ($null -eq $out) { Start-CuReload ($sh.Label + ': Set-ExecutionPolicy failed.') 'Bad' }
    else { Start-CuReload ($sh.Label + ': execution policy set to RemoteSigned for the current user.') 'Ok' }
}

function Invoke-CuApply {
    # Writes every shell with pending changes. Returns $true if all writes succeeded.
    $st = $script:CuState
    $done = New-Object System.Collections.ArrayList
    $errs = New-Object System.Collections.ArrayList
    $bak = ''
    foreach ($sh in $st.Shells) {
        if ($sh.Pending -eq 0 -or $sh.Access) { continue }
        $sel = @()
        foreach ($r in $sh.Rows) {
            if ($r.Check.IsChecked -ne $true) { continue }
            $sel += [pscustomobject]@{ Kind = $r.Item.Kind; Name = $r.Item.Name; Exe = $r.Item.Exe }
        }
        try {
            $info = Read-CuProfile $sh.Path
            $new = Build-CuText $info.Text $sel $info.Eol $sh.Mode
            $res = Save-CuProfile $info $new
            if ($res.Changed) { $st.Changed = $true }
            if ($res.Backup) { $bak = $res.Backup }
            [void]$done.Add($sh.Label)
        }
        catch { [void]$errs.Add($sh.Label + ': ' + $_.Exception.Message) }
    }
    Build-CuPages
    Update-CuApplyState
    if ($errs.Count -gt 0) {
        $text = 'Error - ' + ($errs -join '  |  ')
        if ($done.Count -gt 0) { $text = 'Saved: ' + ($done -join ', ') + '.  ' + $text }
        Set-CuStatus $text 'Bad'
        return $false
    }
    if ($done.Count -gt 0) {
        $text = 'Saved: ' + ($done -join ', ') + '. Open a new session to use the changes.'
        if ($bak) { Set-CuStatus $text 'Ok' 'Backup' $bak } else { Set-CuStatus $text 'Ok' }
    }
    return $true
}

function Confirm-CuClose {
    # Closing with pending changes: apply, discard or go back.
    param($E)
    $st = $script:CuState
    if (-not $st.Pending) { return }
    $text = [string]$st.Pending + " change(s) not applied.`nApply them before closing?"
    $a = Show-CuMessage $text 'YesNoCancel' 'Warning' '' '' @{ Yes = 'Apply'; No = 'Discard'; Cancel = 'Back' }
    if ($a -eq 'Cancel') { $E.Cancel = $true; return }
    if ($a -eq 'Yes') {
        $ok = $false
        try { $ok = Invoke-CuApply } catch { Set-CuStatus ('Error: ' + $_.Exception.Message) 'Bad' }
        if (-not $ok) { $E.Cancel = $true }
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
    foreach ($n in 'SubTitle', 'Banner', 'BannerText', 'TabBar', 'PageHost', 'NoteText', 'StatusText', 'BtnClose', 'BtnApply') {
        $ui[$n] = $win.FindName($n)
    }
    $st.Ui = $ui
    $st.Busy = $false
    $st.Pending = 0
    $st.Timer = $null
    $wa = [System.Windows.SystemParameters]::WorkArea.Height - 20
    if ($win.Height -gt $wa) { $win.Height = $wa }
    $win.MaxHeight = $wa + 20

    Resolve-CuDetection

    $st.Tab = $st.Shells[0].Key
    foreach ($sh in $st.Shells) {
        $b = New-Object System.Windows.Controls.Button
        $b.Style = $win.FindResource('TabBtn')
        $b.Tag = $sh.Key
        $b.Add_Click({ Show-CuTab ([string]$args[0].Tag) })
        [void]$ui.TabBar.Children.Add($b)
        $sh.TabButton = $b
        if ($sh.IsCurrent) { $st.Tab = $sh.Key }
    }
    $ui.NoteText.Text = 'Each tab edits the profile of its shell: one block (# >>> powercore-unalias >>>) binds the ticked commands to the exact exe shown in their tooltip. Backups: the original profile and the last 3. Changes apply to new sessions.'

    Build-CuPages
    Update-CuHeader
    Update-CuApplyState

    $ui.BtnClose.Add_Click({ $script:CuState.Win.Close() })
    $ui.BtnApply.Add_Click({
            try { [void](Invoke-CuApply) }
            catch { Set-CuStatus ('Error: ' + $_.Exception.Message) 'Bad' }
        })
    $win.Add_Closing({ Confirm-CuClose $args[1] })
    $win.Add_KeyDown({ if ($args[1].Key -eq [System.Windows.Input.Key]::Escape) { $script:CuState.Win.Close() } })

    [void]$win.ShowDialog()
    if ($st.Timer) { $st.Timer.Stop() }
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
    # Boot log for Coreutils and the other shell. Missing components can be installed from the GUI.
    param($St)
    $n = [string]@($St.Cu.Names).Count
    if (-not $St.Cu.Installed) { Write-CuLog '!!' 'coreutils' 'not installed (it can be installed from the list)' }
    else { Write-CuLog 'ok' 'coreutils' ($n + ' utilities enabled - ' + $St.Cu.Bin) }
    foreach ($sh in $St.Shells) {
        if ($sh.IsCurrent) { continue }
        if ($sh.Available) { Write-CuLog 'ok' 'other shell' ($sh.Label + ' - ' + $sh.Exe) }
        else { Write-CuLog '!!' 'other shell' ($sh.Label + ' not found (it can be installed from its tab)') }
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
        $st.Shells = @(Get-CuShells)
        foreach ($sh in $st.Shells) { if ($sh.IsCurrent) { Write-CuLog 'ok' 'shell' ($sh.Label + ' (current)') } }
        $st.Cu = Get-CuCoreutils
        Write-CuBootLog $st

        # Clean-shell checks start now and run while WPF loads.
        Write-CuLog '..' 'probe' 'clean-shell check, loading WPF'
        $st.ProbeNames = Get-CuProbeNames
        foreach ($sh in $st.Shells) {
            $sh.Probe = $null
            if ($sh.Available) { $sh.Probe = Start-CuProbe $sh.Exe $st.ProbeNames }
        }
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
