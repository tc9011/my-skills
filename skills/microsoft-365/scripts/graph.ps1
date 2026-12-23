# No raw URL, method, header, or Graph body is accepted from the caller.
function Escape($v) { [uri]::EscapeDataString([string]$v) }
function ItemId($v) {
  if ($v -cnotmatch '\A[A-Za-z0-9_+=/-]{1,2048}\z') { throw 'Bad item ID' }
  Escape $v
}
function Utc($v) { (Time $v).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ') }
function New-ReadPlan($q) {
  $keys = switch -CaseSensitive ($q.action) {
    'mail' { 'keyword','sender','start','end' }
    'calendar' { 'start','end' }
    'read' { 'messageId' }
    default { throw 'Bad action' }
  }
  foreach ($k in $q.Keys) {
    if (($k -cne 'action' -and $k -cnotin $keys) -or $q[$k] -isnot [string] -or !$q[$k].Trim()) { throw 'Bad field' }
  }
  if ($q.start -and $q.end -and (Time $q.start) -ge (Time $q.end)) { throw 'Invalid interval' }
  switch ($q.action) {
    'mail' {
      $path='messages?$top=10&$select=id,subject,from,receivedDateTime,isRead'
      $filters=@()
      if ($q.start) { $filters+="receivedDateTime ge $(Utc $q.start)" }
      if ($q.end) { $filters+="receivedDateTime lt $(Utc $q.end)" }
      if ($q.sender) { $filters+="from/emailAddress/address eq '$($q.sender.Replace("'","''"))'" }
      if ($q.keyword) { $filters+="contains(subject,'$($q.keyword.Replace("'","''"))')" }
      if ($filters.Count) { $path+='&$filter='+(Escape ($filters -join ' and ')) }
    }
    'read' { $path='messages/'+(ItemId $q.messageId)+'?$select=id,subject,from,replyTo,receivedDateTime,body' }
    'calendar' {
      $path='calendarView?$top=10&$orderby=start/dateTime&$select=id,subject,start,end,location,isOrganizer,type&startDateTime='+(Escape (Utc $q.start))+'&endDateTime='+(Escape (Utc $q.end))
    }
  }
  @{method='GET';path=$path;action=$q.action}
}
function New-WritePlan($q) {
  $people=@(if ($q.to) { foreach ($addr in $q.to.Split(',')) { @{emailAddress=@{address=$addr.Trim()}} } })
  $message=@{subject=$q.subject;body=@{contentType='Text';content=$q.body};toRecipients=$people}
  $plan=@{method='POST';action=$q.action;proposal=$q}
  switch -CaseSensitive ($q.action) {
    'draft' { $plan.path='messages'; $plan.payload=$message }
    'send' { $plan.path='sendMail'; $plan.payload=@{message=$message;saveToSentItems=$true} }
    'reply' {
      if ($people.Count -ne 1 -or $q.Contains('subject')) { throw 'Reply uses original subject and recipient' }
      $plan.path='messages/'+(ItemId $q.messageId)+'/reply'; $plan.payload=@{comment=$q.body}
    }
    'forward' {
      if ($q.Contains('subject')) { throw 'Forward uses original subject' }
      $plan.path='messages/'+(ItemId $q.messageId)+'/forward'; $plan.payload=@{comment=$q.body;toRecipients=$people}
    }
    {$_ -in 'createMeeting','updateMeeting'} {
      $event=@{subject=$q.subject; start=@{dateTime=(Utc $q.start).TrimEnd('Z');timeZone='UTC'}; end=@{dateTime=(Utc $q.end).TrimEnd('Z');timeZone='UTC'}}
      if ($q.Contains('location')) { $event.location=@{displayName=$q.location} }
      $plan.path='events'
      if ($q.action -eq 'createMeeting') {
        $event.transactionId=[guid]::NewGuid().ToString()
        $event.attendees=@(foreach ($p in $people) { @{emailAddress=$p.emailAddress;type='required'} })
        if ($q.body) { $event.body=$message.body }
      } else {
        if ($q.Contains('body')) { throw 'Keep meeting body and online links intact' }
        $plan.method='PATCH'; $plan.path+='/'+(ItemId $q.eventId)
      }
      $plan.payload=$event
    }
    default { throw 'Unsupported' }
  }
  $plan
}
function GraphCall($plan) {
  $params=@{Method=$plan.method;Uri=('https://graph.microsoft.com/v1.0/me/'+$plan.path);Headers=@{Prefer='outlook.body-content-type="text"'};OutputType='PSObject';ErrorAction='Stop'}
  if ($plan.etag) { $params.Headers['If-Match']=$plan.etag }
  if ($plan.payload) {
    $params.Body=ConvertTo-Json -InputObject $plan.payload -Depth 12 -Compress
    $params.ContentType='application/json; charset=utf-8'
  }
  Invoke-MgGraphRequest @params
}
function CheckTarget($plan) {
  $p=$plan.proposal
  if ($plan.action -in 'reply','forward') {
    $original=GraphCall @{method='GET';path='messages/'+(ItemId $p.messageId)+'?$select=subject,from,replyTo,isDraft'}
    if (!$original -or $original.isDraft -ne $false) { throw 'Cannot confirm source' }
    $plan.sourceSubject=$original.subject
    if ($plan.action -eq 'reply') {
      $addresses=@($original.replyTo | ForEach-Object {if ($_){$_.emailAddress.address}})
      if (!$addresses.Count) { $addresses=@($original.from.emailAddress.address) }
      if ($addresses.Count -ne 1 -or $addresses[0] -ne $p.to.Trim()) { throw 'Recipient mismatch' }
    }
  }
  if ($plan.action -eq 'updateMeeting') {
    $old=GraphCall @{method='GET';path=$plan.path+'?$select=subject,start,end,attendees,type,isOrganizer,isCancelled,location'}
    if (!$old.isOrganizer -or $old.isCancelled -or $old.type -ne 'singleInstance' -or !$old.'@odata.etag') { throw 'Unsupported meeting' }
    $actual=@($old.attendees | ForEach-Object {$_.emailAddress.address} | Sort-Object)
    $expected=@($p.to.Split(',') | ForEach-Object {$_.Trim()} | Sort-Object)
    if (!$actual.Count -or (Compare-Object $actual $expected)) { throw 'Attendees mismatch' }
    $plan.etag=$old.'@odata.etag'; $plan.before=@{subject=$old.subject;start=$old.start;end=$old.end;location=$old.location.displayName}
  }
}
function ConfirmWrite($plan,$account) {
  $details=ConvertTo-Json -InputObject @{account=$account;proposal=$plan.proposal;originalSubject=$plan.sourceSubject;previousMeeting=$plan.before} -Depth 8
  if (!$account -or $details.Length -gt 2400 -or $details -match '[\u202a-\u202e\u2066-\u2069]') { return $false }
  $decision=$details | & /usr/bin/osascript -l JavaScript "$PSScriptRoot/confirm.js" 2>$null
  return ($LASTEXITCODE -eq 0 -and $decision -ceq 'APPROVE')
}
function Invoke-Live($plan) {
  $state='auth-failed'; $connected=$false
  try {
    Import-Module $manifest
    $opts=@{ContextScope='Process';Scopes=@('User.Read');NoWelcome=$true;WarningAction='Stop'}
    if ($env:M365_CLIENT_ID -or $env:M365_TENANT_ID) {
      $opts.ClientId=([guid]$env:M365_CLIENT_ID).ToString(); $opts.TenantId=([guid]$env:M365_TENANT_ID).ToString()
      if (!$env:M365_CLIENT_ID -or !$env:M365_TENANT_ID) { throw 'Incomplete config' }
    }
    Connect-MgGraph @opts | Out-Null
    $connected=$true; $ctx=Get-MgContext
    if (!$ctx.Scopes -or !$ctx.Account -or $ctx.AuthType -ne 'Delegated' -or $ctx.Environment -ne 'Global') { throw 'Unverified session' }
    if ($opts.ClientId -and ($ctx.ClientId -ne $opts.ClientId -or $ctx.TenantId -ne $opts.TenantId)) { throw 'Wrong context' }
    $gate=Gate $ctx.Scopes
    if ($plan.action -eq 'check' -or !$gate.scopeMatch) { Emit $gate; return }
    $state='request-blocked'
    Set-MgRequestContext -MaxRetry 0 | Out-Null
    if ($plan.method -eq 'GET') {
      $state='read-failed'; $result=GraphCall $plan
      if ($plan.action -eq 'read') { Emit @{source='graph';message=$result} }
      elseif ($null -ne $result.value) { Emit @{source='graph';items=@($result.value);more=[bool]$result.'@odata.nextLink'} }
      else { throw 'Missing result' }
      return
    }
    CheckTarget $plan
    if (!(ConfirmWrite $plan $ctx.Account)) { Emit @{status='cancelled';executed=$false}; return }
    $state='outcome-unknown-do-not-retry'; $response=GraphCall $plan
    Emit @{status='accepted';action=$plan.action;id=$response.id}
  } catch { Emit @{status=$state} }
  finally { try { Disconnect-MgGraph | Out-Null } catch { if ($connected) { Write-Warning 'Disconnect unconfirmed' } } }
}
