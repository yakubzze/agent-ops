<#
.SYNOPSIS
  agent-ops - claude sessions

.DESCRIPTION
  Lists your most recent Claude Code sessions from every folder, newest first,
  and resumes the one you pick from the folder it belongs to.

  Claude Code files each session under the folder it was started in, and
  `claude --resume <id>` resumes it only from that folder. From anywhere else
  it prints the cd command to run instead. `/resume` can list every project
  with Ctrl+A, but it also sends you back to the shell to change folder
  (Claude Code 2.1.334, checked 2026-12-03). This does both steps. Your shell
  is back where it was when Claude Code exits.

  It reads Claude Code's session transcripts, an undocumented format, and never
  writes to them. It reads at most the first 64 KiB and the last 256 KiB of a
  transcript, so a large session does not slow it down. Tested with Claude Code
  2.1.322 to 2.1.334. If the format changes, titles go missing or a session
  cannot be placed in a folder; nothing is written either way.

  A session marked with a dot is open in another window. Opening it twice lets
  two windows write to one session, so it asks first, and -Pick refuses.

  Search ignores letter case and the accents of Polish and common Western
  European letters, so "zolw" finds "Żółw".

  Exit codes:
    0  listed, cancelled, or resumed and Claude Code exited 0
    1  the session's folder is gone, claude is not on PATH, the number is not
       in the list, a transcript folder cannot be read, or -Pick chose a
       session that is open elsewhere
    2  invalid input or no Claude Code projects folder
    Otherwise, Claude Code's own exit code.

.PARAMETER Search
  Show only sessions whose title, last prompt or folder contains these words.
.PARAMETER Count
  How many sessions to list. Default 15.
.PARAMETER List
  Print the list and exit.
.PARAMETER Pick
  Resume this number from the list without asking.
.PARAMETER DryRun
  Print the folder and the command instead of starting Claude Code.
.PARAMETER ConfigDir
  Claude Code's configuration folder. Default: $env:CLAUDE_CONFIG_DIR, else ~/.claude.

.EXAMPLE
  pwsh ./scripts/claude-sessions.ps1
.EXAMPLE
  pwsh ./scripts/claude-sessions.ps1 invoice -List
.EXAMPLE
  function cr { & "$HOME/git/agent-ops/scripts/claude-sessions.ps1" @args }   # in $PROFILE
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0, ValueFromRemainingArguments = $true)] [string[]] $Search = @(),
  [int] $Count = 15,
  [switch] $List,
  [int] $Pick = 0,
  [switch] $DryRun,
  [string] $ConfigDir
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$HeadBytes = 64KB
$TailBytes = 256KB
$UuidFileName = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.jsonl$'
$JsonString = '((?:[^"\\]|\\.)*)'
$CwdPattern = [regex] ('"cwd":"' + $JsonString + '"')
# Kept in step with the table in claude-sessions.sh.
$Accents = [ordered] @{
  'ą' = 'a'; 'ć' = 'c'; 'ę' = 'e'; 'ł' = 'l'; 'ń' = 'n'; 'ó' = 'o'; 'ś' = 's'; 'ź' = 'z'; 'ż' = 'z'
  'ä' = 'a'; 'ö' = 'o'; 'ü' = 'u'; 'ß' = 'ss'
  'á' = 'a'; 'à' = 'a'; 'â' = 'a'; 'é' = 'e'; 'è' = 'e'; 'ê' = 'e'; 'ë' = 'e'; 'í' = 'i'; 'î' = 'i'
  'ï' = 'i'; 'ô' = 'o'; 'ú' = 'u'; 'ù' = 'u'; 'û' = 'u'; 'ç' = 'c'; 'ñ' = 'n'
}

if (-not [Console]::IsOutputRedirected) {
  $Dim = "`e[2m"; $Green = "`e[32m"; $Reset = "`e[0m"
} else {
  $Dim = ''; $Green = ''; $Reset = ''
}

