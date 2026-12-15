<#
  End-to-end test of the Newsletter Studio installer and in-app updater on a fresh Windows runner.
  Run by .github/workflows/e2e.yml, one -Step per workflow step, in this order:

    preflight     the runner is clean (no LibreOffice, no Newsletter Studio) and the FROM release exists
    install       the FROM installer, silently, as published; LibreOffice must come with it
    plant         operator data the updates must never touch (issue_state.json, a marker, .env, an issue)
    start         the app through the stub launcher, as the desktop shortcut starts it
    office-check  one real LibreOffice job through the app: "check" the planted issue (no Claude/Gemini)
    snapshot      fingerprints of every data file (Issues except _logs, and the .env)
    update        wait for TO to be the latest release, install it in the app, verify, data untouched
    rollback      wait for BROKEN to be latest, install it, verify the rollback to TO, not offered again
    collect       stop the app and gather every log into $RUNNER_TEMP\e2e\artifacts (always runs)

  Environment: FROM_VERSION, TO_VERSION, BROKEN_VERSION, WAIT_MINUTES, GITHUB_REPOSITORY, GH_TOKEN,
  RUNNER_TEMP, GITHUB_WORKSPACE. State between steps lives in files under $RUNNER_TEMP\e2e.
  Windows PowerShell 5.1, like the stub launcher itself.
#>
param([Parameter(Mandatory = $true)][string]$Step)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$Repo = $env:GITHUB_REPOSITORY
$From = $env:FROM_VERSION
$To = $env:TO_VERSION
$Broken = $env:BROKEN_VERSION
$WaitMinutes = [int]$env:WAIT_MINUTES
$Root = Join-Path $env:LOCALAPPDATA 'Programs\Newsletter Studio'
$Stub = Join-Path $Root 'Newsletter Studio.cmd'
$AppPython = Join-Path $Root 'app\python\python.exe'
$Issues = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Newsletter Studio\Issues'
$EnvFile = Join-Path $env:LOCALAPPDATA 'Newsletter Studio\.env'
$Work = Join-Path $env:RUNNER_TEMP 'e2e'
$InstallLog = Join-Path $Work 'install.log'
$SnapshotFile = Join-Path $Work 'snapshot.txt'
$Base = 'http://127.0.0.1:8765'
$LoProgram = 'C:\Program Files\LibreOffice\program'
$Label = 'December 2026'  # the planted issue: e2e\December 2026 Newsletter.odg (no client data in it)
New-Item -ItemType Directory -Force -Path $Work | Out-Null

function Fail([string]$Message) {
  Write-Host "::error::$Message"
  throw $Message
}

function Assert([bool]$Condition, [string]$Message) {
  if (-not $Condition) { Fail "not true: $Message" }
  Write-Host "ok: $Message"
}

# One HTTP call to the app with curl.exe (status code and body, never throws on a 4xx/5xx).
function Invoke-App([string]$Method, [string]$Path, [int]$TimeoutSec = 30) {
  $out = Join-Path $Work 'api-body.txt'
  Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue
  $code = & curl.exe -s --noproxy '*' -m $TimeoutSec -o $out -w '%{http_code}' -X $Method "$Base$Path"
  $body = ''
  if (Test-Path -LiteralPath $out) { $body = Get-Content -Raw -LiteralPath $out }
  return [pscustomobject]@{ Status = [int]$code; Body = $body }
}

function Get-UpdateState {
  # The app's first answer waits on its own GitHub check (5 s per step), hence the long timeout.
  $r = Invoke-App GET '/api/update' 60
  if ($r.Status -ne 200) { return $null }
  return $r.Body | ConvertFrom-Json
}

function Wait-Until([int]$Seconds, [string]$What, [scriptblock]$Condition) {
  $deadline = (Get-Date).AddSeconds($Seconds)
  while ((Get-Date) -lt $deadline) {
    $value = & $Condition
    if ($value) { return $value }
    Start-Sleep -Seconds 3
  }
  Fail "timed out after $Seconds s waiting for: $What"
}

# gh with its exit code in $LASTEXITCODE. 5.1 turns a native program's redirected stderr into errors,
# which 'Stop' would make fatal, so this one scope runs with 'Continue'.
function Invoke-Gh {
  $ErrorActionPreference = 'Continue'
  & gh @args 2>$null
}

