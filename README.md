# powercore-unalias

**Make `ls`, `cat`, `rm`, `curl` & co. run the real programs in PowerShell, not the built-in aliases.**

```text
PS> ls -la
Get-ChildItem: A parameter cannot be found that matches parameter name 'la'.

PS> curl --version                    # Windows PowerShell 5.1
Invoke-WebRequest: The remote name could not be resolved: '--version'
```

You installed `ls.exe` and you have `curl.exe`, yet PowerShell runs `Get-ChildItem` and
`Invoke-WebRequest`. This script fixes that in your PowerShell profile, and you pick the commands
in a small GUI.

---

## Why this happens

PowerShell resolves a command name in this order:

**alias → function → cmdlet → external executable**

So the alias `ls` (→ `Get-ChildItem`) always wins over `ls.exe`, wherever it sits in `PATH`.
Typing `ls.exe` works, but nobody wants to type that.

On Linux and macOS, PowerShell leaves these aliases out so that the native tools run. On Windows
they are still defined, in both Windows PowerShell 5.1 and PowerShell 7.

## Where it comes from

This project started as **coreutils-unalias**. When Microsoft released
[Coreutils for Windows](https://github.com/microsoft/coreutils) (`winget install Microsoft.Coreutils`),
the commands arrived, but the PowerShell aliases hiding half of them stayed. Coreutils' own
PowerShell integration (PowerShell 7.4+ only) rewrites what you *type* at the prompt. It does not
remove the aliases, so:

- scripts, functions and `pwsh -Command ...` still get `Get-ChildItem` for `ls`;
- Windows PowerShell 5.1 is not covered at all.

The same problem turned out to be wider than Coreutils (`curl` is the classic case), so the tool
was renamed and now works in **packs**.

## Packs

| Pack | Commands | Bound to | Shells |
|---|---|---|---|
| **Coreutils** | `cat` `cp` `echo` `ls` `mkdir` `mv` `pwd` `rm` `rmdir` `sleep` `sort` `tee` | `<Coreutils>\bin\<name>.exe` | 5.1, 7 |
| **Network** | `curl` `wget` | the `curl.exe` / `wget.exe` found in `PATH` (Windows ships `curl.exe` since Windows 10 1803) | 5.1 only: PowerShell 7 dropped these aliases |

The Coreutils list is not hard-coded. The tool asks `coreutils-manager status` which utilities are
enabled, then checks a clean shell (`-NoProfile`) to see which of them are actually shadowed. If you
disable a utility in Coreutils, it disappears from the list.

## Quick start

Run this from the PowerShell whose profile you want to change:

```powershell
irm https://raw.githubusercontent.com/baso/powercore-unalias/main/powercore-unalias.ps1 | iex
```

Then:

1. If Coreutils for Windows is missing, the tool offers to install it with winget. You can also
   continue without it and use only the Network pack.
2. Tick the commands you want back.
3. Choose the target profiles: the current shell, and optionally the other one
   (Windows PowerShell 5.1 ⇄ PowerShell 7).
4. Click **Apply** and open a new session.

No administrator rights needed (only the Coreutils installer asks for UAC).

## What it writes

One block at the end of your profile (or in place of the previous one):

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

- **Bound to the exact executable.** It does not depend on `PATH` order, or on `PATH` at all.
- **Safe if the program goes away.** A missing exe is skipped, and its PowerShell alias stays.
- **Editable.** The table at the top is plain data: add or remove names by hand and the tool
  picks them up next time. It reads the block without running it.
- **Your profile is left alone.** Everything outside the markers stays byte-identical, and
  encoding (UTF-8 with or without BOM, UTF-16, ANSI) and line endings are preserved. The block's
  variables are removed at the end, so it does not clutter your session.
- **Careful writes.** The tool runs a syntax check before writing, keeps a timestamped backup
  (`<profile>.powercore-unalias_<date>.bak`, last 3 kept), writes through a temp file and reads the
  result back to verify it.

### Undo

Untick the commands and click **Apply**, or delete the block (markers included) from your profile
(`notepad $PROFILE`). You can also restore one of the backups.

## Things to know

- **These are native programs now.** `ls` gives you text, not objects: `ls | Where-Object Length -gt 1MB`
  and `ls -Recurse` stop working. This is also why scripts meant for Windows are better off with the
  full cmdlet names (`Get-ChildItem` rather than `ls`): the cmdlets are still there, only the short
  names changed.
- **Quoted wildcards get expanded.** PowerShell does not expand `*` itself. It passes it to the
  program, and Coreutils expands it without knowing it was quoted. So `rm '*'` deletes everything,
  exactly like `rm *`. Microsoft's integration works around this for interactive input. A plain alias
  cannot.
- **It works together with Coreutils' own integration.** In PowerShell 7.4+, the interactive rewrite
  from Coreutils still applies to what you type. This script covers everything else (scripts,
  functions, `Get-Command`, 5.1). The two use different markers and never touch each other's block.
- **Execution policy.** If it is `Restricted` or `AllSigned`, your profile is not loaded at all. The
  tool warns you and shows the fix (`Set-ExecutionPolicy RemoteSigned -Scope CurrentUser`).

### Windows PowerShell 5.1

5.1 is harder on native programs than PowerShell 7:

- **Text piped into a program.** By default 5.1 sends it as ASCII, so `'è' | sort` gives `?`. In
  the 5.1 profile, the tool also sets `$OutputEncoding` to UTF-8, so piped text arrives intact.
  PowerShell 7 already uses UTF-8 and is left as it is.
- **Quotes inside arguments are lost** (`echo 'say "hi"'` prints `say hi`). This is how 5.1 builds
  command lines, and a profile setting cannot fix it. PowerShell 7 passes them correctly.

## Requirements

- Windows 10/11
- Windows PowerShell 5.1 and/or PowerShell 7+
- An STA session for the GUI. This is the default.

## Roadmap

More packs. The candidates come from aliases that are known to shadow real programs:

- **Windows tools:** `sc` → `sc.exe` (5.1), `fc` → `fc.exe`, `where` → `where.exe`, `more` → `more.com` (5.1), `write` → `write.exe`
- **Developer tools:** `diff` (Git / MSYS2 / Vim), `cpp` (GCC), `r` (R)