# Redirected output from PowerShell is encoded in the console code page (see
# memory-doctor.ps1), which garbles titles and folder names that are not ASCII.
# Redirected, these write UTF-8 bytes instead.
$Utf8 = [Text.UTF8Encoding]::new($false)

function Write-Line {
  param([string] $Text)
  if (-not [Console]::IsOutputRedirected) { Write-Output $Text; return }
  $bytes = $Utf8.GetBytes($Text + "`n")
  $stream = [Console]::OpenStandardOutput()
  $stream.Write($bytes, 0, $bytes.Length)
  $stream.Flush()
}

function Write-ErrorLine {
  param([string] $Text)
  if (-not [Console]::IsErrorRedirected) { [Console]::Error.WriteLine($Text); return }
  $bytes = $Utf8.GetBytes($Text + "`n")
  $stream = [Console]::OpenStandardError()
  $stream.Write($bytes, 0, $bytes.Length)
  $stream.Flush()
}

function Stop-Usage {
  param([Parameter(Mandatory)] [string] $Message)
  Write-ErrorLine ("claude-sessions: $Message")
  Write-ErrorLine ("Usage: claude-sessions.ps1 [words to search] [-Count N] [-List] [-Pick N] [-DryRun] [-ConfigDir DIR]")
  exit 2
}

function Stop-Error {
  param([Parameter(Mandatory)] [string] $Message)
  Write-ErrorLine ("claude-sessions: $Message")
  exit 1
}

function ConvertFrom-JsonText {
  # The raw text between the quotes of a JSON string, decoded.
  param([string] $Raw)
  try { return [string] (ConvertFrom-Json -InputObject ('"' + $Raw + '"')) } catch { return $null }
}

function Get-Slug {
  # Claude Code names a session folder after its working directory this way.
  param([string] $Path)
  return ($Path -replace '[^A-Za-z0-9]', '-')
}

function ConvertTo-Folded {
  param([string] $Text)
  $folded = $Text.ToLowerInvariant()
  foreach ($accent in $Accents.GetEnumerator()) { $folded = $folded.Replace($accent.Key, $accent.Value) }
  return $folded
}

function Get-OneLine {
  param([string] $Text)
  if (-not $Text) { return '' }
  return ($Text -replace '\s+', ' ').Trim()
}

function Read-Bytes {
  param([IO.FileStream] $Stream, [long] $Offset, [long] $Length)
  $buffer = [byte[]]::new($Length)
  [void] $Stream.Seek($Offset, [IO.SeekOrigin]::Begin)
  $total = 0
  while ($total -lt $Length) {
    $read = $Stream.Read($buffer, $total, $Length - $total)
    if ($read -le 0) { break }
    $total += $read
  }
  return [Text.Encoding]::UTF8.GetString($buffer, 0, $total)
}

function Read-Ends {
  # The start and the end of a transcript that Claude Code may be writing to.
  param([string] $Path)
  $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
  $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
  try {
    $length = $stream.Length
    $head = Read-Bytes $stream 0 ([Math]::Min($length, $HeadBytes))
    $tailStart = [Math]::Max(0, $length - $TailBytes)
    $tail = Read-Bytes $stream $tailStart ($length - $tailStart)
    return [pscustomobject] @{ Head = $head; Tail = $tail }
  } finally {
    $stream.Dispose()
  }
}

function Get-Records {
  # The metadata records in a chunk, latest value per field. Partial lines at
  # the chunk edges fail to parse and are skipped.
  param([string] $Chunk, [hashtable] $Into)
  $fields = @{
    '{"type":"custom-title"' = 'customTitle'
    '{"type":"agent-name"'   = 'agentName'
    '{"type":"ai-title"'     = 'aiTitle'
    '{"type":"last-prompt"'  = 'lastPrompt'
    '{"type":"relocated"'    = 'relocatedCwd'
  }
  foreach ($line in $Chunk.Split("`n")) {
    if (-not $line.StartsWith('{"type":"')) { continue }
    foreach ($prefix in $fields.Keys) {
      if (-not $line.StartsWith($prefix)) { continue }
      try { $record = $line | ConvertFrom-Json } catch { break }
      $property = $record.PSObject.Properties[$fields[$prefix]]
      if ($property -and $property.Value) { $Into[$fields[$prefix]] = [string] $property.Value }
      break
    }
  }
}

