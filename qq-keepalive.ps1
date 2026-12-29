param(
 [ValidatePattern('^http://127\.0\.0\.1:[0-9]{1,5}$')][string]$BaseUrl='http://127.0.0.1:9270',
 [ValidateRange(30,86400)][int]$IntervalSeconds=300,
 [ValidateRange(60,86400)][int]$CooldownSeconds=900,
 [switch]$Shared,[switch]$Once,[switch]$CheckOnly
)
$ErrorActionPreference='Stop'
$dir=Join-Path $PSScriptRoot 'logs'
$port=([uri]$BaseUrl).Port
$stateFile=Join-Path $dir "qq-keepalive-$port.json"
# Only reuse the managed engine's own previous session. No QR or account selection.
function Get-ManagedSessionStamp($detail) {
 if(!$Shared -or $detail.config.connectionMode -ne 'managed' -or !$detail.config.enabled){return 0L}
 try {
  $base=Join-Path $PSScriptRoot 'plugins\qq\data\managed-napcat'
  $identity=Get-Item -LiteralPath (Join-Path $base 'identity.json') -ErrorAction Stop
  $saved=(Get-Content -LiteralPath $identity.FullName -Raw -Encoding UTF8|ConvertFrom-Json).accountId
  $auto=(Get-Content -LiteralPath (Join-Path $base 'runtime\config\webui.json') -Raw -Encoding UTF8|ConvertFrom-Json).autoLoginAccount
  if($saved -match '^[1-9][0-9]{4,19}$' -and $detail.config.accountId -eq $saved -and $auto -eq $saved){
   return $identity.LastWriteTimeUtc.Ticks.ToString()
  }
 }catch{}
 return 0L
}
function Check-QQ {
 $lock=New-Object Threading.Mutex($false,"Local\WhaleQQKeepalive$port")
 $held=$false
 try {
  try{$held=$lock.WaitOne(0)}catch [Threading.AbandonedMutexException]{$held=$true}
  if(!$held){return 'busy'}
  $session=New-Object Microsoft.PowerShell.Commands.WebRequestSession
  $web=@{WebSession=$session;TimeoutSec=10;MaximumRedirection=0;ErrorAction='Stop';UseBasicParsing=$true}
  $password=[string]$env:WHALE_CONSOLE_PASSWORD
  if($Shared){
   if(!$Once -or $BaseUrl -ne 'http://127.0.0.1:9270'){throw 'invalid shared mode'}
   $password=[string](Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $PSScriptRoot 'config\config.json')|ConvertFrom-Json).web.password
  }
  $json=@{password=$password}|ConvertTo-Json -Compress
  $login=Invoke-RestMethod @web -Uri "$BaseUrl/api/login" -Method POST -Body ([Text.Encoding]::UTF8.GetBytes($json)) -ContentType 'application/json'
  if(!$login.ok){throw 'login failed'}
  $q=(Invoke-RestMethod @web -Uri "$BaseUrl/api/status").plugins | Where-Object {$_.id -eq 'qq'} | Select-Object -First 1
  $status='disabled-or-missing'
  if($q -and $q.enabled -eq $true){
   if($q.status -eq 'active'){
    $detail=Invoke-RestMethod @web -Uri "$BaseUrl/plugins/qq/config"
    $connection=$detail.status.state
    $status=if($detail.config.enabled -eq $false){"disabled-or-missing"}elseif($connection -in 'online','disconnected','connecting','stopped','starting','preparing','waiting_login'){$connection}else{'unknown'}
   }elseif($q.status -in 'error','failed'){$status='failed'}else{$status='inactive'}
  }
  if($CheckOnly){return $status}
  [IO.Directory]::CreateDirectory($dir)|Out-Null
  $now=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $last=0L;$seen=0L;$prev=$null;$detailStamp="";$onlineAt=0L
  if(Test-Path -LiteralPath $stateFile){
   $prev=Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
   $last=[long]$prev.last
   if($prev.status -eq $status){$seen=[long]$prev.seen}
  }
  $waiting=$status -eq 'waiting_login'
  $resume=$false
  if($Shared -and ($waiting -or $status -eq 'online')){
   $stamp=Get-ManagedSessionStamp $detail
   if($stamp -and $status -eq 'online'){
    $detailStamp=$stamp;$onlineAt=$now
   }elseif($waiting -and $stamp -and $prev.stamp -eq $stamp -and $prev.onlineAt -gt 0 -and
           $now -ge $prev.onlineAt -and $now-$prev.onlineAt -le 1800 -and
           $detail.status.engine.state -eq 'waiting_login' -and !$detail.status.engine.error -and
           !$detail.status.engine.loginNotice -and !$detail.status.queued){
    $detailStamp=$stamp;$onlineAt=[long]$prev.onlineAt;$resume=$true
   }
  }
  $bad=$resume -or $status -in 'failed','disconnected'
  $ready=$bad -and $seen -gt 0 -and ($now-$seen) -ge 25 -and ($now-$seen) -le (2*$IntervalSeconds+30) -and ($now-$last) -ge $CooldownSeconds
  if($ready -and $Shared -and (!(Test-Path -LiteralPath (Join-Path $dir 'whale-watch.enabled')) -or !(Test-Path -LiteralPath (Join-Path $dir 'qq-keepalive.enabled')))){return 'off'}
  if($ready -and $resume){
   # Recheck the account and status immediately before spending the one-shot allowance.
   $fresh=Invoke-RestMethod @web -Uri "$BaseUrl/plugins/qq/config"
   if($fresh.status.state -ne 'waiting_login' -or $fresh.status.engine.state -ne 'waiting_login' -or
      $fresh.status.engine.error -or $fresh.status.engine.loginNotice -or $fresh.status.queued -or
      (Get-ManagedSessionStamp $fresh) -ne $detailStamp){return 'resume-skipped'}
   $detailStamp='';$onlineAt=0L
  }
  if($ready){$last=$now;$seen=0L}elseif(!$bad){$seen=0L}elseif(!$seen -or $now-$seen -gt (2*$IntervalSeconds+30)){$seen=$now}
  @{status=$status;last=$last;seen=$seen;stamp=$detailStamp;onlineAt=$onlineAt}|ConvertTo-Json -Compress|Set-Content -LiteralPath $stateFile -Encoding ASCII
  if($ready){
   $web.TimeoutSec=60
   $result=Invoke-RestMethod @web -Uri "$BaseUrl/api/plugin" -Method POST -ContentType 'application/json' -Body '{"id":"qq","action":"reload"}'
   if(!$result.ok){throw 'reload failed'}
   return 'reload-requested'
  }
  if($Shared -and $waiting){
   if($resume){return 'waiting_login:checking'}
   return 'waiting_login:manual-confirmation-needed'
  }
  return $status
 }finally{if($held){$lock.ReleaseMutex()};$lock.Dispose()}
}
do{
 try{$message=Check-QQ;$failed=$false}catch{$message='request-error';$failed=$true}
 Write-Output $message
 if(!$CheckOnly){
  [IO.Directory]::CreateDirectory($dir)|Out-Null
  Add-Content -LiteralPath (Join-Path $dir 'qq-keepalive.log') -Value ("{0:s} {1}" -f (Get-Date),$message) -Encoding UTF8
 }
 if($CheckOnly -or $Once){if($failed){exit 1};break}
 Start-Sleep -Seconds $IntervalSeconds
}while($true)
