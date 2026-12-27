# powercore-unalias

**Run Coreutils for Windows (`ls`, `cat`, `rm`…) and `curl` as the real programs in Windows PowerShell 5.1 and PowerShell 7, not as the built-in aliases.**

```text
PS> ls -la
Get-ChildItem: A parameter cannot be found that matches parameter name 'la'.
```

This is a small tool for a small niche: people who move between Linux and Windows and want the
familiar command names to behave the same in both. It gives those names back to the real programs,
in your PowerShell profile, through a small GUI. That is a trade: PowerShell loses some of its own
conveniences on those names, and Coreutils expands wildcards even inside quotes, so `rm '*'`
deletes everything. Read [Before you use it](#before-you-use-it) first.

## Run it

From Windows PowerShell 5.1 or PowerShell 7:

```powershell
irm https://github.com/baso/powercore-unalias/releases/latest/download/powercore-unalias.ps1 | iex
```

1. Pick a tab: **Windows PowerShell 5.1** or **PowerShell 7**. Each tab edits that shell's own
   profile, whichever shell you started the tool from.
2. Tick the commands that should be unaliased. Anything missing (Coreutils for Windows, `wget`,
   PowerShell 7) can be installed right from the list with winget.
3. Choose where the programs run:
   - **at the prompt only** (default): what you type gets the programs, while scripts, functions
     and modules keep the PowerShell commands;
   - **everywhere**: scripts, functions and modules get the programs too.
4. Click **Apply** and open a new session.

To undo, untick and **Apply** again. No administrator rights needed (only the Coreutils installer
asks for UAC).

The commands come in packs:

| Pack | Commands | Shells |
|---|---|---|
| **Coreutils** | `cat` `cp` `echo` `ls` `mkdir` `mv` `pwd` `rm` `rmdir` `sleep` `sort` `tee` | 5.1, 7 |
| **Network** | `curl` `wget` | 5.1 only: PowerShell 7 no longer has these aliases |

The Coreutils list follows the utilities you have enabled in
[Coreutils for Windows](https://github.com/microsoft/coreutils).

## Before you use it

Once a name points to a native program, it behaves like that program, not like PowerShell. With
**at the prompt only** this applies to what you type. With **everywhere** it also applies to
scripts, functions and modules, including those written by others for PowerShell, which may break.

- **Your own functions count as functions.** With **at the prompt only**, a helper in your profile
  such as `function clean { rm -rf build }` still gets `Remove-Item`, which does not know `-rf`.
  Write `rm.exe` inside it, or choose **everywhere**.
- **Scripts don't see the variables these commands create.** With **at the prompt only**, scripts
  reach the cmdlets through a stand-in function, so a variable created by name (`tee -Variable`,
  `-OutVariable`, `-ErrorVariable`, `curl -SessionVariable` in 5.1) stays inside it. Scripts that
  need one should use the full cmdlet name (`Tee-Object`, `Invoke-WebRequest`).
- **Text instead of objects.** The programs return plain text and take their own options:
  `Get-Process | sort CPU` and `rm -Recurse` stop working. The cmdlets are still there under their
  full names (`Sort-Object`, `Remove-Item`). Accented characters can also come back garbled when
  PowerShell reads that text (`$x = cat notes.txt`), unless the console uses UTF-8 (`chcp 65001`).
- **Wildcards are expanded even inside quotes.** Coreutils expands `*`, `?` and `[ ]` in every
  argument, quoted or not. So `rm 'photo[1].jpg'` deletes `photo1.jpg` instead, if there is one,
  and `rm '*'` deletes everything.
- **Windows PowerShell 5.1 is harder on native programs.** It drops double quotes inside arguments
  (`echo 'say "hi"'` prints `say hi`), and no setting fixes that. It also sends piped text as ASCII
  (`'è' | sort` gives `?`): this one the tool fixes in the 5.1 profile.
- **Execution policy.** With `Restricted` or `AllSigned`, the profile is not loaded at all. The tab
  of that shell warns you and its **Fix** button runs `Set-ExecutionPolicy RemoteSigned -Scope CurrentUser`
  in that shell.

## Why this project

I was excited about [Coreutils for Windows](https://github.com/microsoft/coreutils). I installed
it, typed `ls -la`, and got a `Get-ChildItem` error: the PowerShell aliases still came first. This
project started right there, as **coreutils-unalias**. Then I noticed the same thing with `curl` in
Windows PowerShell 5.1, so the tool grew into packs and got a new name.

Coreutils has its own PowerShell integration, and it is a good one: it rewrites what you type at
the prompt so that the real programs run, and it handles quoting better than an alias can. It covers
the prompt of PowerShell 7.4+. This tool also covers Windows PowerShell 5.1 and the other packs,
and, if you want, scripts and functions too. The two work fine together.

## How it works

PowerShell resolves a name as **alias → function → cmdlet → program**, so an alias always wins over
the program with the same name. The tool writes one block at the end of your profile that binds
each chosen name to the exact program file, without relying on `PATH`. With **at the prompt only**,
the binding is a *private* alias: only the prompt sees it, and everything else gets a function that
runs the original cmdlet. Aliases that point to one of these names, such as `md` → `mkdir`, keep
the PowerShell command.

```powershell
# >>> powercore-unalias >>>
# Written by powercore-unalias. The table can be edited by hand; the rest is rewritten on every Apply.
$__pcu = [ordered]@{
    'C:\Program Files\coreutils\bin' = 'cat', 'cp', 'echo', 'ls', 'mkdir', 'mv', 'pwd', 'rm', 'rmdir', 'sleep', 'sort', 'tee'
    'C:\Windows\system32'            = 'curl'
}
# Prompt: only commands typed at the prompt run the programs; scripts, functions and modules
# keep the PowerShell commands. Everywhere: they run the programs too.
$__pcuMode = 'Prompt'
# Prompt mode: scripts, functions and modules get a function that runs the original command.
$__pcuProxy = 'begin { $__pcuArgs = $args; $__pcuStep = { & ''@CMD@'' @__pcuArgs }.GetSteppablePipeline($MyInvocation.CommandOrigin); $__pcuStep.Begin($MyInvocation.ExpectingInput) } process { if ($MyInvocation.ExpectingInput) { $__pcuStep.Process($_) } } end { $__pcuStep.End() }'
foreach ($__pcuDir in $__pcu.Keys) {
    foreach ($__pcuName in $__pcu[$__pcuDir]) {
        $__pcuExe = Join-Path $__pcuDir "$__pcuName.exe"
        if (-not (Test-Path -LiteralPath $__pcuExe)) { continue }
        $__pcuOld = Get-Alias -Name $__pcuName -ErrorAction SilentlyContinue
        if ($__pcuOld -and $__pcuOld.Definition -eq $__pcuExe) { $__pcuOld = $null }
        $__pcuFn = Get-Item "Function:$__pcuName" -ErrorAction SilentlyContinue
        # Aliases of this name (md -> mkdir) keep the PowerShell command.
        foreach ($__pcuAl in @(Get-Alias | Where-Object { $_.Definition -eq $__pcuName })) {
            Remove-Item "Alias:$($__pcuAl.Name)" -Force -ErrorAction SilentlyContinue
            if ($__pcuOld) { Set-Alias -Name $__pcuAl.Name -Value $__pcuOld.Definition -Scope Global }
            elseif ($__pcuFn) { Set-Item "Function:global:$($__pcuAl.Name)" $__pcuFn.ScriptBlock }
        }
        if ($__pcuMode -eq 'Prompt') {
            if ($__pcuOld) { Set-Item "Function:global:$__pcuName" ([scriptblock]::Create($__pcuProxy.Replace('@CMD@', $__pcuOld.Definition.Replace("'", "''")))) }
            # A private alias is seen only at the prompt.
            Remove-Item "Alias:$__pcuName" -Force -ErrorAction SilentlyContinue
            Set-Alias -Name $__pcuName -Value $__pcuExe -Option Private
        }
        else {
            Remove-Item "Alias:$__pcuName", "Function:$__pcuName" -Force -ErrorAction SilentlyContinue
            Set-Alias -Name $__pcuName -Value $__pcuExe
        }
    }
}
# Windows PowerShell 5.1 sends piped text to native programs as ASCII: use UTF-8 instead.
if ($PSVersionTable.PSEdition -eq 'Desktop') { $OutputEncoding = New-Object System.Text.UTF8Encoding($false) }
Remove-Variable __pcu, __pcuMode, __pcuProxy, __pcuDir, __pcuName, __pcuExe, __pcuOld, __pcuFn, __pcuAl -ErrorAction SilentlyContinue
# <<< powercore-unalias <<<
```

The table at the top and the mode can be edited by hand: the tool reads them back without running
the block. If you uninstall a program, the block skips its commands and PowerShell's own ones stay
in place, so nothing breaks. The rest of the profile is left untouched, the original profile and
the last 3 versions are kept as backups, and you can always delete the block yourself.

## Requirements

- Windows 10/11
- Windows PowerShell 5.1 and/or PowerShell 7+

## License

[MIT](LICENSE). This is an independent project, not affiliated with or endorsed by Microsoft.