function Read-Session {
  param([IO.FileInfo] $File)
  $ends = Read-Ends $File.FullName
  $meta = @{}
  Get-Records $ends.Head $meta
  Get-Records $ends.Tail $meta

  $sideTitle = Join-Path (Join-Path $File.DirectoryName $File.BaseName) 'custom-title.json'
  if (-not $meta.ContainsKey('customTitle') -and (Test-Path -LiteralPath $sideTitle -PathType Leaf)) {
    try {
      $property = (Get-Content -LiteralPath $sideTitle -Raw | ConvertFrom-Json).PSObject.Properties['customTitle']
      if ($property -and $property.Value) { $meta['customTitle'] = [string] $property.Value }
    } catch { }
  }

  # Candidate folders, most likely first: a relocation, the latest working
  # directories, then the one the session started in. The right one is named
  # by the folder that holds the transcript.
  $candidates = [Collections.Generic.List[string]]::new()
  if ($meta.ContainsKey('relocatedCwd')) { $candidates.Add($meta['relocatedCwd']) }
  $tailMatches = $CwdPattern.Matches($ends.Tail)
  for ($i = $tailMatches.Count - 1; $i -ge 0; $i--) {
    $value = ConvertFrom-JsonText $tailMatches[$i].Groups[1].Value
    if ($value -and -not $candidates.Contains($value)) { $candidates.Add($value) }
  }
  foreach ($match in $CwdPattern.Matches($ends.Head)) {
    $value = ConvertFrom-JsonText $match.Groups[1].Value
    if ($value -and -not $candidates.Contains($value)) { $candidates.Add($value) }
  }
  if ($candidates.Count -eq 0) { return $null }

  $folderName = $File.Directory.Name
  $cwd = $candidates | Where-Object { (Get-Slug $_) -eq $folderName } | Select-Object -First 1
  if (-not $cwd) { $cwd = $candidates[0] }

  $title = ''
  foreach ($key in 'customTitle', 'agentName', 'aiTitle', 'lastPrompt') {
    if ($meta.ContainsKey($key)) { $title = Get-OneLine $meta[$key]; if ($title) { break } }
  }
  if (-not $title) { return $null }

  return [pscustomobject] @{
    Id       = $File.BaseName
    Cwd      = $cwd
    Title    = $title
    Prompt   = $(if ($meta.ContainsKey('lastPrompt')) { Get-OneLine $meta['lastPrompt'] } else { '' })
    Modified = $File.LastWriteTime
    Process  = 0
  }
}

function Get-RunningSessions {
  # Claude Code records each running session as <config>/sessions/<pid>.json.
  $running = @{}
  $folder = Join-Path $ConfigDir 'sessions'
  if (-not (Test-Path -LiteralPath $folder -PathType Container)) { return $running }
  foreach ($file in @(Get-ChildItem -LiteralPath $folder -File -Filter '*.json' -ErrorAction SilentlyContinue)) {
    try {
      $info = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
      $idProperty = $info.PSObject.Properties['sessionId']
      $processProperty = $info.PSObject.Properties['pid']
      if (-not $idProperty -or -not $processProperty) { continue }
      $processId = [int] $processProperty.Value
      if (Get-Process -Id $processId -ErrorAction SilentlyContinue) { $running[[string] $idProperty.Value] = $processId }
    } catch { }
  }
  return $running
}

