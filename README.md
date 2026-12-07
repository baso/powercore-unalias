# powercore-unalias

**Run Coreutils for Windows (`ls`, `cat`, `rm`…) and `curl` as the real programs in Windows PowerShell 5.1 and PowerShell 7, not as the built-in aliases.**

```text
PS> ls -la
Get-ChildItem: A parameter cannot be found that matches parameter name 'la'.

PS> curl --version                    # Windows PowerShell 5.1
Invoke-WebRequest: The remote name could not be resolved: '--version'
```

This is a small tool for a small niche: people who move between Linux and Windows and want
`ls -la` to mean the same thing in both. It gives the short names back to the real programs, in
your PowerShell profile, through a small GUI. That is a trade: PowerShell loses some of its own
conveniences on those names. Read [Before you use it](#before-you-use-it) first.

## Run it

From Windows PowerShell 5.1 or PowerShell 7:

```powershell
irm https://raw.githubusercontent.com/baso/powercore-unalias/main/powercore-unalias.ps1 | iex
```

1. Pick a tab: **Windows PowerShell 5.1** or **PowerShell 7**. Each tab edits that shell's own
   profile, whichever shell you started the tool from.
2. Tick the commands you want back. Anything missing (Coreutils for Windows, `wget`,
   PowerShell 7) can be installed right from the list with winget.
3. Click **Apply** and open a new session.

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

Once a name points to a native program, it behaves like that program, not like PowerShell:

- **Text, not objects.** `ls | Where-Object Length -gt 1MB` and `ls -Recurse` stop working. The
  cmdlets are still there, only the short names changed: in scripts meant for Windows, use the full
  names (`Get-ChildItem`). For the same reason, accented characters can come back garbled when
  PowerShell reads that text (`$x = cat notes.txt`), unless the console uses UTF-8 (`chcp 65001`).
- **Coreutils expands wildcards even inside quotes.** PowerShell passes `*`, `?` and `[ ]` to the
  program as they are, and Coreutils expands them without knowing they were quoted or came from a
  variable. So `rm 'photo[1].jpg'` deletes `photo1.jpg` instead, if there is one, and `rm '*'`
  deletes everything.
- **Windows PowerShell 5.1 is harder on native programs.** It drops the double quotes inside
  arguments (`echo 'say "hi"'` prints `say hi`), and no setting fixes that. It also sends piped
  text as ASCII (`'è' | sort` gives `?`): this one the tool fixes in the 5.1 profile.
- **Execution policy.** With `Restricted` or `AllSigned`, the profile is not loaded at all. The tab
  of that shell warns you and offers a **Fix** (`Set-ExecutionPolicy RemoteSigned -Scope CurrentUser`).

## Why this project

I was excited about [Coreutils for Windows](https://github.com/microsoft/coreutils)
(`winget install Microsoft.Coreutils`). I installed it, typed `ls -la`, and got a `Get-ChildItem`
error: the PowerShell aliases still came first. This project started right there, as
**coreutils-unalias**.

Coreutils has its own PowerShell integration, and it is a good one: it rewrites what you type at
the prompt so that the real programs run, and it even keeps quoted wildcards literal. It covers the
interactive prompt of PowerShell 7.4+, so scripts, functions and Windows PowerShell 5.1 still get
the aliases. This tool covers those cases, and the two work fine together.

Then I noticed the same thing with `curl` in 5.1, so the tool grew into packs and got a new name.

## How it works

PowerShell resolves a name as **alias → function → cmdlet → program**, so the alias `ls` always
wins over `ls.exe`. The tool writes one block at the end of your profile that removes the alias
and binds the name to the exact program:

```powershell
# >>> powercore-unalias >>>
# Written by powercore-unalias. The table can be edited by hand; the rest is rewritten on every Apply.
$__pcu = [ordered]@{
    'C:\Program Files\coreutils\bin' = 'cat', 'cp', 'echo', 'ls', 'mkdir', 'mv', 'pwd', 'rm', 'rmdir', 'sleep', 'sort', 'tee'
    'C:\Windows\system32'            = 'curl'
}
foreach ($__pcuDir in $__pcu.Keys) {
    foreach ($__pcuName in $__pcu[$__pcuDir]) {
        $__pcuExe = Join-Path $__pcuDir "$__pcuName.exe"
        if (Test-Path -LiteralPath $__pcuExe) {
            Remove-Item "Alias:$__pcuName", "Function:$__pcuName" -Force -ErrorAction SilentlyContinue
            Set-Alias -Name $__pcuName -Value $__pcuExe
        }
    }
}
# Windows PowerShell 5.1 sends piped text to native programs as ASCII: use UTF-8 instead.
if ($PSVersionTable.PSEdition -eq 'Desktop') { $OutputEncoding = New-Object System.Text.UTF8Encoding($false) }
Remove-Variable __pcu, __pcuDir, __pcuName, __pcuExe -ErrorAction SilentlyContinue
# <<< powercore-unalias <<<
```

If a program goes away, its line is skipped and the PowerShell alias stays. The rest of the profile
is left byte-identical, a backup is kept (last 3), and the table can be edited by hand. You can
also delete the block yourself (`notepad $PROFILE`).

## Requirements

- Windows 10/11
- Windows PowerShell 5.1 and/or PowerShell 7+
