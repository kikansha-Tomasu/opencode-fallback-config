param(
  [string]$WorkDir = "$env:TEMP\opencode\ime-paste-verify",
  [string]$LogPath = "$env:TEMP\opencode\ime-paste-verify.log",
  [string]$GitBash = "$env:LOCALAPPDATA\Programs\Git\git-bash.exe",
  [string]$Suffix = '2c07551'
)

# ASCII-only script. Japanese test text is built from Unicode code points so
# Windows PowerShell 5.1 cannot mojibake a BOM-less UTF-8 script literal.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class ImePasteVerify {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, IntPtr pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool attach);
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
}
'@

$script:hwnd = [IntPtr]::Zero
function Log([string]$line) {
  Add-Content -Path $LogPath -Value $line -Encoding ascii
  Write-Output $line
}
function CodePoints([string]$s) {
  return ([string]::Join(',', ([char[]]$s | ForEach-Object { [int][char]$_ })))
}
function LockForeground([IntPtr]$h) {
  $fg = [ImePasteVerify]::GetForegroundWindow()
  if ($fg -eq $h) { return $true }
  $fgTid = [ImePasteVerify]::GetWindowThreadProcessId($fg, [IntPtr]::Zero)
  $me = [ImePasteVerify]::GetCurrentThreadId()
  [ImePasteVerify]::AttachThreadInput($me, $fgTid, $true) | Out-Null
  [ImePasteVerify]::ShowWindow($h, 9) | Out-Null
  [ImePasteVerify]::BringWindowToTop($h) | Out-Null
  [ImePasteVerify]::SetForegroundWindow($h) | Out-Null
  [ImePasteVerify]::AttachThreadInput($me, $fgTid, $false) | Out-Null
  Start-Sleep -Milliseconds 700
  return ([ImePasteVerify]::GetForegroundWindow() -eq $h)
}
function EnsureTarget() {
  if ($script:hwnd -eq [IntPtr]::Zero) { Log 'NO_TARGET'; exit 3 }
  if (-not (LockForeground $script:hwnd)) { Log 'FOCUS_LOCK_FAILED'; exit 2 }
}
function Tap([byte]$vk) {
  EnsureTarget
  [ImePasteVerify]::keybd_event($vk,0,0,[UIntPtr]::Zero); Start-Sleep -Milliseconds 100
  [ImePasteVerify]::keybd_event($vk,0,2,[UIntPtr]::Zero); Start-Sleep -Milliseconds 250
}
function Combo([byte]$m,[byte]$v,[int]$holdMs=120) {
  EnsureTarget
  [ImePasteVerify]::keybd_event($m,0,0,[UIntPtr]::Zero); Start-Sleep -Milliseconds 80
  [ImePasteVerify]::keybd_event($v,0,0,[UIntPtr]::Zero); Start-Sleep -Milliseconds $holdMs
  [ImePasteVerify]::keybd_event($v,0,2,[UIntPtr]::Zero)
  [ImePasteVerify]::keybd_event($m,0,2,[UIntPtr]::Zero); Start-Sleep -Milliseconds 600
}

Set-Content -Path $LogPath -Value '' -Encoding ascii
$token = 'CtrlV' + [char]0x691C + [char]0x8A3C + $Suffix
$expectedCp = CodePoints $token
Log ('EXPECTED_CP=' + $expectedCp)
if (-not (Test-Path -LiteralPath $GitBash -PathType Leaf)) { Log 'GITBASH_NOT_FOUND'; exit 4 }
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$oldClip = $null
try { $oldClip = Get-Clipboard -Raw -ErrorAction Stop } catch {}
$before = @(Get-Process mintty -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
$launcher = Start-Process -FilePath $GitBash -ArgumentList @("--cd=$WorkDir") -PassThru
Log ('LAUNCHER_PID=' + $launcher.Id)
try {
  Start-Sleep -Seconds 5
  $mine = @(Get-Process mintty -ErrorAction SilentlyContinue | Where-Object { $before -notcontains $_.Id })
  if ($mine.Count -eq 0) { Log 'MINTTY_NOT_FOUND'; exit 1 }
  $p = $mine[0]
  Log ('MINTTY_PID=' + $p.Id)
  $deadline = (Get-Date).AddSeconds(15)
  do {
    $fresh = Get-Process -Id $p.Id -ErrorAction SilentlyContinue
    if ($fresh -and $fresh.MainWindowHandle -ne [IntPtr]::Zero) { $p = $fresh; break }
    Start-Sleep -Milliseconds 500
  } while ((Get-Date) -lt $deadline)
  if ($p.MainWindowHandle -eq [IntPtr]::Zero) { Log 'WINDOW_HANDLE_TIMEOUT'; exit 6 }
  $script:hwnd = $p.MainWindowHandle
  EnsureTarget
  Log 'FOCUS_LOCKED'

  Set-Clipboard -Value 'opencode'
  Combo 0x11 0x56
  Tap 0x0D
  Start-Sleep -Seconds 14
  Log 'OPENCODE_LAUNCH_SENT'

  $env:IME_VERIFY_MIN_TIME_MS = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds().ToString()
  EnsureTarget
  Set-Clipboard -Value $token
  $clipCp = CodePoints (Get-Clipboard -Raw)
  Log ('CLIPBOARD_CP=' + $clipCp)
  if ($clipCp -ne $expectedCp) { Log 'CLIPBOARD_MISMATCH'; exit 5 }
  Combo 0x11 0x56
  Start-Sleep -Milliseconds 900
  Tap 0x0D
  Log 'PASTE_SUBMIT_SENT'
  Start-Sleep -Seconds 4
  $dbVerifier = Join-Path $PSScriptRoot 'ime-db-verify.py'
  if (Test-Path -LiteralPath $dbVerifier -PathType Leaf) {
    $dbOut = & python $dbVerifier $Suffix 2>&1
    $dbRc = $LASTEXITCODE
    foreach ($line in $dbOut) { Log ('DB ' + $line) }
    Log ('DB_VERIFY_RC=' + $dbRc)
    if ($dbRc -ne 0) { Log 'DB_MISMATCH'; exit 7 }
  } else {
    Log 'DB_VERIFIER_NOT_FOUND'
    exit 8
  }
} finally {
  if ($script:hwnd -ne [IntPtr]::Zero) {
    try {
      $p2 = Get-Process -Id $p.Id -ErrorAction Stop
      if (-not $p2.HasExited) { $p2.CloseMainWindow() | Out-Null }
    } catch {}
  }
  if ($oldClip -ne $null) { try { Set-Clipboard -Value $oldClip } catch {} }
  Log 'CLEANUP_DONE'
}