function Find-Sessions {
  param([string] $Needle)
  try {
    $folders = @(Get-ChildItem -LiteralPath $projectsDir -Directory)
  } catch {
    Stop-Error "cannot list $projectsDir`: $($_.Exception.Message)"
  }
  $files = foreach ($folder in $folders) {
    try {
      Get-ChildItem -LiteralPath $folder.FullName -File -Filter '*.jsonl' | Where-Object { $_.Name -match $UuidFileName }
    } catch {
      Stop-Error "cannot list $($folder.FullName): $($_.Exception.Message)"
    }
  }
  $files = @($files | Sort-Object LastWriteTimeUtc -Descending)

  $folded = ConvertTo-Folded $Needle
  $running = Get-RunningSessions
  $found = [Collections.Generic.List[object]]::new()
  $seen = @{}
  $script:unreadable = 0
  foreach ($file in $files) {
    if ($found.Count -ge $Count) { break }
    if ($seen.ContainsKey($file.BaseName)) { continue }
    $seen[$file.BaseName] = $true
    try { $session = Read-Session $file } catch { $script:unreadable++; continue }
    if (-not $session) { continue }
    if ($folded) {
      $haystack = ConvertTo-Folded ($session.Title + "`n" + $session.Prompt + "`n" + $session.Cwd)
      if (-not $haystack.Contains($folded)) { continue }
    }
    if ($running.ContainsKey($session.Id)) { $session.Process = $running[$session.Id] }
    $found.Add($session)
  }
  return , $found
}

function Format-Age {
  param([datetime] $When)
  $span = (Get-Date) - $When
  if ($span.TotalMinutes -lt 1) { return 'now' }
  if ($span.TotalHours -lt 1) { return '{0} min' -f [int] [Math]::Floor($span.TotalMinutes) }
  if ($span.TotalDays -lt 1) { return '{0} h' -f [int] [Math]::Floor($span.TotalHours) }
  return '{0} d' -f [int] [Math]::Floor($span.TotalDays)
}

