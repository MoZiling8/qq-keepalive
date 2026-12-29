$ErrorActionPreference='Stop'
$base=Join-Path ([IO.Path]::GetTempPath()) ('mock-'+[guid]::NewGuid().ToString('N'))
foreach($dir in 'config','logs','plugins/qq/data/managed-napcat/runtime/config'){New-Item -ItemType Directory "$base/$dir" -Force|Out-Null}
$src="$PSScriptRoot/qq-keepalive.ps1"
if(!(Test-Path $src)){$src="$PSScriptRoot/files/qq-keepalive.ps1"}
Copy-Item $src $base
'{"web":{"password":"dummy"}}'|Set-Content "$base/config/config.json"
'{"accountId":"12345"}'|Set-Content "$base/plugins/qq/data/managed-napcat/identity.json"
'{"autoLoginAccount":"12345"}'|Set-Content "$base/plugins/qq/data/managed-napcat/runtime/config/webui.json"
foreach($marker in 'whale-watch','qq-keepalive'){'yes'|Set-Content "$base/logs/$marker.enabled"}
$global:count=0;$global:uid="12345";$global:phase='online'
function Invoke-RestMethod {
 param($Uri,$Body,$Method,$ContentType)
 switch -Wildcard ($Uri){
  '*/api/login'{return @{ok=$true}}
  '*/api/status'{return @{plugins=@(@{id='qq';enabled=$true;status='active'})}}
  '*/plugins/qq/config'{return @{config=@{enabled=$true;connectionMode='managed';accountId=$global:uid};status=@{state=$global:phase;engine=@{state=$global:phase};queued=0}}}
  '*/api/plugin'{$global:count++;return @{ok=$true}}
  default {throw 'bad uri'}
 }
}
function Test-Step($phase,$expected){
 $global:phase=$phase
 $f="$base/logs/qq-keepalive-9270.json"
 if(Test-Path $f){$x=Get-Content $f -Raw|ConvertFrom-Json;if($x.seen){$x.seen-=40};$x.last=0;$x|ConvertTo-Json|Set-Content $f}
 $v=& "$base/qq-keepalive.ps1" -Once -Shared
 if($v -ne $expected){throw "got $v expected $expected"}
}
Test-Step waiting_login 'waiting_login:manual-confirmation-needed'
Test-Step online online
Test-Step waiting_login 'waiting_login:checking'
Test-Step waiting_login 'reload-requested'
Test-Step waiting_login 'waiting_login:manual-confirmation-needed'
Test-Step waiting_login 'waiting_login:manual-confirmation-needed'
Test-Step online online
$global:uid="99999"
Test-Step waiting_login 'waiting_login:manual-confirmation-needed'
Test-Step disconnected disconnected
Test-Step disconnected 'reload-requested'
if($global:count -ne 2){throw 'count'}
'10 checks passed'