function Test-AppAnswers { return (Invoke-App GET '/api/status' 5).Status -eq 200 }

function Start-App {
  # Exactly what the desktop shortcut runs: the stub, in a console of its own, from the install folder.
  Write-Host "starting the app through $Stub"
  Start-Process -FilePath $env:ComSpec -ArgumentList "/c `"$Stub`"" -WorkingDirectory $Root | Out-Null
  $deadline = (Get-Date).AddSeconds(240)
  while ((Get-Date) -lt $deadline) {
    if (Test-AppAnswers) { Write-Host 'the app answers'; return }
    Start-Sleep -Seconds 3
  }
  # The console it ran in is gone with its output; an import error at least shows here.
  Write-Host 'the app did not answer; trying its import directly for a clue:'
  $ErrorActionPreference = 'Continue'  # stderr is the clue here, not a reason to stop
  Push-Location $env:USERPROFILE
  try { & $AppPython -B -c 'import gcstudio.server; print("import ok")' 2>&1 | ForEach-Object { Write-Host "  $_" } } finally { Pop-Location }
  Fail 'the app did not answer on /api/status within 240 s'
}

# The app's server and the consoles running the launchers; never the updater (it runs from updater\).
function Stop-App {
  $procs = @(Get-CimInstance Win32_Process | Where-Object {
      ($_.ExecutablePath -and $_.ExecutablePath -eq $AppPython) -or
      ($_.Name -eq 'cmd.exe' -and $_.CommandLine -and $_.CommandLine -like '*Newsletter Studio.cmd*') })
  foreach ($p in $procs) {
    Write-Host "stopping $($p.Name) $($p.ProcessId)"
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
  }
  $deadline = (Get-Date).AddSeconds(30)
  while ((Test-AppAnswers) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 1 }
  if (Test-AppAnswers) { Fail 'the app still answers after being stopped' }
}

function Restart-App { Stop-App; Start-App }

function Read-Text([string]$Path) { return (Get-Content -Raw -LiteralPath $Path).Trim() }

function Get-Result {
  $f = Join-Path $Root 'update-result.json'
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  try { return Get-Content -Raw -LiteralPath $f | ConvertFrom-Json } catch { return $null }
}

# Polls GitHub (authenticated, so the app's unauthenticated quota is left alone) until vVERSION is latest.
function Wait-Latest([string]$Version) {
  Write-Host "waiting up to $WaitMinutes min for v$Version to be the latest release of $Repo"
  $deadline = (Get-Date).AddMinutes($WaitMinutes)
  while ((Get-Date) -lt $deadline) {
    $tag = Invoke-Gh api "repos/$Repo/releases/latest" --jq '.tag_name'
    if ($LASTEXITCODE -eq 0 -and $tag -eq "v$Version") { Write-Host "v$Version is the latest release"; return }
    Start-Sleep -Seconds 20
  }
  Fail "v$Version did not become the latest release within $WaitMinutes min"
}

# The app checks GitHub once per start, so each try is a fresh start. A few tries ride out GitHub's
# cache of "latest" and a refused unauthenticated call.
function Wait-Offered([string]$Version) {
  for ($try = 1; $try -le 5; $try++) {
    Restart-App
    $u = Get-UpdateState
    if ($u -and $u.available -and $u.version -eq $Version) { Write-Host "the app offers $Version"; return }
    Write-Host "try ${try}: the app offers no $Version yet ($($u | ConvertTo-Json -Compress))"
    Show-AppLog 'No update offered|Update check failed'
    Start-Sleep -Seconds 30
  }
  Fail "the app did not offer $Version after 5 starts"
}

function Show-AppLog([string]$Pattern) {
  $log = Get-ChildItem -LiteralPath (Join-Path $Issues '_logs') -File -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime | Select-Object -Last 1
  if ($log) { Select-String -LiteralPath $log.FullName -Pattern $Pattern | Select-Object -Last 3 | ForEach-Object { Write-Host "  app log: $($_.Line)" } }
}

# "relative path = sha256" for every data file: the issues (bar the app's own _logs) and the keys file.
function Get-DataFingerprint {
  $lines = @()
  foreach ($f in Get-ChildItem -LiteralPath $Issues -Recurse -File -Force) {
    $rel = $f.FullName.Substring($Issues.Length + 1)
    if ($rel -like '_logs\*') { continue }
    $lines += "Issues\$rel = $((Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash)"
  }
  $lines += ".env = $((Get-FileHash -LiteralPath $EnvFile -Algorithm SHA256).Hash)"
  return @($lines | Sort-Object)
}

function Assert-DataUntouched {
  $before = @(Get-Content -LiteralPath $SnapshotFile)
  $now = Get-DataFingerprint
  $diff = @(Compare-Object -ReferenceObject $before -DifferenceObject $now)
  if ($diff.Count -gt 0) { $diff | Format-Table -AutoSize | Out-String | Write-Host }
  Assert ($diff.Count -eq 0) "all $($before.Count) data files are exactly as before"
}

function Show-UpdateLog {
  $f = Join-Path $Root 'update.log'
  if (Test-Path -LiteralPath $f) { Write-Host '--- update.log'; Get-Content -LiteralPath $f | Write-Host }
}

switch ($Step) {
  'preflight' {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $admin = ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $sys = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System').PSObject.Properties
    # The installer elevates msiexec with ShellExec 'runas': silent only when UAC will not prompt.
    foreach ($n in 'EnableLUA', 'ConsentPromptBehaviorAdmin', 'PromptOnSecureDesktop') {
      if ($sys[$n]) { Write-Host "UAC $n = $($sys[$n].Value)" } else { Write-Host "UAC $n not set" }
    }
    Write-Host "user $($id.Name), administrator: $admin, session: $([Diagnostics.Process]::GetCurrentProcess().SessionId)"
    Assert (-not (Test-Path -LiteralPath (Join-Path $LoProgram 'soffice.exe'))) 'LibreOffice is not on the runner yet (the installer must bring it)'
    Assert (-not (Test-Path -LiteralPath $Root)) 'Newsletter Studio is not installed yet'
    Invoke-Gh release view "v$From" --repo $Repo | Out-Null
    Assert ($LASTEXITCODE -eq 0) "release v$From exists"
  }

  'install' {
    $exe = Join-Path $Work "NewsletterStudioSetup-$From.exe"
    Invoke-Gh release download "v$From" --repo $Repo --pattern "NewsletterStudioSetup-$From.exe" --dir $Work --clobber
    Assert ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $exe)) "downloaded the v$From installer"
    $started = Get-Date
    $p = Start-Process -FilePath $exe -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$InstallLog`"" -Wait -PassThru
    Write-Host "installer exit code $($p.ExitCode) after $([int]((Get-Date) - $started).TotalSeconds) s"
    if (Test-Path -LiteralPath $InstallLog) {
      Select-String -LiteralPath $InstallLog -Pattern 'LibreOffice|msiexec|download' | ForEach-Object { Write-Host "  setup log: $($_.Line)" }
    }
    Assert ($p.ExitCode -eq 0) 'the installer succeeded'
    Assert ((Read-Text (Join-Path $Root 'app\RELEASE')) -eq $From) "app\RELEASE is $From"
    Assert (Test-Path -LiteralPath $Stub) 'the stub launcher is installed'
    Assert (Test-Path -LiteralPath $AppPython) 'the bundled Python is installed'
    $desktop = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Newsletter Studio.lnk'
    Assert (Test-Path -LiteralPath $desktop) 'the desktop shortcut exists'
    # No admin: the installer unpacks a private LibreOffice into <install>\libreoffice and writes READY last.
    $Private = Join-Path $env:LOCALAPPDATA 'Programs\Newsletter Studio\libreoffice'
    Assert ([bool](Select-String -LiteralPath $InstallLog -Pattern 'tar finished with code 0' -Quiet)) 'the installer unpacked the private LibreOffice'
    Assert ((Test-Path -LiteralPath (Join-Path $Private 'program\soffice.exe')) -and (Test-Path -LiteralPath (Join-Path $Private 'program\python.exe'))) 'the private LibreOffice (soffice.exe and its python.exe) is in place'
    Assert ((Get-Content -LiteralPath (Join-Path $Private 'READY') -Raw).Trim().Length -eq 64) 'the private LibreOffice carries its READY mark'
    Assert (-not (Test-Path -LiteralPath (Join-Path $LoProgram 'soffice.exe'))) 'nothing was installed system-wide (no admin step)'
    Write-Host "LibreOffice version: $((Get-Item -LiteralPath (Join-Path $Private 'program\soffice.exe')).VersionInfo.ProductVersion)"
  }

  'plant' {
    New-Item -ItemType Directory -Force -Path (Join-Path $Issues $Label) | Out-Null
    $marker = [guid]::NewGuid().ToString()
    Set-Content -LiteralPath (Join-Path $Issues 'e2e-marker.txt') -Value $marker -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $Issues 'issue_state.json') -Encoding UTF8 -Value (
      @{ e2e_marker = $marker; last_quiz = @{ question = 'e2e question'; answer = 'e2e answer' }; history = @() } | ConvertTo-Json)
    Copy-Item -LiteralPath (Join-Path $env:GITHUB_WORKSPACE "e2e\$Label Newsletter.odg") -Destination (Join-Path $Issues "$Label\$Label Newsletter.odg")
    New-Item -ItemType Directory -Force -Path (Split-Path $EnvFile) | Out-Null
    Set-Content -LiteralPath $EnvFile -Encoding ASCII -Value "ANTHROPIC_API_KEY=e2e-not-a-key`r`nGEMINI_API_KEY=e2e-not-a-key"
    Get-ChildItem -LiteralPath $Issues -Recurse | ForEach-Object { Write-Host "  planted: $($_.FullName)" }
  }

  'start' { Start-App }

  'office-check' {
    # POST /api/issue/<label>/check: the app (bundled Python) drives LibreOffice (its own Python worker)
    # to measure the drawing and export the working PDF. Offline from Claude and Gemini.
    if (-not (Test-AppAnswers)) {
      Write-Host '::warning::the app started in the previous step is gone (the runner ended it?); starting it again'
      Start-App
    }
    $r = Invoke-App POST "/api/issue/$([uri]::EscapeDataString($Label))/check" 600
    Write-Host "check answered $($r.Status): $($r.Body)"
    Show-AppLog 'Check|LibreOffice|failed'
    Assert ($r.Status -eq 200) 'the LibreOffice check succeeded'
    Assert (($r.Body | ConvertFrom-Json).pdf_remade -eq $true) 'the app says the PDF was remade'
    $pdf = Join-Path $Issues "$Label\$Label Newsletter.pdf"
    Assert (Test-Path -LiteralPath $pdf) 'the working PDF exists'
    $head = [IO.File]::ReadAllBytes($pdf)[0..3]
    Assert (([Text.Encoding]::ASCII.GetString($head) -eq '%PDF') -and (Get-Item -LiteralPath $pdf).Length -gt 100KB) 'it is a real PDF of some size'
    Assert (Test-Path -LiteralPath (Join-Path $Issues "$Label\working copy.json")) 'the working copy was recorded'
  }

  'snapshot' {
    $fp = Get-DataFingerprint
    Set-Content -LiteralPath $SnapshotFile -Value $fp -Encoding UTF8
    $fp | ForEach-Object { Write-Host "  $_" }
    Assert ($fp.Count -ge 5) "fingerprinted $($fp.Count) data files"
  }

  'update' {
    Wait-Latest $To
    Wait-Offered $To
    $r = Invoke-App POST '/api/update' 900  # downloads and unpacks the release before answering
    Write-Host "POST /api/update answered $($r.Status): $($r.Body)"
    Assert ($r.Status -eq 202) 'the app accepted the update'
    $res = Wait-Until 600 "update-result.json for $To" { $x = Get-Result; if ($x -and $x.version -eq $To) { $x } }
    Show-UpdateLog
    Assert ($res.outcome -eq 'ok') "update-result.json says $To ok (it says $($res.outcome))"
    $u = Wait-Until 180 "the app to answer as $To" { $x = Get-UpdateState; if ($x -and $x.current -eq $To) { $x } }
    Assert (-not $u.last_failed) 'no failed update is reported'
    Assert ((Read-Text (Join-Path $Root 'app\RELEASE')) -eq $To) "app\RELEASE is $To"
    Assert ((Read-Text (Join-Path $Root 'app.previous\RELEASE')) -eq $From) "app.previous\RELEASE is $From"
    Assert (-not (Test-Path -LiteralPath (Join-Path $Root 'update-pending'))) 'no update is left pending'
    Assert (-not (Test-Path -LiteralPath (Join-Path $Root 'app.staging'))) 'the staging folder is gone'
    Assert ((Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{C14FB965-1164-4370-A2DA-96D8CFF5EA90}_is1').DisplayVersion -eq $To) "installed programs show $To"
    Assert-DataUntouched
  }

  'rollback' {
    Wait-Latest $Broken
    Wait-Offered $Broken
    $r = Invoke-App POST '/api/update' 900
    Write-Host "POST /api/update answered $($r.Status): $($r.Body)"
    Assert ($r.Status -eq 202) 'the app accepted the broken update'
    # The updater gives the new version 120 s to answer, then rolls back and starts the previous one.
    $res = Wait-Until 900 "update-result.json for $Broken" { $x = Get-Result; if ($x -and $x.version -eq $Broken) { $x } }
    Show-UpdateLog
    Assert ($res.outcome -eq 'rolled_back') "update-result.json says $Broken rolled_back (it says $($res.outcome))"
    $u = Wait-Until 240 "the app to answer as $To again" { $x = Get-UpdateState; if ($x -and $x.current -eq $To) { $x } }
    Assert ([bool]$u.last_failed) "the app reports the failed update: $($u.last_failed)"
    Assert (-not $u.available) "$Broken is not offered again"
    Assert ((Read-Text (Join-Path $Root 'app\RELEASE')) -eq $To) "app\RELEASE is $To again"
    $failed = @(Get-ChildItem -LiteralPath $Root -Directory -Filter 'app.failed-*')
    Assert ($failed.Count -eq 1) 'exactly one failed copy is kept (app.failed-<time>)'
    Assert ((Read-Text (Join-Path $failed[0].FullName 'RELEASE')) -eq $Broken) "$($failed[0].Name) holds $Broken"
    Assert (-not (Test-Path -LiteralPath (Join-Path $Root 'update-pending'))) 'no update is left pending'
    Assert ([bool](Select-String -LiteralPath (Join-Path $Root 'update.log') -Pattern "Version $([regex]::Escape($Broken)) did not answer" -Quiet)) 'the updater logged that the new version did not answer'
    # A fresh start asks GitHub again: the failed version must still not be offered.
    Restart-App
    $u = Get-UpdateState
    Assert ($u -and $u.current -eq $To -and -not $u.available -and [bool]$u.last_failed) "after a restart: still $To, $Broken not offered, failure still reported"
    # ...and for the right reason, not because GitHub refused the check (a rate limit also offers nothing).
    $why = "version $([regex]::Escape($Broken)) failed here before \(rolled_back\); not offered again"
    $log = Join-Path $Issues '_logs\studio.log'
    Assert ([bool](Select-String -LiteralPath $log -Pattern $why -Quiet)) "the app log says $Broken is withheld because it failed here"
    Assert-DataUntouched
  }

  'collect' {
    try { Stop-App } catch { Write-Host "could not stop the app: $_" }
    $out = Join-Path $Work 'artifacts'
    New-Item -ItemType Directory -Force -Path $out | Out-Null
    foreach ($f in @($InstallLog, (Join-Path $Root 'update.log'), (Join-Path $Root 'update-result.json'), $SnapshotFile)) {
      if (Test-Path -LiteralPath $f) { Copy-Item -LiteralPath $f -Destination $out }
    }
    $logs = Join-Path $Issues '_logs'
    if (Test-Path -LiteralPath $logs) { Copy-Item -LiteralPath $logs -Destination (Join-Path $out 'app-logs') -Recurse }
    if (Test-Path -LiteralPath $Root) {
      Get-ChildItem -LiteralPath $Root -Force | Format-Table Name, LastWriteTime -AutoSize | Out-String -Width 200 |
        Set-Content -LiteralPath (Join-Path $out 'install-folder.txt')
    }
    Get-ChildItem -LiteralPath $out -Recurse | ForEach-Object { Write-Host "  collected: $($_.FullName)" }
  }

  default { Fail "unknown step $Step" }
}

# A successful step ends with 0 whatever the last native call (curl, gh) returned: the runner exits with $LASTEXITCODE.
exit 0