function Get-FolderLabel {
  param([string] $Path)
  $trimmed = $Path.TrimEnd('\', '/')
  if ($trimmed -eq $HOME.TrimEnd('\', '/')) { return '~' }
  $cut = $trimmed.LastIndexOfAny([char[]] '\/')
  if ($cut -lt 0) { return $Path }
  return $trimmed.Substring($cut + 1)
}

function Limit-Text {
  param([string] $Text, [int] $Width, [switch] $FromEnd)
  if ($Text.Length -le $Width) { return $Text.PadRight($Width) }
  if ($Width -le 1) { return $Text.Substring(0, [Math]::Max(0, $Width)) }
  if ($FromEnd) { return [char] 0x2026 + $Text.Substring($Text.Length - $Width + 1) }
  return $Text.Substring(0, $Width - 1) + [char] 0x2026
}

function Show-Sessions {
  param($Sessions)
  $width = 100
  if (-not [Console]::IsOutputRedirected) {
    try { $width = [Console]::WindowWidth } catch { $width = 100 }
  }
  $width = [Math]::Max($width, 50)
  $labels = @($Sessions | ForEach-Object { Get-FolderLabel $_.Cwd })
  $folderWidth = [Math]::Min(24,($labels | Measure-Object -Property Length -Maximum).Maximum)
  # number(3) gap(2) age(6) gap(1) dot(1) gap(1) title gap(2) folder, one spare column
  $titleWidth = [Math]::Max(10, $width - 17 - $folderWidth)
  $anyRunning = $false
  $anyMissing = $false
  for ($i = 0; $i -lt $Sessions.Count; $i++) {
    $session = $Sessions[$i]
    $dot = ' '
    if ($session.Process) {
      $dot = "$Green$([char] 0x25CF)$Reset"; $anyRunning = $true
    } elseif (-not (Test-Path -LiteralPath $session.Cwd -PathType Container)) {
      $dot = "$Dim$([char] 0x00D7)$Reset"; $anyMissing = $true
    }
    $age = (Format-Age $session.Modified).PadRight(6)
    # The last prompt, dimmed, fills the room a short title leaves.
    $title = Limit-Text $session.Title $titleWidth
    if ($session.Prompt -and $session.Prompt -ne $session.Title -and $session.Title.Length + 8 -le $titleWidth) {
      $title = $session.Title + ' · ' + $Dim + (Limit-Text $session.Prompt ($titleWidth - $session.Title.Length - 3)) + $Reset
    }
    $folder = (Limit-Text $labels[$i] $folderWidth -FromEnd).TrimEnd()
    Write-Line ('{0,3}  {1}{2}{3} {4} {5}  {1}{6}{3}' -f ($i + 1), $Dim, $age, $Reset, $dot, $title, $folder)
  }
  if ($anyRunning) { Write-Line "     $Green$([char] 0x25CF)$Reset open in another window" }
  if ($anyMissing) { Write-Line "     $Dim$([char] 0x00D7)$Reset folder no longer exists" }
  if ($script:unreadable) { Write-Line "     $($script:unreadable) transcript(s) could not be read and are not listed." }
}

function Resume-Session {
  param($Session, [bool] $Asked)
  if (-not (Test-Path -LiteralPath $Session.Cwd -PathType Container)) {
    Stop-Error "the folder of this session no longer exists: $($Session.Cwd)"
  }
  if ($Session.Process) {
    $warning = "This session is open in another window (process $($Session.Process)). Opening it here too lets two windows write to one session."
    if (-not $Asked) { Stop-Error "$warning Close it there first." }
    Write-Host $warning
    $answer = Read-Host 'Open it here anyway? [y/N]'
    if ($answer -notmatch '^(y|yes|t|tak)$') { exit 0 }
  }
  if ($DryRun) {
    Write-Line "cd $($Session.Cwd)"
    Write-Line "claude --resume $($Session.Id)"
    exit 0
  }
  if (-not (Get-Command claude -ErrorAction SilentlyContinue)) { Stop-Error 'claude is not on PATH.' }
  Write-Host "Resuming `"$($Session.Title)`" in $($Session.Cwd)"
  Push-Location -LiteralPath $Session.Cwd
  try {
    & claude --resume $Session.Id
    $code = $LASTEXITCODE
  } finally {
    Pop-Location
  }
  exit $code
}

# --- arguments ---------------------------------------------------------------
foreach ($word in $Search) {
  if ($word.StartsWith('-')) { Stop-Usage "unknown option: $word" }
}
if ($Count -lt 1) { Stop-Usage '-Count must be 1 or more.' }
if ($Pick -lt 0) { Stop-Usage '-Pick must be 1 or more.' }
if ($List -and $Pick) { Stop-Usage '-List and -Pick cannot be combined.' }

if (-not $ConfigDir) {
  $ConfigDir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' }
}
$projectsDir = Join-Path $ConfigDir 'projects'
if (-not (Test-Path -LiteralPath $projectsDir -PathType Container)) {
  Stop-Usage "no Claude Code projects folder at $projectsDir"
}

# --- list, pick, resume ------------------------------------------------------
$needle = ($Search -join ' ').Trim()
$interactive = -not $List -and -not $Pick
while ($true) {
  $sessions = Find-Sessions $needle
  if ($sessions.Count -eq 0) {
    if ($needle) { Write-Line "No sessions match `"$needle`"." } else { Write-Line "No Claude Code sessions under $projectsDir." }
    if (-not $interactive) { exit $(if ($Pick) { 1 } else { 0 }) }
  } else {
    if ($needle) { Write-Line "Sessions matching `"$needle`", newest first:" } else { Write-Line 'Recent Claude Code sessions, newest first:' }
    Show-Sessions $sessions
    if ($List) { exit 0 }
  }

  if ($Pick) {
    $choice = [string] $Pick
  } else {
    $choice = (Read-Host 'Number to resume, words to search, Enter to quit').Trim()
  }
  if (-not $choice) { exit 0 }
  if ($choice -notmatch '^\d+$') { $needle = $choice; continue }
  $number = [int] $choice
  if ($number -lt 1 -or $number -gt $sessions.Count) {
    if ($Pick) { Stop-Error "there is no session number $number in the list." }
    Write-Line "There is no session number $number."
    continue
  }
  Resume-Session $sessions[$number - 1] $interactive
}
