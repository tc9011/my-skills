# Run in a separate pwsh -NoProfile process. No network, SDK, dialogs or files.
$ErrorActionPreference='Stop'
$env:M365_CLIENT_ID=$null; $env:M365_TENANT_ID=$null
$global:PSModuleAutoLoadingPreference='None'
Microsoft.PowerShell.Core\Import-Module Microsoft.PowerShell.Utility
function Import-Module {}
function Connect-MgGraph {}
function Disconnect-MgGraph { $script:closed++ }
function Set-MgRequestContext {}
$ok=@('User.Read','Mail.ReadWrite','Mail.Send','Calendars.ReadWrite')
$grants=$ok
function Get-MgContext { @{Account='test@example.invalid';Scopes=$grants;Environment='Global';AuthType='Delegated'} }
function Invoke-MgGraphRequest {
  $script:calls++
  $script:sent=$params
  if ($params.Method -ne 'GET') { $script:writes++; if ($timeout) { throw 'timeout' }; return @{id='fake'} }
  if ($params.Uri -like '*/events/*') { return @{type='singleInstance';isOrganizer=$true;isCancelled=$false;'@odata.etag'='v1';attendees=@(@{emailAddress=@{address='a@example.invalid'}})} }
  if ($params.Uri -like '*/messages/*') {return @{isDraft=$false;from=@{emailAddress=@{address='a@example.invalid'}}} }
  @{value=@()}
}
function Assert($pass,$description) { if (!$pass) {throw "Failed: $description"}; $script:tests++ }
. "$PSScriptRoot/work.ps1" check | Out-Null
function ConfirmWrite { $script:prompts++; $approve }
function RunPlan($x) { $script:calls=0;$script:writes=0;$script:prompts=0;$script:closed=0; $r=Invoke-Live $x | ConvertFrom-Json; Assert ($closed -eq 1) 'cleanup'; $r }
$plan=New-ReadPlan @{action='mail';keyword="O'Neil&x";sender='a@example.invalid';start='2026-01-01T08:00+08:00'}
Assert ($plan.path.Contains('O%27%27Neil%26x') -and $plan.path.Contains('00%3A00%3A00Z')) 'escaping and UTC'
foreach ($grants in @(@('User.Read'),($ok+'other'))) { $r=RunPlan $plan; Assert (!$r.scopeMatch -and !$calls) 'scope refusal' }
$grants=$ok
foreach ($x in @($plan,(New-ReadPlan @{action='read';messageId='abc='}),(New-ReadPlan @{action='calendar';start='2026-01-01T00:00Z';end='2026-01-02T00:00Z'}))) { $r=RunPlan $x; Assert ($r.source -eq 'graph' -and $calls -eq 1 -and !$writes -and !$prompts) 'read' }
foreach ($action in 'draft','send','reply','forward','createMeeting','updateMeeting') {
  $q=@{action=$action;to='a@example.invalid';messageId='abc';eventId='xyz';start='2026-01-01T00:00Z';end='2026-01-02T00:00Z'}
  if ($action -notin 'reply','forward') {$q.subject='测试'}
  if ($action -ne 'updateMeeting') {$q.body='text'}
  $p=New-WritePlan $q; $approve=$false; $r=RunPlan $p
  Assert ($r.status -eq 'cancelled' -and !$writes -and $prompts -eq 1) "cancel $action"
  $approve=$true; $r=RunPlan $p
  Assert ($r.status -eq 'accepted' -and $writes -eq 1 -and $prompts -eq 1) "accept $action"
  if ($action -eq 'updateMeeting') {Assert ($sent.Headers['If-Match'] -eq 'v1' -and $sent.Method -eq 'PATCH' -and $sent.Body -notmatch 'attendees') 'preserve attendees'}
  if ($action -in 'reply','updateMeeting') { $q.to='other@example.invalid'; $r=RunPlan (New-WritePlan $q); Assert (!$writes -and !$prompts -and $r.status -eq 'request-blocked') 'target mismatch' }
}
$timeout=$true; $r=RunPlan (New-WritePlan @{action='send';subject='x';body='y';to='a@example.invalid'}); Assert ($writes -eq 1 -and $r.status -like 'outcome-unknown*') 'no retry'
"$tests assertions passed"
