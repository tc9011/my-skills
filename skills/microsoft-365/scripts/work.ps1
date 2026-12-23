param([Parameter(Mandatory)][ValidateSet('check','fixture','preview')][string]$Mode)
$ErrorActionPreference = 'Stop'
function Emit($data) { ConvertTo-Json -InputObject $data -Depth 8 -Compress }
function Gate($scopes) {
  $needed = @('User.Read','Mail.ReadWrite','Mail.Send','Calendars.ReadWrite')
  $allowed = $needed + @('openid','profile','email','offline_access')
  $missing = @($needed | Where-Object {$_ -notin $scopes}).Count
  $extra = @($scopes | Where-Object {$_ -notin $allowed}).Count
  return @{missing=$missing; unexpected=$extra; scopeMatch=($missing -eq 0 -and $extra -eq 0)}
}
if ($Mode -eq 'check') {
  $manifest = "$HOME/.local/opt/graph-powershell/modules/Microsoft.Graph.Authentication/2.42.0/Microsoft.Graph.Authentication.psd1"
  Import-Module $manifest
  try {
    Connect-MgGraph -Scopes User.Read -ContextScope Process -NoWelcome -WarningAction Stop
    $s = @((Get-MgContext).Scopes | Sort-Object -Unique)
    if (!$s.Count) { throw 'No scopes' }
    Emit (Gate $s)
  } catch { Emit @{status='unverified'}; exit 2 }
  finally { try { Disconnect-MgGraph | Out-Null } catch { Write-Warning 'Disconnect not confirmed' } }
  return
}
function Time($v) {
  if ($v -notmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d(:\d\d)?(Z|[+-]\d\d:\d\d)$') { throw 'Expected ISO time with offset' }
  [DateTimeOffset]::Parse($v, [Globalization.CultureInfo]::InvariantCulture)
}
function RequireFields($fields) {
  foreach ($key in $fields) {
    if ($q[$key] -isnot [string] -or [string]::IsNullOrWhiteSpace($q[$key])) { throw "Missing $key" }
  }
}
try {
  $q = [Console]::In.ReadToEnd() | ConvertFrom-Json -AsHashtable -DateKind String
  RequireFields @('action')
  if ($Mode -eq 'fixture' -and $q.action -eq 'mail') {
    $rows = @(@{subject='Homepage review';sender='alex@example.invalid';received='2026-01-05T09:00:00Z'},@{subject='Release notes';sender='sam@example.invalid';received='2026-01-06T11:00:00Z'})
    $rows = @($rows | Where-Object { $_.subject.Contains([string]$q.keyword,[StringComparison]::OrdinalIgnoreCase) -and (!$q.sender -or $_.sender -eq $q.sender) -and (!$q.start -or (Time $_.received) -ge (Time $q.start)) -and (!$q.end -or (Time $_.received) -lt (Time $q.end)) } | Select-Object -First 10)
    Emit @{source='synthetic';items=$rows}; return
  }
  if ($q.action -in @('calendar','createMeeting','updateMeeting')) {
    RequireFields @('start','end'); $start=Time $q.start; $end=Time $q.end
    if ($end -le $start) { throw 'Invalid interval' }
  }
  if ($Mode -eq 'fixture' -and $q.action -eq 'calendar') {
    $event = @{subject='Demo sync';start='2026-01-05T09:00:00Z';end='2026-01-05T10:00:00Z'}
    $items = @($event | Where-Object { (Time $_.start) -lt $end -and (Time $_.end) -gt $start })
    Emit @{source='synthetic';items=$items}; return
  }
  if ($Mode -ne 'preview') { throw 'Unsupported fixture' }
  $fields=@('action','subject','body','to')
  switch ($q.action) {
    'draft' { RequireFields @('subject','body') }
    'send' { RequireFields @('subject','body','to') }
    'reply' { $fields+='messageId'; RequireFields @('messageId','body','to') }
    'forward' { $fields+='messageId'; RequireFields @('messageId','body','to') }
    'createMeeting' { $fields+=@('start','end','location'); RequireFields @('subject','to') }
    'updateMeeting' { $fields+=@('start','end','location','eventId'); RequireFields @('eventId','subject','to') }
    default { throw 'Unsupported action' }
  }
  foreach ($k in $q.Keys) { if ($k -cnotin $fields -or $q[$k] -isnot [string]) { throw 'Unexpected field' } }
  if ($q.to) { foreach ($address in $q.to.Split(',')) { if ($address.Trim() -notmatch '^[^\s@,;<>]+@[^\s@,;<>]+$') { throw 'Invalid recipient' } } }
  Emit @{mode='preview-only';executed=$false;proposal=$q}
} catch { Emit @{status='invalid input';executed=$false}; exit 1 }
