param([switch]$Install,[switch]$Recover,[switch]$BootRecover,[switch]$AtLogon,[switch]$Uninstall,[int]$WatchPid=0,[string]$WatchToken='')
$ErrorActionPreference='Stop'
$dir=Join-Path $env:ProgramFiles 'KeySwitch'
$main=Join-Path $dir 'KeySwitch.ps1'
$ps=Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$pnp=Join-Path $env:SystemRoot 'System32\pnputil.exe'
$config=Join-Path $dir 'settings.json'
$journal=Join-Path $dir 'restore.json'
$pause=Join-Path $dir 'paused.flag'
$filterSessionFlag=Join-Path $dir 'filter-session.flag'
$fnPause=Join-Path $dir 'function-paused.flag'
$log=Join-Path $dir 'activity.log'
$bootTask='KeySwitch - Boot Recovery'
$loginTask='KeySwitch - Login'
$who=[Security.Principal.WindowsIdentity]::GetCurrent()
$admin=([Security.Principal.WindowsPrincipal]$who).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if(!$admin){
  $arg='-NoProfile -ExecutionPolicy Bypass -File "'+$PSCommandPath+'"'
  if($Install){$arg+=' -Install'} elseif($Recover){$arg+=' -Recover'} elseif($Uninstall){$arg+=' -Uninstall'} else { $arg+=' ' }
  try{if(!$Install -and !$Recover -and !$Uninstall){Start-Process -FilePath $ps -Verb RunAs -WindowStyle Hidden -ArgumentList $arg}else{Start-Process -FilePath $ps -Verb RunAs -ArgumentList $arg}}catch{Write-Host '需要管理員權限。'}
  exit
}
function Notice([string]$message,[string]$kind='Information'){
  Add-Type -AssemblyName System.Windows.Forms
  [Windows.Forms.MessageBox]::Show($message,'LAYR','OK',$kind) | Out-Null
}
function Initialize-TaskbarIdentity{
  try{
    if(!('LayrShell.TaskbarIdentity' -as [type])){
      $source=Join-Path $dir 'TaskbarIdentity.cs'
      if(!(Test-Path -LiteralPath $source) -or ((Get-Item -LiteralPath $source).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Taskbar identity source unavailable'}
      Add-Type -Path $source -ReferencedAssemblies 'System.dll','System.Core.dll'
    }
    return $true
  }catch{Log "Taskbar identity unavailable: $_";return $false}
}
function Start-MenuLinks {
  $root=[Environment]::GetFolderPath('CommonPrograms')
  $folder=Join-Path $root 'KeySwitch'
  New-Item -ItemType Directory -Path $folder -Force | Out-Null
  $shell=New-Object -ComObject WScript.Shell
  $target=Join-Path $dir 'KeySwitch.exe'
  $identityReady=Initialize-TaskbarIdentity
  foreach($item in @(@('LAYR',''),@('緊急恢復鍵盤','--recover'),@('移除 LAYR','--uninstall'))){
    $link=$shell.CreateShortcut((Join-Path $folder ($item[0]+'.lnk')))
    if(Test-Path -LiteralPath $target){
      $link.TargetPath=$target;$link.Arguments=$item[1];$link.IconLocation=$target+',0'
    }else{
      $fallback=switch($item[1]){'--recover'{' -Recover'} '--uninstall'{' -Uninstall'} default{''}}
      $link.TargetPath=$ps;$link.Arguments=('-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "'+$main+'"'+$fallback)
      $link.IconLocation=(Join-Path $dir 'KeySwitch.ico')+',0'
    }
    $link.WorkingDirectory=$env:SystemRoot;$link.Save()
    if($identityReady -and $item[0] -eq 'LAYR'){
      try{[LayrShell.TaskbarIdentity]::ApplyShortcut((Join-Path $folder 'LAYR.lnk'))}catch{Log "Shortcut identity unavailable: $_"}
    }
  }
  foreach($entry in @(@('安裝選用鍵盤驅動','DriverSetup.ps1',''),@('移除選用鍵盤驅動','DriverSetup.ps1',' -Remove'))){
    $path=Join-Path $dir $entry[1]
    if(Test-Path -LiteralPath $path){
      $link=$shell.CreateShortcut((Join-Path $folder ($entry[0]+'.lnk')))
      $link.TargetPath=$ps;$link.Arguments=('-NoProfile -ExecutionPolicy Bypass -File "'+$path+'"'+$entry[2]);$link.WorkingDirectory=$env:SystemRoot;$link.Save()
    }
  }
  foreach($oldName in @('KeySwitch.lnk','KeyRelay.lnk','移除 KeySwitch.lnk','移除 KeyRelay.lnk')){Remove-Item -LiteralPath (Join-Path $folder $oldName) -Force -ErrorAction SilentlyContinue}
}
function Log([string]$v){
  try { if((Test-Path $log) -and (Get-Item $log).Length -gt 500000){Clear-Content $log}; Add-Content -LiteralPath $log -Value ("{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date),$v) -Encoding UTF8 } catch {}
}
function Save-Json($path,$obj){
  $tmp="$path.$PID.tmp"
  $obj | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $tmp -Encoding UTF8
  if(Test-Path -LiteralPath $path){$bak="$path.$PID.bak";[IO.File]::Replace($tmp,$path,$bak);Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue}else{[IO.File]::Move($tmp,$path)}
}
function Read-Json($path){if(Test-Path -LiteralPath $path){Get-Content -LiteralPath $path -Raw | ConvertFrom-Json}}
function Read-StartupConfig([string]$path){
  if(!(Test-Path -LiteralPath $path)){return}
  $info=Get-Item -LiteralPath $path -Force
  if($info.PSIsContainer -or ($info.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $info.Length -gt 1048576){throw 'Invalid or unsafe settings file.'}
  $raw=Get-Content -LiteralPath $path -Raw -Encoding UTF8
  if(!$raw -or !$raw.TrimStart().StartsWith('{')){throw 'Settings must be a JSON object.'}
  $data=ConvertFrom-Json -InputObject $raw -ErrorAction Stop
  if($data -isnot [pscustomobject]){throw 'Invalid settings object.'}
  return $data
}
function Safe-Id($id){ return ($id -is [string] -and $id.Length -gt 5 -and $id.Length -lt 1024 -and $id -match '^[A-Za-z0-9_&.{}#\\+\-]+$') }
# Use literal, case-insensitive prefixes instead of fragile escaped regular expressions.
function Test-HpInternal($id){
  if(!(Safe-Id $id)){return $false}
  return ($id.StartsWith('ACPI\HPQ8001\',[System.StringComparison]::OrdinalIgnoreCase) -or $id.StartsWith('ACPI\VEN_HPQ&DEV_8001\',[System.StringComparison]::OrdinalIgnoreCase))
}
# Auto consent is bound to the exact locally verified pair, never a wildcard.
function Test-ApprovedShieldPair($settings){
  $a=[string]$settings.Internal;$b=[string]$settings.External;$kind=[string]$settings.ExternalKind
  return ($settings.AutoShield -is [bool] -and $settings.AutoShield -and
    (Test-HpInternal $a) -and (Safe-Id $b) -and $a -ne $b -and
    $kind -in @('USB','Bluetooth') -and ($kind -ne 'USB' -or $b -match 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') -and
    $a -eq $settings.AutoShieldInternal -and $b -eq $settings.AutoShieldExternal -and $kind -eq $settings.AutoShieldKind)
}
function Auto-ShieldDecision($settings,[bool]$paused,[bool]$recovery,[bool]$unclean,[bool]$ready){
  if($settings.AutoShield -isnot [bool] -or !$settings.AutoShield){return 'Off'}
  if($paused){return 'Paused'}
  if($recovery -or $unclean){return 'Recovery'}
  if(!(Test-ApprovedShieldPair $settings)){return 'Approval'}
  if(!$ready){return 'Unavailable'}
  return 'Ready'
}
# Pure view decision: an allocated filter session is not necessarily shielding.
function Shield-UiDecision([bool]$session,[bool]$running,[bool]$stopping,[bool]$proof,[bool]$blocked,[bool]$recoveryFailed,[bool]$scanning,[bool]$probeReady,[string]$workerStatus){
  if($recoveryFailed){return 'RecoveryFailed'}
  if($session){
    if(!$running -or $stopping){return 'Stopping'}
    if($proof){return 'Proof'}
    if($blocked){return 'Blocked'}
    if($workerStatus -like '等候指定外接鍵盤*'){return 'Waiting'}
    return 'Checking'
  }
  if($scanning){return 'Scanning'}
  if(!$probeReady){return 'Unavailable'}
  return 'Ready'
}
# Read-only candidate selection. Never substitute a new device for a remembered one.
function Resolve-SetupPair($devices,$settings){
  $internal=@($devices | Where-Object {$_.Kind -eq 'Internal' -and $_.Problem -eq 0 -and (Test-HpInternal $_.InstanceId)} | Sort-Object InstanceId -Unique)
  $external=@($devices | Where-Object {$_.Connected -and (Safe-Id $_.InstanceId) -and (($_.Kind -eq 'USB' -and $_.InstanceId -match 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') -or $_.Kind -eq 'Bluetooth')} | Sort-Object InstanceId -Unique)
  $a='';$b='';$state='Missing'
  if($internal.Count -eq 1 -and (!$settings.Internal -or $settings.Internal -eq $internal[0].InstanceId)){$a=$internal[0].InstanceId}
  if($settings.External){
    $match=@($external | Where-Object {$_.InstanceId -eq $settings.External -and (!$settings.ExternalKind -or $_.Kind -eq $settings.ExternalKind)})
    if($match.Count -eq 1){$b=$match[0].InstanceId}
  }elseif($external.Count -eq 1){$b=$external[0].InstanceId}
  if($internal.Count -eq 0){$state='Unsupported'}
  elseif($internal.Count -gt 1 -or (!$b -and $external.Count -gt 1)){$state='Ambiguous'}
  elseif(($settings.Internal -and !$a) -or ($settings.External -and !$b)){$state='SavedMissing'}
  elseif($a -and $b){$state='Ready'}
  [pscustomobject]@{Internal=$internal;External=$external;InternalId=$a;ExternalId=$b;State=$state}
}
function Remember-ShortcutPause($settings){
  if(!$settings.ShortcutsEnabled -and !$settings.FunctionRowsEnabled -and !$settings.AdvancedEnabled -and !$settings.AutoProfile){return}
  $record=[pscustomobject]@{ProfileId=[string]$settings.ActiveProfile;ShortcutsEnabled=[bool]$settings.ShortcutsEnabled;FunctionRowsEnabled=[bool]$settings.FunctionRowsEnabled;AdvancedEnabled=[bool]$settings.AdvancedEnabled;AutoProfile=[bool]$settings.AutoProfile}
  $settings | Add-Member -NotePropertyName ShortcutResume -NotePropertyValue $record -Force
}
function Get-ShortcutResumePlan($settings,[bool]$paused){
  $keys=@('ShortcutsEnabled','FunctionRowsEnabled','AdvancedEnabled','AutoProfile')
  $out=[ordered]@{NeedsConsent=$false;HasRules=$false;ShortcutsEnabled=$false;FunctionRowsEnabled=$false;AdvancedEnabled=$false;AutoProfile=$false}
  $counts=@{ShortcutsEnabled=@($settings.ShortcutRules | Where-Object {$_}).Count;FunctionRowsEnabled=@($settings.FunctionRows | Where-Object {$_}).Count;AdvancedEnabled=@($settings.AdvancedRules | Where-Object {$_}).Count}
  $saved=$settings.ShortcutResume
  $current=([bool]$settings.ShortcutsEnabled -or [bool]$settings.FunctionRowsEnabled -or [bool]$settings.AdvancedEnabled -or [bool]$settings.AutoProfile)
  $exact=$paused -and $saved -and [string]$saved.ProfileId -eq [string]$settings.ActiveProfile -and @($keys | Where-Object {$saved.$_ -isnot [bool]}).Count -eq 0
  foreach($key in $keys){
    $has=if($key -eq 'AutoProfile'){@($settings.Profiles | Where-Object {$_.DeviceId}).Count -gt 0}else{$counts[$key] -gt 0}
    if(!$has){continue}
    $out.HasRules=$true
    $out[$key]=if($exact){[bool]$saved.$key}elseif($current){[bool]$settings.$key}else{$key -ne 'AutoProfile'}
  }
  # Legacy pause or safety-restored imports never silently enable all saved rules.
  if($out.HasRules -and !$out.ShortcutsEnabled -and !$out.FunctionRowsEnabled -and !$out.AdvancedEnabled -and !$out.AutoProfile){
    foreach($key in @('ShortcutsEnabled','FunctionRowsEnabled','AdvancedEnabled')){$out[$key]=$counts[$key] -gt 0}
    $out.NeedsConsent=$true
  }else{$out.NeedsConsent=(!$exact -and !$current -and $out.HasRules)}
  [pscustomobject]$out
}
function Home-ShortcutState([bool]$available,[bool]$editing,[int]$wanted,[bool]$failed,[bool]$english){
  if(!$available){if($english){return 'Unavailable'};return '模組不可用'}
  if($wanted -eq -2){if($english){return 'Emergency paused'};return '緊急暫停'}
  if($editing){if($english){return 'Paused while editing'};return '編輯期間暫停'}
  switch($wanted){
    0{if($english){return 'Off'};return '已關閉'}
    1{if($failed){if($english){return 'Activation failed; paused'};return '啟用失敗・已暫停'};if($english){return 'Active'};return '已啟用'}
    2{if($english){return 'Paused; waiting for specified keyboard'};return '暫停・等待指定外接鍵盤'}
    3{if($english){return 'Paused; waiting for auto-profile'};return '暫停・等待自動設定檔'}
    default{if($english){return 'Checking connection…'};return '正在確認連線…'}
  }
}
function Home-Action([string]$view,[bool]$hasInternal,[bool]$hasExternal,[bool]$driver,[string]$scanState){
  if($view -ne 'Ready'){return 'Wait'}
  if($hasInternal -and $hasExternal){if($driver){return 'Enable'}else{return 'Driver'}}
  if($scanState -eq 'Ambiguous' -or $scanState -eq 'SavedMissing' -or $scanState -eq 'Manual'){return 'Choose'}
  return 'Scan'
}
function Can-RememberShield($session,[bool]$paused){
  return ($null -ne $session -and $session.IsRunning -and !$session.IsStopping -and !$session.ReleaseFailed -and !$paused -and ($session.IsBlocked -or $session.IsAwaitingProof))
}
function Legacy-Device($id){
  if(!(Safe-Id $id)){return}
  try { $d=Get-PnpDevice -InstanceId $id -ErrorAction Stop; if($d.InstanceId -eq $id){$d} } catch {}
}
function Legacy-Parents($id){
  $result=@(); $seen=@{}
  for($i=0;$i -lt 24;$i++){
    if(!(Safe-Id $id) -or $seen.ContainsKey($id)){break}
    $seen[$id]=$true; $result+= $id
    try{$id=(Get-PnpDeviceProperty -InstanceId $id -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop).Data}catch{break}
  }
  return $result
}
function Legacy-Kind($id){
  $d=Legacy-Device $id; if(!$d -or $d.Class -ne 'Keyboard'){return 'Other'}
  $chain=@(Legacy-Parents $id)
  if($chain -match '^(BTH|BTHENUM|BTHLE|BTHLEDEVICE)\\'){return 'Other'}
  if($chain -match '^USB\\VID_[0-9A-F]{4}&PID_[0-9A-F]{4}'){return 'USB'}
  if($chain -match '^USB\\'){return 'Other'}
  if($id -match '^ACPI\\' -or ($id -match '^HID\\' -and $chain -match '^ACPI\\(?!PNP0A|PNP0C02)')){return 'Internal'}
  return 'Other'
}
function Legacy-Present { @(Get-PnpDevice -Class Keyboard -PresentOnly -ErrorAction Stop) }
function Legacy-Problem($id){
  try { $value=(Get-PnpDeviceProperty -InstanceId $id -KeyName 'DEVPKEY_Device_ProblemCode' -ErrorAction Stop).Data; if($null -eq $value){return -1}; return [int]$value }
  catch { return -1 }
}

# Acquire the same lifetime lock as the installer before reading installed program files.
# Recovery and boot tasks must remain independently accessible.
if(!$Install -and !$Recover -and !$BootRecover -and !$Uninstall -and $WatchPid -le 0){
  $uiMutex=New-Object System.Threading.Mutex($false,'Global\KeySwitch.UI.v1')
  try{$uiHeld=$uiMutex.WaitOne(0)}catch [System.Threading.AbandonedMutexException]{$uiHeld=$true}
  if(!$uiHeld){$uiMutex.Dispose();exit}
  if(Test-Path -LiteralPath (Join-Path $dir 'install-in-progress.flag')){
    Notice 'LAYR 更新尚未完成。為防止不完整元件執行，暫不啟動快捷鍵及屏蔽。請重新執行官方安裝程式；緊急恢復仍可由開始功能表開啟。' 'Warning'
    $uiMutex.ReleaseMutex();$uiMutex.Dispose();exit 1
  }
}
# Inventory reads only. Native SetupAPI avoids a WMI query for every parent.
$script:probeReady=$false
try{
  $probeSource=Join-Path $dir 'DeviceProbe.cs'
  if(!(Test-Path -LiteralPath $probeSource)){throw 'DeviceProbe.cs missing'}
  if((Get-Item -LiteralPath $probeSource).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'DeviceProbe is a reparse point'}
  $filterSource=Join-Path $dir 'InterceptionFilter.cs'
  if(!(Test-Path -LiteralPath $filterSource) -or ((Get-Item -LiteralPath $filterSource).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'InterceptionFilter.cs missing or unsafe'}
  Add-Type -Path @($probeSource,$filterSource) -ReferencedAssemblies 'System.dll','System.Core.dll'
  $script:probeReady=$true
}catch{Log "Native device probe unavailable: $_"}
function PresentKeyboards{
  if(!$script:probeReady){throw '原生裝置掃描元件無法載入，已停用自動切換。請重新安裝。'}
  @([KeySwitch22.DeviceProbe]::Snapshot())
}
function Device($id){
  if(!(Safe-Id $id)){return}
  if(!$script:probeReady){return}
  foreach($d in (PresentKeyboards)){if($d.InstanceId -eq $id){return $d}}
}
function Kind($id){
  if(!$script:probeReady){return 'Other'}
  $d=Device $id
  if($d){return $d.Kind}
  return 'Other'
}
function Problem($id){
  if(!$script:probeReady){return -1}
  $d=Device $id
  if($d){return $d.Problem}
  return -1
}
# Emergency recovery remains available even if compilation fails. Legacy queries
# are permitted for re-enabling only, never for selecting or disabling a device.
function Recovery-Kind($id){
  try{if($script:probeReady){$k=Kind $id;if($k -eq 'Internal'){return $k}}}catch{}
  return (Legacy-Kind $id)
}
function Recovery-Problem($id){
  try{if($script:probeReady){$v=Problem $id;if($v -ge 0){return $v}}}catch{}
  return (Legacy-Problem $id)
}

function Pnp-Change($id,[bool]$enable){
  if(!$enable){throw '此測試版不使用 PnP 停用。'}
  $verified=Recovery-Kind $id
  if(!(Safe-Id $id) -or $verified -ne 'Internal'){throw '拒絕操作：不是已驗證的內建鍵盤裝置。'}
  $action='/enable-device'
  $out=& $pnp $action $id 2>&1 | Out-String
  $code=$LASTEXITCODE
  Log "$action $id : exit=$code $out"
  if($code -ne 0){throw "PnPUtil 回報錯誤 $code。未使用強制或重開機參數。"}
  Start-Sleep -Milliseconds 350
  $expected=if($enable){0}else{22}
  $actual=if($enable){Recovery-Problem $id}else{Problem $id}
  if($actual -ne $expected){throw '裝置狀態未達預期；可能不支援即時切換。'}
}
function With-Lock([scriptblock]$work){
  $m=New-Object System.Threading.Mutex($false,'Global\KeySwitch.DeviceChange.v1')
  $held=$false
  try{
    try{$held=$m.WaitOne(30000)}catch [System.Threading.AbandonedMutexException]{$held=$true}
    if(!$held){throw '裝置操作忙碌，請稍後重試。'}
    & $work
  }finally{if($held){$m.ReleaseMutex()};$m.Dispose()}
}
function Restore-Inner([string]$token=''){
  $j=Read-Json $journal
  if(!$j){return}
  if($token -and $j.Token -ne $token){return}
  if((Recovery-Kind $j.Id) -ne 'Internal'){throw '無法確認原內建鍵盤，保留復原紀錄。請使用裝置管理員。'}
  if((Recovery-Problem $j.Id) -ne 0){Pnp-Change $j.Id $true}
  Remove-Item -LiteralPath $journal -Force
  Log "Restored $($j.Id)"
}
# Attempt each independent recovery action even when another action fails.
# Report partial failure instead of claiming the keyboard has recovered.
function Invoke-RecoverySteps([scriptblock[]]$steps){
  $issues=@()
  foreach($step in $steps){
    try{& $step}catch{$issues+= $_.Exception.Message}
  }
  if($issues.Count){throw ('部分復原步驟未完成：'+($issues -join '；'))}
}
function Stop-Auto{
  Invoke-RecoverySteps @(
    {Set-Content -LiteralPath $pause -Value 'STOP' -Encoding ASCII -ErrorAction Stop},
    {With-Lock {Restore-Inner}}
  )
}
function Request-EmergencyRecovery{
  Invoke-RecoverySteps @(
    {Set-Content -LiteralPath $fnPause -Value 'STOP' -Encoding ASCII -ErrorAction Stop},
    {Stop-Auto}
  )
}
function Make-Action([string]$mode){
  New-ScheduledTaskAction -Execute $ps -Argument ('-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "'+$main+'" '+$mode) -WorkingDirectory $dir
}
function Ensure-BootTask{
  $settings=New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
  Register-ScheduledTask -TaskName $bootTask -Action (Make-Action '-BootRecover') -Trigger (New-ScheduledTaskTrigger -AtStartup) -User 'SYSTEM' -RunLevel Highest -Settings $settings -Force | Out-Null
}
function Login-Task([bool]$on){
  if($on){
    $settings=New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
    $principal=New-ScheduledTaskPrincipal -UserId $who.Name -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName $loginTask -Action (Make-Action '-AtLogon') -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $who.Name) -Principal $principal -Settings $settings -Force | Out-Null
  }else{Unregister-ScheduledTask -TaskName $loginTask -Confirm:$false -ErrorAction SilentlyContinue}
}
if($Install){
  try{
    if(!(Test-Path -LiteralPath $dir)){New-Item -ItemType Directory -Path $dir | Out-Null}
    if((Get-Item -LiteralPath $dir).Attributes -band [IO.FileAttributes]::ReparsePoint){throw '安裝路徑為連結，拒絕安裝。'}
    if(Test-Path -LiteralPath $journal){Stop-Auto}
    if($PSCommandPath -ne $main){Copy-Item -LiteralPath $PSCommandPath -Destination $main -Force}
    Ensure-BootTask
    Start-MenuLinks
    Log 'Install completed'
    # Install.ps1 starts the application only after releasing the installation lock.
  }catch{Notice "安裝失敗：$($_.Exception.Message)" 'Error';exit 1}
  exit
}
if(!(Test-Path -LiteralPath $dir)){Write-Host '請先安裝 LAYR。';exit 1}
if($Recover -or $BootRecover){
  try{
    if($Recover){Request-EmergencyRecovery; Notice '已發出解除屏蔽及所有自訂快捷鍵的復原要求。請等候數秒；若未恢復，退出 LAYR 或重新開機。'}
    elseif(Test-Path -LiteralPath $journal){Stop-Auto}
  }catch{Log "Recovery failed: $_"; if($Recover){Notice "恢復未確認：$_" 'Error'};exit 1}
  exit
}
if($Uninstall){
  $running=$null;$held=$false
  try{
    $running=New-Object System.Threading.Mutex($false,'Global\KeySwitch.UI.v1')
    try{$held=$running.WaitOne(0)}catch [System.Threading.AbandonedMutexException]{$held=$true}
    if(!$held){throw '請先在系統匣選擇「恢復並離開」，並等候其他安裝程序完成，再重新執行移除。'}
    Stop-Auto
    Login-Task $false
    Unregister-ScheduledTask -TaskName $bootTask -Confirm:$false -ErrorAction SilentlyContinue
    $folder=Join-Path ([Environment]::GetFolderPath('CommonPrograms')) 'KeySwitch'
    foreach($name in @('KeySwitch.lnk','KeyRelay.lnk','LAYR.lnk','緊急恢復鍵盤.lnk','移除 KeySwitch.lnk','移除 KeyRelay.lnk','移除 LAYR.lnk','安裝選用鍵盤驅動.lnk','移除選用鍵盤驅動.lnk')){
      Remove-Item -LiteralPath (Join-Path $folder $name) -Force -ErrorAction SilentlyContinue
    }
    if((Test-Path $folder) -and !(Get-ChildItem -LiteralPath $folder -Force)){Remove-Item -LiteralPath $folder -Force}
    Notice '已停止自動切換、移除開機排程與開始功能表捷徑。第三方 Interception 驅動需使用 DriverRemove.cmd 另外移除。'
    foreach($name in @('KeySwitch.exe','KeySwitch.ico','LAYR-logo.png','KeySwitch.ps1','DeviceProbe.cs','InterceptionFilter.cs','TaskbarIdentity.cs','settings.json','paused.flag','function-paused.flag','filter-session.flag','install-in-progress.flag','activity.log','DriverSetup.ps1','DriverSetup.cmd','DriverRemove.cmd','Emergency-Recover.cmd','Guide.txt')){
      Remove-Item -LiteralPath (Join-Path $dir $name) -Force -ErrorAction SilentlyContinue
    }
    if((Test-Path $dir) -and !(Get-ChildItem -LiteralPath $dir -Force)){Remove-Item -LiteralPath $dir -Force}
    Remove-Item -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\KeySwitch' -Recurse -Force -ErrorAction SilentlyContinue

  }catch{Notice "移除未完成：$_" 'Error';exit 1}
  finally{if($running){if($held){$running.ReleaseMutex()};$running.Dispose()}}
  exit
}
if($WatchPid -gt 0){
  try{
    $parent=Get-Process -Id $WatchPid -ErrorAction SilentlyContinue
    if($parent){$parent.WaitForExit()}
    With-Lock {
      $j=Read-Json $journal
      if($j -and $j.Token -eq $WatchToken){Set-Content -LiteralPath $pause -Value 'WATCHDOG' -Encoding ASCII;Restore-Inner $WatchToken;Log 'Watchdog recovery'}
    }
  }catch{Log "Watchdog failed: $_"}
  exit
}
# UI starts only in an interactive session.
$script:taskbarIdentityReady=Initialize-TaskbarIdentity
if($script:taskbarIdentityReady){try{[LayrShell.TaskbarIdentity]::ApplyProcess()}catch{Log "Process taskbar identity unavailable: $_"}}
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
$script:token=[Guid]::NewGuid().ToString('N')
$script:firstLaunch=!(Test-Path -LiteralPath $config)
try{$script:cfg=Read-StartupConfig $config}catch{
  Log "Settings could not be read; original retained: $($_.Exception.Message)"
  try{if(Test-Path -LiteralPath $journal){Stop-Auto}}catch{Log "Settings error recovery failed: $_"}
  Notice "設定檔無法讀取，LAYR 未啟動任何快捷鍵或屏蔽，原檔未修改。請先使用開始功能表的緊急恢復（如有需要），將損壞的 settings.json 移到其他位置後重新開啟 LAYR，再透過系統匣的安全還原功能選取 $dir\settings-backups 中有效的完整備份。勿直接刪除原檔。" 'Error'
  $uiMutex.ReleaseMutex();$uiMutex.Dispose();exit 1
}
if(!$script:cfg){$script:cfg=[pscustomobject]@{Internal='';External='';Armed=$false;Startup=$false}}
foreach($property in (@{ShotKey=0;ShotOnlyUSB=$false;ShotReceiver=''}).GetEnumerator()){
  if(!$script:cfg.PSObject.Properties[$property.Key]){$script:cfg | Add-Member -NotePropertyName $property.Key -NotePropertyValue $property.Value}
}
if(!$script:cfg.PSObject.Properties['ShortcutRules']){
  $initial=@()
  if([int]$script:cfg.ShotKey -gt 0){
    $initial+= [pscustomobject]@{Key=[int]$script:cfg.ShotKey;Modifiers=0;Action='Clipboard'}
    $initial+= [pscustomobject]@{Key=[int]$script:cfg.ShotKey;Modifiers=8;Action='Save'}
  }
  $script:cfg | Add-Member -NotePropertyName 'ShortcutRules' -NotePropertyValue $initial
}
if(!$script:cfg.PSObject.Properties['FunctionRows']){$script:cfg | Add-Member -NotePropertyName FunctionRows -NotePropertyValue @()}
if(!$script:cfg.PSObject.Properties['FunctionRowsEnabled']){$script:cfg | Add-Member -NotePropertyName FunctionRowsEnabled -NotePropertyValue $false}
if(!$script:cfg.PSObject.Properties['ShortcutsEnabled']){$script:cfg | Add-Member -NotePropertyName ShortcutsEnabled -NotePropertyValue $true}
foreach($property in (@{ExternalKind='';AutoShield=$false;AutoShieldInternal='';AutoShieldExternal='';AutoShieldKind='';AdvancedRules=@();AdvancedEnabled=$false;Profiles=@();ActiveProfile='';DefaultProfile='';AutoProfile=$false;Theme='System';Language='zh-TW';AutoUpdate=$true;CaptureNotices=$true;ConnectionNotices=$true;CaptureFolder='';BrightnessGlass=$null;OnboardingSeen=(!$script:firstLaunch)}).GetEnumerator()){
  if(!$script:cfg.PSObject.Properties[$property.Key]){$script:cfg | Add-Member -NotePropertyName $property.Key -NotePropertyValue $property.Value}
}
if(Test-Path -LiteralPath $fnPause){
  Remember-ShortcutPause $script:cfg
  $script:cfg.ShortcutsEnabled=$false;$script:cfg.FunctionRowsEnabled=$false;$script:cfg.AdvancedEnabled=$false;$script:cfg.AutoProfile=$false
}
$script:armed=$false
$script:baseline=$null
$script:filter=$null
$script:filterLast=''
$script:autoStartAttempted=$false
$script:autoShieldSync=$false
$script:autoShieldSession=$false
$script:filterNoticeQueue=New-Object 'System.Collections.Generic.Queue[object]'
$script:filterNoticeNext=0L
$script:closing=$false
$script:exitWatch=$null
$script:filterRecoveryFailed=$false
$script:busy=$false
$script:presentCount=0
# Keep the original fixed control geometry, but allow every window to scroll and
# fit within the current monitor's usable area, including negative monitor coordinates.
function Get-FittedBounds([Drawing.Rectangle]$bounds,[Drawing.Rectangle]$work){
  if($work.Width -le 0 -or $work.Height -le 0){return $bounds}
  $w=[Math]::Min($bounds.Width,$work.Width);$h=[Math]::Min($bounds.Height,$work.Height)
  $x=[Math]::Max($work.Left,[Math]::Min($bounds.X,$work.Right-$w))
  $y=[Math]::Max($work.Top,[Math]::Min($bounds.Y,$work.Bottom-$h))
  return [Drawing.Rectangle]::new($x,$y,$w,$h)
}
function Fit-VisibleWindow($window){
  if(!$window.Visible -or $window.WindowState -ne 'Normal'){return}
  try{
    $work=[Windows.Forms.Screen]::FromControl($window).WorkingArea
    $fit=Get-FittedBounds $window.Bounds $work
    if(!$fit.Equals($window.Bounds)){$window.Bounds=$fit}
  }catch{} # Window-management failure must not interfere with input recovery.
}
function Enable-WindowFit($window){
  $window.AutoScroll=$true;$window.MinimumSize=[Drawing.Size]::Empty
  $window.FormBorderStyle='Sizable';$window.MaximizeBox=$false
  $window.Add_Shown({param($sender,$e) Fit-VisibleWindow $sender})
  $window.Add_Activated({param($sender,$e) Fit-VisibleWindow $sender})
}
function Name-Control($control,[string]$zh,[string]$en){
  $control.AccessibleName=if($script:cfg.Language -eq 'en-US'){$en}else{$zh}
}
$f=New-Object Windows.Forms.Form
$f.Text='LAYR 4.1.21 Beta | 鍵盤管理'
$f.ClientSize=New-Object Drawing.Size(650,574)
$f.FormBorderStyle='FixedSingle';$f.MaximizeBox=$false
$f.StartPosition='CenterScreen'
$f.Font=New-Object Drawing.Font('Microsoft JhengHei UI',10)
$f.AutoScaleMode=[Windows.Forms.AutoScaleMode]::Dpi
Enable-WindowFit $f
$dark=$false
try{$dark=(Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0}catch{}
if($script:cfg.Theme -eq 'Dark'){$dark=$true}elseif($script:cfg.Theme -eq 'Light'){$dark=$false}
$baseColor=if($dark){[Drawing.Color]::FromArgb(23,20,30)}else{[Drawing.Color]::FromArgb(248,246,252)}
$ink=if($dark){[Drawing.Color]::FromArgb(245,242,250)}else{[Drawing.Color]::FromArgb(31,27,39)}
$muted=if($dark){[Drawing.Color]::FromArgb(185,180,193)}else{[Drawing.Color]::FromArgb(103,96,114)}
$surface=if($dark){[Drawing.Color]::FromArgb(41,36,51)}else{[Drawing.Color]::White}
$line=if($dark){[Drawing.Color]::FromArgb(97,84,115)}else{[Drawing.Color]::FromArgb(206,197,222)}
$primary=if($dark){[Drawing.Color]::FromArgb(193,173,255)}else{[Drawing.Color]::FromArgb(91,57,183)}
$primaryText=if($dark){[Drawing.Color]::FromArgb(34,25,60)}else{[Drawing.Color]::White}
# Semantic dashboard inks maintain contrast on both theme surfaces. Text,
# not color, remains the authoritative status indicator.
$goodInk=if($dark){[Drawing.Color]::FromArgb(158,224,194)}else{[Drawing.Color]::FromArgb(20,101,71)}
$waitInk=if($dark){[Drawing.Color]::FromArgb(255,193,132)}else{[Drawing.Color]::FromArgb(143,70,22)}
$dangerInk=if($dark){[Drawing.Color]::FromArgb(242,170,170)}else{[Drawing.Color]::FromArgb(151,49,49)}
$highContrast=[Windows.Forms.SystemInformation]::HighContrast
if($highContrast){
  $baseColor=[Drawing.SystemColors]::Control;$ink=[Drawing.SystemColors]::ControlText;$muted=$ink
  $surface=[Drawing.SystemColors]::Window;$line=[Drawing.SystemColors]::WindowText
  $primary=[Drawing.SystemColors]::Highlight;$primaryText=[Drawing.SystemColors]::HighlightText
  $goodInk=$ink;$waitInk=$ink;$dangerInk=$ink
}
$f.BackColor=$baseColor;$f.ForeColor=$ink
function Label($t,$x,$y,$w,$h){
  $c=New-Object Windows.Forms.Label
  $c.Text=$t;$c.Location=New-Object Drawing.Point($x,$y);$c.Size=New-Object Drawing.Size($w,$h);$c.ForeColor=$ink;$f.Controls.Add($c);return $c
}
function Style-Button($c,[bool]$primaryButton=$false){
  $c.FlatStyle='Flat';$c.FlatAppearance.BorderColor=$line;$c.FlatAppearance.BorderSize=1
  $c.BackColor=$surface;$c.ForeColor=$ink
  if($primaryButton){$c.BackColor=$primary;$c.ForeColor=$primaryText;$c.FlatAppearance.BorderSize=0}
  if(!$highContrast){
    # Stable native Button hit bounds, distinct hover and press states;
    # retain keyboard focus and standard accessibility semantics.
    $c.Cursor=[Windows.Forms.Cursors]::Hand
    if($primaryButton){
      $c.FlatAppearance.MouseOverBackColor=if($dark){[Drawing.Color]::FromArgb(211,195,255)}else{[Drawing.Color]::FromArgb(77,44,161)}
      $c.FlatAppearance.MouseDownBackColor=if($dark){[Drawing.Color]::FromArgb(174,149,246)}else{[Drawing.Color]::FromArgb(64,37,138)}
    }else{
      $c.FlatAppearance.MouseOverBackColor=if($dark){[Drawing.Color]::FromArgb(57,49,67)}else{[Drawing.Color]::FromArgb(243,239,251)}
      $c.FlatAppearance.MouseDownBackColor=if($dark){[Drawing.Color]::FromArgb(68,56,79)}else{[Drawing.Color]::FromArgb(233,227,244)}
    }
  }
}
function Button($t,$x,$y,$w,$h){
  $c=New-Object Windows.Forms.Button
  $c.Text=$t;$c.Location=New-Object Drawing.Point($x,$y);$c.Size=New-Object Drawing.Size($w,$h);Style-Button $c;$f.Controls.Add($c);return $c
}
function Combo($x,$y){
  $c=New-Object Windows.Forms.ComboBox
  $c.DropDownStyle='DropDownList';$c.Location=New-Object Drawing.Point($x,$y);$c.Size=New-Object Drawing.Size(732,30);$c.DropDownWidth=1000;$c.BackColor=$surface;$c.ForeColor=$ink;$f.Controls.Add($c);return $c
}
$brandPicture=New-Object Windows.Forms.PictureBox
$brandPicture.Location=New-Object Drawing.Point(24,21);$brandPicture.Size=New-Object Drawing.Size(50,50)
$brandPicture.SizeMode='Zoom'
function Load-BrandImage([string]$path){
  $source=[Drawing.Image]::FromFile($path)
  try{return [Drawing.Bitmap]::new($source)}finally{$source.Dispose()}
}
try{$brandPicture.Image=Load-BrandImage (Join-Path $dir 'LAYR-logo.png')}catch{Log 'Brand PNG unavailable';$brandPicture.Image=$null}
$f.Controls.Add($brandPicture)
$title=Label 'LAYR' 83 14 380 44
$title.Font=New-Object Drawing.Font('Segoe UI',25,[Drawing.FontStyle]::Bold)
$sub=Label '鍵盤與快捷鍵' 85 58 370 23
$sub.ForeColor=$muted
$ver=Label '4.1.21 Beta' 500 29 126 26
$ver.TextAlign='MiddleRight';$ver.ForeColor=$muted
# The dashboard has one primary action, a live status card and a permanent escape route.
$homeCard=New-Object Windows.Forms.Panel
$homeCard.Location=New-Object Drawing.Point(24,96);$homeCard.Size=New-Object Drawing.Size(602,264)
$homeCard.BackColor=$surface;$f.Controls.Add($homeCard)
function Update-HomeCardShape($panel){
  if($highContrast){return}
  $width=$panel.ClientSize.Width;$height=$panel.ClientSize.Height
  if($width -le 32 -or $height -le 32){return}
  $diameter=[single][Math]::Min([Math]::Round(28*$width/602),[Math]::Min($width,$height))
  $path=New-Object Drawing.Drawing2D.GraphicsPath
  try{
    $path.AddArc(0,0,$diameter,$diameter,180,90)
    $path.AddArc(($width-$diameter),0,$diameter,$diameter,270,90)
    $path.AddArc(($width-$diameter),($height-$diameter),$diameter,$diameter,0,90)
    $path.AddArc(0,($height-$diameter),$diameter,$diameter,90,90)
    $path.CloseFigure()
    $old=$panel.Region;$panel.Region=[Drawing.Region]::new($path)
    if($old){$old.Dispose()}
  }finally{$path.Dispose()}
}
if(!$highContrast){Update-HomeCardShape $homeCard;$homeCard.Add_SizeChanged({param($sender,$e) Update-HomeCardShape $sender})}
function Home-Label($text,$x,$y,$w,$h){
  $ctl=Label $text $x $y $w $h;$homeCard.Controls.Add($ctl);$ctl.BackColor=$surface;return $ctl
}
$shieldBadge=Home-Label '準備中' 20 12 562 42
$shieldBadge.Font=New-Object Drawing.Font('Microsoft JhengHei UI',19,[Drawing.FontStyle]::Bold)
Name-Control $shieldBadge '目前輸入屏蔽狀態' 'Current input blocking status'
$status=Home-Label '正在準備…' 20 58 562 42
$status.ForeColor=$muted
$scanProgress=New-Object Windows.Forms.ProgressBar
$scanProgress.Location=New-Object Drawing.Point(20,104);$scanProgress.Size=New-Object Drawing.Size(562,5)
$scanProgress.Style=[Windows.Forms.ProgressBarStyle]::Marquee;$scanProgress.MarqueeAnimationSpeed=30;$scanProgress.Visible=$false
$homeCard.Controls.Add($scanProgress)
$internalCaption=Home-Label '內建鍵盤' 20 120 112 26;$internalCaption.ForeColor=$muted
$homeInternal=Home-Label '尚未辨識' 140 120 442 26;$homeInternal.AutoEllipsis=$true
$externalCaption=Home-Label '外接鍵盤' 20 151 112 26;$externalCaption.ForeColor=$muted
$homeExternal=Home-Label '尚未辨識' 140 151 442 26;$homeExternal.AutoEllipsis=$true
$homeDivider=New-Object Windows.Forms.Panel
$homeDivider.Location=New-Object Drawing.Point(20,186);$homeDivider.Size=New-Object Drawing.Size(562,1);$homeDivider.BackColor=$line
$homeCard.Controls.Add($homeDivider)
$shortcutCaption=Home-Label '快捷鍵' 20 198 112 28;$shortcutCaption.ForeColor=$muted
$homeShortcut=Home-Label '正在確認…' 140 198 270 28;$homeShortcut.AutoEllipsis=$true
$homeShortcut.Font=New-Object Drawing.Font('Microsoft JhengHei UI',10.5,[Drawing.FontStyle]::Bold)
$homeShortcutHint=Home-Label '' 20 230 390 27;$homeShortcutHint.ForeColor=$muted;$homeShortcutHint.AutoEllipsis=$true
Name-Control $homeShortcutHint '快捷鍵處理建議' 'Shortcut recovery guidance'
$bResumeShot=Button '恢復快捷鍵' 420 199 162 44
$homeCard.Controls.Add($bResumeShot);$bResumeShot.Enabled=$false
Name-Control $bResumeShot '恢復快捷鍵' 'Restore shortcuts'
$bResumeShot.AccessibleDescription='重新檢查快捷鍵與指定鍵盤連線，不會啟用內建鍵盤屏蔽。'
Name-Control $homeShortcut '即時快捷鍵狀態' 'Live shortcut status'
$nextStep=Label '請稍候，正在準備。' 24 369 602 38
Name-Control $nextStep '下一步操作' 'Next step'
$bArm=Button '自動辨識鍵盤' 24 416 285 48
$bPauseShield=Button '暫停屏蔽' 321 416 148 48
$bStop=Button '緊急恢復' 481 416 145 48
Style-Button $bArm $true
$bStop.ForeColor=$dangerInk
$bStudio=Button '快捷鍵與設定' 24 476 291 44
$bOptions=Button '裝置與偏好' 327 476 299 44
$footer=Label 'HP Victus 15（HPQ8001）｜其他品牌屏蔽功能尚未驗證' 24 534 602 28
$footer.ForeColor=$muted
# Advanced device controls are kept in a separate window; normal use never needs the IDs.
$deviceOptions=New-Object Windows.Forms.Form
$deviceOptions.Text='LAYR | 裝置與偏好';$deviceOptions.ClientSize=New-Object Drawing.Size(780,465)
$deviceOptions.StartPosition='CenterParent';$deviceOptions.Font=$f.Font;$deviceOptions.BackColor=$baseColor;$deviceOptions.ForeColor=$ink
$deviceOptions.AutoScaleMode='Dpi';Enable-WindowFit $deviceOptions
function Option-Label($text,$x,$y,$w,$h){$c=Label $text $x $y $w $h;$deviceOptions.Controls.Add($c);return $c}
function Option-Button($text,$x,$y,$w,$h){$c=Button $text $x $y $w $h;$deviceOptions.Controls.Add($c);return $c}
$null=Option-Label '指定裝置（只有辨識不明確時才需要手動選擇）' 24 15 570 28
$bIdentify=Option-Button '重新自動辨識' 582 12 174 35
$null=Option-Label '內建鍵盤（HPQ8001）' 24 63 460 25
$bBase=Option-Button '斷開後掃描' 582 58 174 34
$in=Combo 24 98;$deviceOptions.Controls.Add($in)
$null=Option-Label '外接鍵盤' 24 151 460 25
$bScan=Option-Button '連接後掃描' 582 146 174 34
$ex=Combo 24 185;$deviceOptions.Controls.Add($ex)
$startup=New-Object Windows.Forms.CheckBox
$startup.Text='登入 Windows 時啟動';$startup.Location=New-Object Drawing.Point(24,236);$startup.Size=New-Object Drawing.Size(340,30);$startup.Checked=[bool]$script:cfg.Startup;$deviceOptions.Controls.Add($startup)
$autoShield=New-Object Windows.Forms.CheckBox
$autoShield.Text='啟動 LAYR 時自動屏蔽';$autoShield.Location=New-Object Drawing.Point(24,274);$autoShield.Size=New-Object Drawing.Size(600,30);$autoShield.Checked=(Test-ApprovedShieldPair $script:cfg);$deviceOptions.Controls.Add($autoShield)
$autoShield.AccessibleDescription='僅記住明確核准且通過安全檢查的裝置組合。'
$bShot=Option-Button '快捷鍵管理' 24 327 170 38
$bFn=Option-Button '功能列與 Fn' 207 327 170 38
$bGuide=Option-Button '使用引導' 390 327 170 38
$bHide=Option-Button '縮小至系統匣' 573 327 183 38
$optionStatus=Option-Label '可先使用自動辨識；若多個候選，請手動選擇。' 24 376 732 36
$optionStatus.ForeColor=$muted
$bOptionsClose=Option-Button '完成' 582 416 174 34
$deviceOptions.CancelButton=$bOptionsClose
Name-Control $in '內建鍵盤裝置' 'Internal keyboard device'
Name-Control $ex '外接鍵盤裝置' 'External keyboard device'
Name-Control $status '鍵盤切換狀態' 'Keyboard switching status'
Name-Control $scanProgress '裝置掃描進度' 'Device scan progress'
$bStop.AccessibleDescription='解除內建鍵盤屏蔽並暫停所有快捷鍵，規則仍保留。'
$i=0;foreach($ctl in @($bResumeShot,$bArm,$bPauseShield,$bStop,$bStudio,$bOptions)){$ctl.TabIndex=$i;$i++}
$i=0;foreach($ctl in @($bIdentify,$bBase,$in,$bScan,$ex,$startup,$autoShield,$bShot,$bFn,$bGuide,$bHide,$bOptionsClose)){$ctl.TabIndex=$i;$i++}
# No default button is permitted to arm a filter by pressing Enter in another field.
$f.AcceptButton=$null

$tip=New-Object Windows.Forms.NotifyIcon
if(Test-Path (Join-Path $dir 'KeySwitch.ico')){$tip.Icon=New-Object Drawing.Icon((Join-Path $dir 'KeySwitch.ico'))}else{$tip.Icon=[Drawing.SystemIcons]::Application};$f.Icon=$tip.Icon;$tip.Text='LAYR 鍵盤管理';$tip.Visible=$true
if($script:taskbarIdentityReady){
  try{
    $launcher=Join-Path $dir 'KeySwitch.exe'
    $launchCommand=if(Test-Path -LiteralPath $launcher){'"'+$launcher+'"'}else{'"'+$ps+'" -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "'+$main+'"'}
    [LayrShell.TaskbarIdentity]::ApplyWindow($f.Handle,(Join-Path $dir 'KeySwitch.ico'),$launchCommand)
  }catch{Log "Window taskbar identity unavailable: $_"}
}

$menu=New-Object Windows.Forms.ContextMenuStrip
$mOpen=$menu.Items.Add('開啟設定')
$mGuide=$menu.Items.Add('首次使用引導')
$mShot=$menu.Items.Add('快捷鍵管理')
$mScreenshots=$menu.Items.Add('開啟截圖資料夾')
$mStudio=$menu.Items.Add('Keyboard Studio')
$mProfiles=$menu.Items.Add('切換設定檔')
$mFn=$menu.Items.Add('功能列設定')
$mFnOff=$menu.Items.Add('暫停功能列反轉')
$mShotResume=$menu.Items.Add('恢復快捷鍵')
$mShotOff=$menu.Items.Add('暫停所有自訂快捷鍵')
$mShieldOnly=$menu.Items.Add('只暫停輸入屏蔽（保留快捷鍵）')
$mStop=$menu.Items.Add('緊急恢復／一鍵暫停全部')
$mBackup=$menu.Items.Add('匯出完整設定備份…')
$mBackups=$menu.Items.Add('開啟升級備份資料夾')
$mRestore=$menu.Items.Add('安全還原設定備份…')
$mExit=$menu.Items.Add('恢復並離開')
$tip.ContextMenuStrip=$menu
function State([string]$s){$status.Text=$s;if($optionStatus){$optionStatus.Text=$s};Log $s}
function Show-Window{$f.Show();$f.WindowState='Normal';Fit-VisibleWindow $f;$f.Activate()}
function Populate($box,$devices,$selected){
  $box.Items.Clear();$box.DisplayMember='Display'
  foreach($d in @($devices)){
    $o=[pscustomobject]@{Id=$d.InstanceId;Kind=$d.Kind;FriendlyName=$d.FriendlyName;Display=("[$($d.Kind)] $($d.FriendlyName)  |  $($d.InstanceId)")}
    $idx=$box.Items.Add($o)
    if($d.InstanceId -eq $selected){$box.SelectedIndex=$idx}
  }
  if($box.SelectedIndex -lt 0 -and $box.Items.Count -eq 1){$box.SelectedIndex=0}
}

$script:scanTask=$null
$script:scanMode=''
$script:scanStarted=[DateTime]::MinValue
$script:scanTimedOut=$false
$script:homeScanState='None';$script:homeRescanAt=0L;$script:pendingHomeApproval=$null;$script:driverInstallRequested=$false
function Read-ShieldUiState{
  $session=$script:filter
  $running=$false;$stopping=$false;$proof=$false;$blocked=$false;$releaseFailed=$script:filterRecoveryFailed;$workerStatus=''
  if($session){
    $running=$session.IsRunning;$stopping=$session.IsStopping;$proof=$session.IsAwaitingProof;$blocked=$session.IsBlocked
    $releaseFailed=$releaseFailed -or $session.ReleaseFailed;$workerStatus=$session.Status
  }
  Shield-UiDecision ($null -ne $session) $running $stopping $proof $blocked $releaseFailed ($null -ne $script:scanTask) ([bool]$script:probeReady) $workerStatus
}
function Refresh-ShieldUi{
  $view=Read-ShieldUiState
  $english=$script:cfg.Language -eq 'en-US'
  $driver=Test-Path -LiteralPath (Join-Path $dir 'interception.dll')
  $action=Home-Action $view ([bool]$in.SelectedItem) ([bool]$ex.SelectedItem) $driver $script:homeScanState
  $badgeText=switch($view){
    'Ready'{if($english){'Blocking: off'}else{'內建鍵盤可使用'}}
    'Proof'{if($english){'Verification pending'}else{'自動監控・尚未確認'}}
    'Blocked'{if($english){'Blocking active'}else{'已啟用屏蔽'}}
    'Waiting'{if($english){'Awaiting keyboard'}else{'等待外接鍵盤'}}
    'Checking'{if($english){'Checking…'}else{'正在安全確認…'}}
    'Stopping'{if($english){'Restoring…'}else{'正在解除屏蔽…'}}
    'RecoveryFailed'{if($english){'Restart required'}else{'請重新開機'}}
    'Scanning'{if($english){'Scanning…'}else{'裝置辨識中…'}}
    default{if($english){'Unavailable'}else{'掃描元件不可用'}}
  }
  $buttonText=switch($action){
    'Enable'{if($english){'Start automatic switching'}else{'開始自動切換'}}
    'Driver'{if($english){'Install keyboard support'}else{'安裝鍵盤支援'}}
    'Choose'{if($english){'Choose keyboards'}else{'選擇鍵盤'}}
    'Scan'{if($english){'Detect keyboards'}else{'自動辨識鍵盤'}}
    default{$badgeText}
  }
  $instruction=switch($view){
    'Ready'{switch($action){
      'Enable'{if($english){'Ready. Start automatic switching; no typing test.'}else{'裝置已辨識，直接開始自動切換，不需要打字測試。'}}
      'Driver'{if($english){'Install optional keyboard support, then restart Windows.'}else{'已辨識鍵盤；首次需安裝選用鍵盤支援，完成後重新開機。'}}
      'Choose'{if($english){'Select the intended keyboards. No new device is assumed.'}else{'有多個候選或已記住的鍵盤不在。請選擇指定裝置。'}}
      default{if($script:homeScanState -eq 'Unsupported'){if($english){'This internal keyboard is not supported. Shortcuts still work.'}else{'目前筆電尚不支援內建屏蔽；仍可使用快捷鍵。'}}else{if($english){'Connect an external keyboard, then detect.'}else{'接上外接鍵盤，再按自動辨識。'}}}
    }}
    'Proof'{if($english){'No action needed. Monitoring; blocking not yet confirmed.'}else{'不需操作：背景持續確認屏蔽，尚未取得成功證據。'}}
    'Blocked'{if($english){'Use your external keyboard. Disconnect it to restore.'}else{'可使用外接鍵盤；拔除或斷線時會要求恢復內建鍵盤。'}}
    'Waiting'{if($english){'Reconnect the selected external keyboard.'}else{'接上指定外接鍵盤即可，不必再按啟用。'}}
    'Checking'{if($english){'Checking the selected devices and driver.'}else{'正在安全檢查，不需額外操作。'}}
    'Stopping'{if($english){'Wait for the internal keyboard to be restored.'}else{'請稍候：先等候完成內建鍵盤解除屏蔽。'}}
    'RecoveryFailed'{if($english){'Use the mouse to restart Windows.'}else{'用滑鼠重新開機；不要再次嘗試屏蔽。'}}
    'Scanning'{if($english){'Detecting keyboards in the background.'}else{'正在背景辨識鍵盤，不需操作。'}}
    default{if($english){'Reinstall LAYR to restore device scanning.'}else{'請重新安裝 LAYR，修復裝置掃描元件。'}}
  }
  if($nextStep.Text -ne $instruction){$nextStep.Text=$instruction}
  if($bArm.Text -ne $buttonText){$bArm.Text=$buttonText}
  if($shieldBadge.Text -ne $badgeText){$shieldBadge.Text=$badgeText}
  $shieldInk=if($view -eq 'Blocked'){$goodInk}elseif($view -eq 'RecoveryFailed'){$dangerInk}elseif($view -in @('Proof','Waiting','Checking','Stopping','Scanning')){$waitInk}else{$ink}
  if($shieldBadge.ForeColor -ne $shieldInk){$shieldBadge.ForeColor=$shieldInk}
  $bArm.Enabled=($action -ne 'Wait' -and !$script:scanTask)
  if($homeInternal){
    $a=if($in.SelectedItem){[string]$in.SelectedItem.FriendlyName}elseif($script:cfg.Internal){if($english){'Remembered (not detected)'}else{'已記住・尚未辨識'}}else{if($english){'Not detected'}else{'尚未辨識'}}
    $b=if($ex.SelectedItem){[string]$ex.SelectedItem.FriendlyName+' · '+[string]$ex.SelectedItem.Kind}elseif($script:cfg.External){if($english){'Remembered (not detected)'}else{'已記住・尚未辨識'}}else{if($english){'Not detected'}else{'尚未辨識'}}
    if($homeInternal.Text -ne $a){$homeInternal.Text=$a};if($homeExternal.Text -ne $b){$homeExternal.Text=$b}
    if($homeShortcut){
      $shortcut=Home-ShortcutState ([bool]$script:shotHelper) ([bool]$script:shortcutEditing) ([int]$script:shotWanted) ([bool]$script:shotActivationFailed) $english
      $partial=($script:shotWanted -eq 1 -and !$script:shotActivationFailed -and [bool]$script:shotHelper.AdvancedRegistrationFailed -and !$script:shortcutEditing)
      if($partial){$shortcut=if($english){'Partly paused'}else{'部分快捷鍵暫停'}}
      $shortcutInk=if($script:shotActivationFailed -and $script:shotWanted -eq 1){$dangerInk}elseif($partial -or $script:shotWanted -in @(-2,2,3)){$waitInk}elseif($script:shotWanted -eq 1 -and !$script:shortcutEditing){$goodInk}else{$ink}
      if($homeShortcut.Text -ne $shortcut){$homeShortcut.Text=$shortcut}
      if($homeShortcut.ForeColor -ne $shortcutInk){$homeShortcut.ForeColor=$shortcutInk}
      if($homeShortcutHint){
        $hint=if(!$script:shotHelper){if($english){'Reinstall LAYR to repair shortcuts.'}else{'重新安裝 LAYR 以修復快捷鍵元件。'}}
          elseif($script:shortcutEditing){if($english){'Close Keyboard Studio to resume.'}else{'關閉 Keyboard Studio 後恢復。'}}
          elseif($partial -or ($script:shotWanted -eq 1 -and $script:shotActivationFailed)){if($english){'Resolve conflicts, then restore shortcuts.'}else{'排除按鍵衝突後按恢復快捷鍵。'}}
          elseif($script:shotWanted -eq 2){if($english){'Reconnect the selected keyboard.'}else{'連接指定鍵盤，或按恢復重新確認。'}}
          elseif($script:shotWanted -eq 3){if($english){'Waiting for the selected profile.'}else{'等待設定檔的指定裝置。'}}
          elseif($script:shotWanted -in @(-2,0)){if($english){'Restore saved rules without blocking.'}else{'可恢復已儲存規則，不會啟用屏蔽。'}}
          else{''}
        if($homeShortcutHint.Text -ne $hint){$homeShortcutHint.Text=$hint}
      }
      if($bResumeShot){$bResumeShot.Enabled=([bool]$script:shotHelper -and !$script:shortcutEditing -and !$script:closing)}
      if($mShotResume){$mShotResume.Enabled=([bool]$script:shotHelper -and !$script:shortcutEditing -and !$script:closing)}
    }
    # If a shortcut dialog left a stale status, never present it as shield
    # confirmation. The distinct live shortcut row above remains authoritative.
    if($view -eq 'Blocked' -and $status.Text -ne [string]$script:filter.Status){$status.Text=[string]$script:filter.Status}
    $bPauseShield.Enabled=($view -in @('Proof','Blocked','Waiting','Checking') -and [bool]$script:filter)
    $canSelect=(!$script:filter -and !$script:scanTask)
    foreach($ctl in @($in,$ex,$bBase,$bScan,$bIdentify)){$ctl.Enabled=$canSelect}
  }
}
function Scan-Buttons([bool]$enabled){
  foreach($ctl in @($bBase,$bScan,$bIdentify)){$ctl.Enabled=($enabled -and !$script:filter)}
  $bArm.Enabled=($enabled -and !$script:filter -and !$script:filterRecoveryFailed -and $script:probeReady)
  $scanProgress.Visible=!$enabled
  if($enabled){$scanProgress.MarqueeAnimationSpeed=0}else{$scanProgress.MarqueeAnimationSpeed=30}
}

function Start-Scan([string]$mode){
  if(!$script:probeReady){$bArm.Enabled=$false;State '原生掃描元件無法載入，請重新安裝。';return}
  if($script:scanTask){State '上一個掃描仍在進行，請稍候。';return}
  $script:scanMode=$mode;$script:scanStarted=Get-Date;$script:scanTimedOut=$false
  Scan-Buttons $false
  $scanText=switch($mode){'baseline'{'正在掃描內建鍵盤…'} 'inserted'{'正在偵測外接 USB／藍牙鍵盤…'} default{'正在讀取鍵盤裝置…'}}
  State $scanText
  try{$script:scanTask=[KeySwitch22.DeviceProbe]::SnapshotAsync()}
  catch{Scan-Buttons $true;State "無法開始掃描：$($_.Exception.Message)"}
}
$scanTimer=New-Object Windows.Forms.Timer
$scanTimer.Interval=150
$scanTimer.Add_Tick({
  if(!$script:scanTask){return}
  if(!$script:scanTask.IsCompleted){
    if(!$script:scanTimedOut -and ((Get-Date)-$script:scanStarted).TotalSeconds -ge 12){
      $script:scanTimedOut=$true
      $scanProgress.Visible=$false;$scanProgress.MarqueeAnimationSpeed=0
      State 'Windows 裝置掃描逾時；視窗仍可操作。請等待或由系統匣恢復並離開。'
      Log 'Background keyboard inventory timed out'
    }
    return
  }
  $task=$script:scanTask;$mode=$script:scanMode;$timedOut=$script:scanTimedOut
  $script:scanTask=$null;Scan-Buttons $true
  try{
    $all=@($task.Result)
    if($timedOut){State '逾時的掃描已結束，請重新按掃描以避免使用過期的裝置結果。';return}
    if($mode -eq 'baseline'){
      $script:homeScanState='Manual'
      $script:baseline=@($all | Where-Object {$_.Kind -ne 'Bluetooth' -or $_.Connected} | ForEach-Object {$_.InstanceId})
      $candidates=@($all | Where-Object {$_.Kind -eq 'Internal' -and (Test-HpInternal $_.InstanceId)})
      Populate $in $candidates $script:cfg.Internal
      $ex.Items.Clear()
      if($candidates.Count -eq 0){State '找不到本測試版支援的 HPQ8001 內建鍵盤。'}
      else{State "已找到 $($candidates.Count) 個內建鍵盤候選，請插回接收器或連接藍牙鍵盤。"}
    }elseif($mode -eq 'inserted'){
      $script:homeScanState='Manual'
      $found=@($all | Where-Object {$_.Connected -and (($_.Kind -eq 'USB' -and $script:baseline -notcontains $_.InstanceId) -or $_.Kind -eq 'Bluetooth')})
      Populate $ex $found $script:cfg.External
      if($found.Count -eq 0){State '找不到已連線的外接鍵盤。藍牙請確認 Windows 顯示已連線，稍候再掃描。'}
      else{State "已找到 $($found.Count) 個可用外接鍵盤介面，請選擇後啟用。"}
    }else{
      $pair=Resolve-SetupPair $all $script:cfg
      Populate $in $pair.Internal $pair.InternalId
      Populate $ex $pair.External $pair.ExternalId
      if(!$pair.InternalId){$in.SelectedIndex=-1};if(!$pair.ExternalId){$ex.SelectedIndex=-1}
      $script:homeScanState=$pair.State
      if($script:armed){State '輸入屏蔽模式執行中'}
      elseif($pair.State -eq 'Ready'){State '已自動辨識指定內建與外接鍵盤。'}
      elseif($pair.State -eq 'Unsupported'){State '此機型尚未支援屏蔽；快捷鍵仍可使用。'}
      elseif($pair.State -eq 'Ambiguous' -or $pair.State -eq 'SavedMissing'){State '請選擇指定鍵盤，不會自動更換已記住的裝置。'}
      else{State '請接上外接鍵盤，LAYR 會重新辨識。'}
    }
    Refresh-ShieldUi
  }catch{
    State "掃描失敗：$($_.Exception.Message)"
    Log "Background inventory failed: $_"
  }
})
$scanTimer.Start()

function Save-Config{if(!(Test-Path -LiteralPath $fnPause) -and $script:cfg.PSObject.Properties['ShortcutResume']){$script:cfg.ShortcutResume=$null};if(Get-Command Store-ActiveProfile -ErrorAction SilentlyContinue){Store-ActiveProfile};Save-Json $config $script:cfg}

# Screenshot module: capture only on an explicitly registered hotkey or test click.
# Full desktop is copied or saved locally only in response to the configured shortcut.
$script:shotHelper=$null
$script:deviceWatch=$null
$script:lastDeviceSerial=0
$script:lastHardDeviceSerial=0
$script:lastPowerSerial=0
$script:lastShortcutWarning=''
$script:lastAdvancedWarning=''
$script:shotActivationFailed=$false
$script:shotWanted=-1
$script:shotTask=$null
$script:shotTaskId=''
$script:shotRefresh=$false
$script:shotCheckedId=''
$script:shotLastChecked=0L
$script:shotStarted=0L
$script:shotConnected=$false
$script:shotBluetoothContainer=[Guid]::Empty
$script:shortcutEditing=$false
# Local-only material preference. Imported backups never silently opt in to desktop sampling.
function Get-GlassOptions($data){
  $default=[KeySwitch21.GlassOptions]::Default
  if($data -isnot [pscustomobject]){return $default}
  $values=@()
  foreach($name in @('Refraction','Dispersion','Blur','Band','BorderWidth','BorderOpacity','Shape','TrackHeight','PanelHeight','CornerRadius','SliderStyle','IconStyle','HideTenths')){
    $v=$data.$name
    if($name -eq 'HideTenths' -and $null -eq $v -and ($data.HideSeconds -is [int] -or $data.HideSeconds -is [long]) -and $data.HideSeconds -ge 2 -and $data.HideSeconds -le 10){
      # Shorten the former 5-second default; preserve other deliberate values.
      $v=if($data.HideSeconds -eq 5){$default.HideTenths}else{[int]$data.HideSeconds*10}
    }
    if(($v -is [int] -or $v -is [long]) -and $v -ge -10000 -and $v -le 10000){$values+=[int]$v}else{$values+=[int]$default.$name}
  }
  return [KeySwitch21.GlassOptions]::new(($data.Mode -ceq 'Optical'),$values[0],$values[1],$values[2],$values[3],$values[4],$values[5],$values[6],$values[7],$values[8],$values[9],$values[10],$values[11],$values[12])
}
function Glass-SettingsRecord($o){
  [pscustomobject]@{Mode=$(if($o.Optical){'Optical'}else{'Acrylic'});Refraction=$o.Refraction;Dispersion=$o.Dispersion;Blur=$o.Blur;Band=$o.Band;BorderWidth=$o.BorderWidth;BorderOpacity=$o.BorderOpacity;Shape=$o.Shape;TrackHeight=$o.TrackHeight;PanelHeight=$o.PanelHeight;CornerRadius=$o.CornerRadius;SliderStyle=$o.SliderStyle;IconStyle=$o.IconStyle;HideTenths=$o.HideTenths}
}
$script:shortcutActions=[ordered]@{'全螢幕截圖（剪貼簿）'='Clipboard';'全螢幕截圖（儲存 PNG）'='Save';'開啟螢幕剪取'='Snip';'音量增加'='VolumeUp';'音量減少'='VolumeDown';'靜音／取消靜音'='Mute';'播放／暫停'='PlayPause';'上一首'='Previous';'下一首'='Next';'計算機'='Calculator';'檔案總管'='Explorer';'Windows 設定'='Settings';'鎖定電腦'='Lock';'亮度增加（自動）'='BrightnessUp';'亮度降低（自動）'='BrightnessDown';'外接螢幕亮度增加（游標所在）'='BrightnessExternalUp';'外接螢幕亮度降低（游標所在）'='BrightnessExternalDown'}
if($script:cfg.Language -eq 'en-US'){
  $script:shortcutActions=[ordered]@{'Full screen → clipboard'='Clipboard';'Full screen → PNG file'='Save';'Snipping Tool'='Snip';'Volume up'='VolumeUp';'Volume down'='VolumeDown';'Mute'='Mute';'Play / pause'='PlayPause';'Previous track'='Previous';'Next track'='Next';'Calculator'='Calculator';'File Explorer'='Explorer';'Windows Settings'='Settings';'Lock screen'='Lock';'Brightness up (auto)'='BrightnessUp';'Brightness down (auto)'='BrightnessDown';'External brightness up (cursor)'='BrightnessExternalUp';'External brightness down (cursor)'='BrightnessExternalDown'}
}

try{
  Add-Type -ReferencedAssemblies 'System.dll','System.Windows.Forms.dll','System.Drawing.dll','System.Management.dll','System.Web.Extensions.dll','Microsoft.CSharp.dll','System.Core.dll' -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using System.Management;
namespace KeySwitch21 {
  public sealed class DeviceWatch : NativeWindow, IDisposable {
    const int WM_DEVICECHANGE=0x0219, WM_POWERBROADCAST=0x0218;
    [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)] struct Filter {
      public int Size,Type,Reserved;
      public Guid ClassGuid;
      public char Name;
    }
    [DllImport("user32.dll",CharSet=CharSet.Unicode,SetLastError=true)]
    static extern IntPtr RegisterDeviceNotification(IntPtr recipient,ref Filter filter,uint flags);
    [DllImport("user32.dll",SetLastError=true)]
    static extern bool UnregisterDeviceNotification(IntPtr registration);
    IntPtr usb,keyboard;
    int serial,powerSerial,hardSerial;
    public int HardSerial {get{return hardSerial;}}
    public static int DeviceChangeKind(int message,int code){
      if(message==WM_POWERBROADCAST&&(code==4||code==7||code==0x12))return 2;
      if(message!=WM_DEVICECHANGE)return 0;
      if(code==0x8003||code==0x8004)return 2;
      if(code==7||code==0x8000)return 1;
      return 0;
    }
    public int PowerSerial { get { return powerSerial; } }
    public int Serial { get { return serial; } }
    public bool Registered { get { return usb!=IntPtr.Zero||keyboard!=IntPtr.Zero; } }
    public DeviceWatch() {
      CreateHandle(new CreateParams());
      usb=Register(new Guid("A5DCBF10-6530-11D2-901F-00C04FB951ED"));
      keyboard=Register(new Guid("884B96C3-56EF-11D1-BC8C-00A0C91405DD"));
    }
    IntPtr Register(Guid guid) {
      Filter f=new Filter();
      f.Size=Marshal.SizeOf(typeof(Filter));f.Type=5;f.ClassGuid=guid;
      return RegisterDeviceNotification(Handle,ref f,0);
    }
    protected override void WndProc(ref Message m) {
      if(m.Msg==WM_DEVICECHANGE||m.Msg==WM_POWERBROADCAST) {
        int p=m.WParam.ToInt32();
        int kind=DeviceChangeKind(m.Msg,p);
        if(kind!=0) {
          unchecked { serial++;if(kind==2)hardSerial++;if(m.Msg==WM_POWERBROADCAST)powerSerial++; }
        }
      }
      base.WndProc(ref m);
    }
    public void Dispose() {
      if(usb!=IntPtr.Zero)UnregisterDeviceNotification(usb);
      if(keyboard!=IntPtr.Zero)UnregisterDeviceNotification(keyboard);
      usb=keyboard=IntPtr.Zero;DestroyHandle();
    }
  }
  public sealed class InstalledAppInfo {
    public string Name {get;set;}
    public string Id {get;set;}
    public override string ToString(){return Name;}
  }
  public sealed class ShortcutRule {
    public uint Key {get;set;}
    public uint Modifiers {get;set;}
    public string Action {get;set;}
  }
  public sealed class CaptureBox : TextBox {
    [DllImport("user32.dll")] static extern short GetKeyState(int key);
    public uint CapturedKey {get;private set;}
    public uint CapturedModifiers {get;private set;}
    public bool MediaCommand {get;private set;}
    public bool ProbeOnly {get;set;}
    public CaptureBox(){ReadOnly=true;ShortcutsEnabled=false;Text="點一下，再按組合鍵";AccessibleDescription="Tab moves forward; Shift+Tab moves backward. Other keys are inspected only while focused.";}
    // Tab is not a supported programmable shortcut in LAYR; never trap keyboard navigation.
    public static int NavigationDirection(Keys data){
      if(data==Keys.Tab)return 1;
      if(data==(Keys.Tab|Keys.Shift))return -1;
      return 0;
    }
    bool Navigate(Keys data){
      int dir=NavigationDirection(data);
      if(dir==0)return false;
      Form form=FindForm();
      if(form!=null)form.SelectNextControl(this,dir>0,true,true,true);
      else if(Parent!=null)Parent.SelectNextControl(this,dir>0,true,true,true);
      return true;
    }
    public void SetCapture(uint key,uint modifiers) {
      CapturedKey=key;CapturedModifiers=modifiers;MediaCommand=false;
      Text=key==0?"點一下，再按組合鍵":HotkeyWindow.Describe(key,modifiers);
    }
    bool Detect(Keys data) {
      uint key=(uint)(data&Keys.KeyCode), mods=0;
      if((data&Keys.Alt)!=0)mods|=1;
      if((data&Keys.Control)!=0)mods|=2;
      if((data&Keys.Shift)!=0)mods|=4;
      if(GetKeyState(91)<0||GetKeyState(92)<0)mods|=8;
      if(key==16||key==17||key==18||key==91||key==92||(key>=160&&key<=165))return true;
      if(!ProbeOnly)SetCapture(key,mods);
      return true;
    }
    protected override bool ProcessCmdKey(ref Message msg,Keys data) {
      if(Focused){if(Navigate(data))return true;return Detect(data);}
      return base.ProcessCmdKey(ref msg,data);
    }
    protected override bool ProcessDialogKey(Keys data){
      if(Focused && Navigate(data))return true;
      return base.ProcessDialogKey(data);
    }
    protected override void OnKeyDown(KeyEventArgs e) {
      if(Focused){if(!Navigate(e.KeyData))Detect(e.KeyData);e.Handled=true;e.SuppressKeyPress=true;return;}
      base.OnKeyDown(e);
    }
    // Browser commands 1–7 and media/launch commands 8–18 correspond to VK 166–183.
    // An application command alone is not proof of a globally interceptable key.
    public static uint AppCommandKey(int command){return command>=1&&command<=18?(uint)(165+command):0;}
    public void SetCommandCapture(uint key){
      CapturedKey=key;CapturedModifiers=0;MediaCommand=true;
      Text=HotkeyWindow.Describe(key,0)+"（僅應用程式指令）";
    }
    protected override void WndProc(ref Message m) {
      if(Focused && m.Msg==0x0319) {
        int cmd=(int)((m.LParam.ToInt64()>>16)&0xFFF);
        uint key=AppCommandKey(cmd);
        if(key!=0){
          if(ProbeOnly){if(CapturedKey==0){MediaCommand=true;Text="僅多媒體指令，等待實體按鍵";}}
          else{SetCommandCapture(key);}
          m.Result=new IntPtr(1);return;
        }
      }
      base.WndProc(ref m);
    }
  }
  public sealed class FunctionRowRule {
    public uint Key {get;set;}
    public uint ReturnKey {get;set;}
    public bool MediaFirst {get;set;}
    public string Action {get;set;}
    public string Payload {get;set;}
    public string AppName {get;set;}
  }
  // Opt-in software Fn inversion. Only the explicitly selected F/media keys are inspected;
  // ordinary text, modifiers and injected events are never collected or stored.
  internal sealed class FunctionRowHook : IDisposable {
    const int WH_KEYBOARD_LL=13;
    const uint WM_QUIT=0x12, WM_FN=0x8041, WM_PROBE=0x8042, WM_SCREENSHOT=0x8043;
    [StructLayout(LayoutKind.Sequential)] struct KeyData {
      public uint Key, Scan, Flags, Time; public UIntPtr Extra;
    }
    [StructLayout(LayoutKind.Sequential)] struct NativeMessage {
      public IntPtr Hwnd; public uint Message; public UIntPtr WParam; public IntPtr LParam;
      public uint Time; public int X,Y; public uint Private;
    }
    delegate IntPtr HookProc(int code,IntPtr w,IntPtr l);
    [DllImport("user32.dll",SetLastError=true)] static extern IntPtr SetWindowsHookEx(int type,HookProc callback,IntPtr module,uint thread);
    [DllImport("user32.dll")] static extern bool UnhookWindowsHookEx(IntPtr hook);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hook,int code,IntPtr w,IntPtr l);
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int vk);
    [DllImport("user32.dll",SetLastError=true)] static extern bool PostMessage(IntPtr hwnd,uint msg,IntPtr w,IntPtr l);
    [DllImport("user32.dll")] static extern bool PeekMessage(out NativeMessage msg,IntPtr hwnd,uint min,uint max,uint remove);
    [DllImport("user32.dll")] static extern int GetMessage(out NativeMessage msg,IntPtr hwnd,uint min,uint max);
    [DllImport("user32.dll")] static extern bool PostThreadMessage(uint tid,uint msg,IntPtr w,IntPtr l);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode)] static extern IntPtr GetModuleHandle(string name);
    readonly HashSet<uint> keys=new HashSet<uint>(), held=new HashSet<uint>(), repeatKeys=new HashSet<uint>();
    readonly Dictionary<uint,uint> repeatAt=new Dictionary<uint,uint>();
    readonly IntPtr target;
    readonly int generation;
    readonly bool probe;
    readonly bool screenshotPair, screenshotClipboard, screenshotSnip;
    readonly HookProc callback;
    readonly System.Threading.ManualResetEvent ready=new System.Threading.ManualResetEvent(false);
    readonly System.Threading.Thread thread;
    volatile bool running=true;
    volatile bool installed;
    long heartbeat=Stopwatch.GetTimestamp();
    internal void Beat(){System.Threading.Interlocked.Exchange(ref heartbeat,Stopwatch.GetTimestamp());}
    bool Fresh(){return Stopwatch.GetTimestamp()-System.Threading.Interlocked.Read(ref heartbeat)<Stopwatch.Frequency*3/2;}
    uint threadId;
    internal FunctionRowHook(FunctionRowRule[] rows,IntPtr target,int generation,bool probe=false,bool screenshotPair=false,bool screenshotClipboard=false,bool screenshotSnip=false) {
      this.target=target;this.generation=generation;this.probe=probe;this.screenshotPair=screenshotPair;this.screenshotClipboard=screenshotClipboard;this.screenshotSnip=screenshotSnip;
      if(screenshotPair)keys.Add(45);
      else if(probe){for(uint k=112;k<=183;k++)if(IsCandidate(k))keys.Add(k);}
      else foreach(var r in rows){foreach(uint key in HotkeyWindow.FunctionInterceptKeys(r)){keys.Add(key);if(HotkeyWindow.FunctionBrightnessRepeat(r,key))repeatKeys.Add(key);}}
      callback=Handle;
      thread=new System.Threading.Thread(Loop);thread.IsBackground=true;thread.Start();
    }
    internal bool StartOK(){return ready.WaitOne(1500)&&installed;}
    void Loop() {
      IntPtr hook=IntPtr.Zero;
      try {
        threadId=GetCurrentThreadId();
        NativeMessage msg;PeekMessage(out msg,IntPtr.Zero,0,0,0);
        if(running)hook=SetWindowsHookEx(WH_KEYBOARD_LL,callback,GetModuleHandle(null),0);
        installed=hook!=IntPtr.Zero;ready.Set();
        if(installed&&running)while(GetMessage(out msg,IntPtr.Zero,0,0)>0){}
      } catch {} finally {
        if(hook!=IntPtr.Zero)UnhookWindowsHookEx(hook);
        installed=false;ready.Set();
      }
    }
    internal static bool ModifiersDown() {
      return GetAsyncKeyState(16)<0||GetAsyncKeyState(17)<0||GetAsyncKeyState(18)<0||GetAsyncKeyState(91)<0||GetAsyncKeyState(92)<0;
    }
    internal static uint ExactModifiers(){
      uint mods=0;
      if(GetAsyncKeyState(18)<0)mods|=1;
      if(GetAsyncKeyState(17)<0)mods|=2;
      if(GetAsyncKeyState(16)<0)mods|=4;
      if(GetAsyncKeyState(91)<0||GetAsyncKeyState(92)<0)mods|=8;
      return mods;
    }
    internal static int ScreenshotAction(uint key,uint mods,uint flags,bool clipboard,bool save,bool snip=false){
      if(key!=45||(flags&0x32)!=0)return 0; // Ignore injected/Alt events.
      if(mods==8&&save)return 2;
      if(mods==0&&clipboard)return 1;
      if(mods==0&&snip)return 3;
      return 0;
    }
    internal static bool IsCandidate(uint key){return (key>=112&&key<=135)||(key>=166&&key<=183);}
    internal static bool ShouldIntercept(uint key,uint flags,bool modifier,bool mapped) {
      return mapped&&IsCandidate(key)&&(flags&0x12)==0&&!modifier&&(flags&0x20)==0;
    }
    IntPtr Handle(int code,IntPtr w,IntPtr l) {
      try {
        if(!probe&&!Fresh()){held.Clear();repeatAt.Clear();return CallNextHookEx(IntPtr.Zero,code,w,l);}
        if(code>=0&&running) {
          uint key=(uint)Marshal.ReadInt32(l); // never parse non-candidate keys
          if(keys.Contains(key)) {
            KeyData data=(KeyData)Marshal.PtrToStructure(l,typeof(KeyData));
            if((data.Flags&0x12)==0) {
              int msg=w.ToInt32();
              if(msg==0x101||msg==0x105) {
                repeatAt.Remove(key);if(held.Remove(key))return new IntPtr(1);
              } else if(msg==0x100||msg==0x104) {
                if(probe){
                  if(ShouldIntercept(key,data.Flags,ModifiersDown(),true))PostMessage(target,WM_PROBE,new IntPtr((int)key),new IntPtr(generation));
                  return CallNextHookEx(IntPtr.Zero,code,w,l);
                }
                if(held.Contains(key)){
                  uint previous;
                  if(repeatKeys.Contains(key)&&repeatAt.TryGetValue(key,out previous)&&HotkeyWindow.BrightnessRepeatDue(previous,data.Time)&&ShouldIntercept(key,data.Flags,ModifiersDown(),true)){
                    if(PostMessage(target,WM_FN,new IntPtr((int)key),new IntPtr(generation)))repeatAt[key]=data.Time;
                  }
                  return new IntPtr(1);
                }
                // Only the configured Insert screenshot pair bypasses MOD_WIN registration.
                // Preserve all unrelated key combinations, do not inspect characters or intercept Win itself.
                if(screenshotPair){
                  uint mods=ExactModifiers();
                  int action=ScreenshotAction(key,mods,data.Flags,screenshotClipboard,true,screenshotSnip);
                  if(action!=0&&PostMessage(target,WM_SCREENSHOT,new IntPtr(action),new IntPtr(generation))){
                    held.Add(key);
                    if(action==2)HotkeyWindow.TryMaskScreenshotStartMenu(key,mods,data.Flags);
                    return new IntPtr(1);
                  }
                  return CallNextHookEx(IntPtr.Zero,code,w,l);
                }
                if(ShouldIntercept(key,data.Flags,ModifiersDown(),true)&&
                  PostMessage(target,WM_FN,new IntPtr((int)key),new IntPtr(generation))) {
                  held.Add(key);if(repeatKeys.Contains(key))repeatAt[key]=data.Time;return new IntPtr(1);
                }
              }
            }
          }
        }
      }catch{} // fail open
      return CallNextHookEx(IntPtr.Zero,code,w,l);
    }
    public void Dispose() {
      running=false;
      if(threadId!=0)PostThreadMessage(threadId,WM_QUIT,IntPtr.Zero,IntPtr.Zero);
      if(thread.Join(500))ready.Dispose();
    }
  }
  public sealed class AdvancedRule {
    public uint Key {get;set;}
    public uint Modifiers {get;set;}
    public string Gesture {get;set;}
    public string Action {get;set;}
    public string Payload {get;set;}
    public string Scope {get;set;}
    public string AppName {get;set;}
  }
  public sealed class GestureState {
    public const int DoubleMs=420, HoldMs=650;
    long first=-1;
    bool waiting, fired;
    // Deterministic timing independent of hooks; milliseconds must be monotonic.
    public bool Press(string kind,long now) {
      if(kind=="Press")return true;
      if(kind=="Double") {
        if(first>=0&&now-first<=DoubleMs){first=-1;return true;}
        first=now;return false;
      }
      if(kind=="Hold"){first=now;waiting=true;fired=false;}
      return false;
    }
    public bool Tick(string kind,long now,bool held) {
      if(kind=="Double"&&first>=0&&now-first>DoubleMs)first=-1;
      if(kind!="Hold"||!waiting)return false;
      if(!held){waiting=false;first=-1;return false;}
      if(!fired&&now-first>=HoldMs){fired=true;waiting=false;return true;}
      return false;
    }
  }
  public sealed class ReleaseCheckResult {
    public string Version {get;set;}
    public string Error {get;set;}
    public string DownloadUrl {get;set;}
    public string FileName {get;set;}
    public string Sha256 {get;set;}
    public long Size {get;set;}
  }
  public static class ReleaseCheck {
    public static string ParseLatest(string json) {
      if(String.IsNullOrEmpty(json)||json.Length>1048576)throw new InvalidDataException("Invalid release data.");
      var parser=new System.Web.Script.Serialization.JavaScriptSerializer();parser.MaxJsonLength=1048576;
      object[] items=parser.DeserializeObject(json) as object[];
      if(items==null)throw new InvalidDataException("Invalid release list.");
      Version best=null;string tag=null;
      foreach(object item in items) {
        var row=item as Dictionary<string,object>;object value,draft;
        if(row==null||!row.TryGetValue("draft",out draft)||!(draft is bool)||(bool)draft||!row.TryGetValue("tag_name",out value))continue;
        string candidate=value as string;
        if(candidate==null||!System.Text.RegularExpressions.Regex.IsMatch(candidate,@"^v\d+\.\d+\.\d+(-beta)?$"))continue;
        Version version;
        if(Version.TryParse(candidate.Substring(1).Replace("-beta",""),out version)&&(best==null||version>best)){best=version;tag=candidate;}
      }
      return tag;
    }
    // Exact repository, tag, asset name and SHA-256 must agree. Never execute a downloaded asset.
    public static ReleaseCheckResult ParseRelease(string json) {
      string tag=ParseLatest(json);
      var result=new ReleaseCheckResult{Version=tag};
      if(tag==null)return result;
      string name="LAYR-Setup-v"+tag.Substring(1).Replace("-beta","")+"-x64.exe";
      string canonical="https://github.com/s10102125/LAYR/releases/download/"+tag+"/"+name;
      var parser=new System.Web.Script.Serialization.JavaScriptSerializer();parser.MaxJsonLength=1048576;
      foreach(object item in (object[])parser.DeserializeObject(json)){
        var row=item as Dictionary<string,object>;object tagValue,assets,draft;
        if(row==null||!row.TryGetValue("tag_name",out tagValue)||!String.Equals(tagValue as string,tag,StringComparison.Ordinal)||!row.TryGetValue("draft",out draft)||!(draft is bool)||(bool)draft||!row.TryGetValue("assets",out assets))continue;
        var list=assets as object[];if(list==null)continue;
        foreach(object asset in list){
          var a=asset as Dictionary<string,object>;object n,u,d,size,state;
          if(a==null||!a.TryGetValue("name",out n)||!String.Equals(n as string,name,StringComparison.Ordinal)||!a.TryGetValue("browser_download_url",out u)||!String.Equals(u as string,canonical,StringComparison.Ordinal)||!a.TryGetValue("digest",out d)||!a.TryGetValue("size",out size)||!a.TryGetValue("state",out state)||!String.Equals(state as string,"uploaded",StringComparison.Ordinal))continue;
          string digest=d as string;long length;
          if(digest==null||!System.Text.RegularExpressions.Regex.IsMatch(digest,@"^sha256:[a-fA-F0-9]{64}$")||!Int64.TryParse(Convert.ToString(size,System.Globalization.CultureInfo.InvariantCulture),out length)||length<1||length>32*1024*1024)continue;
          if(result.DownloadUrl!=null)throw new InvalidDataException("Duplicate setup asset.");
          result.DownloadUrl=canonical;result.FileName=name;result.Sha256=digest.Substring(7).ToLowerInvariant();result.Size=length;
        }
      }
      return result;
    }
    public static bool VerifyFile(string path,long size,string digest) {
      if(size<1||size>32*1024*1024||String.IsNullOrEmpty(digest)||!System.Text.RegularExpressions.Regex.IsMatch(digest,@"^[a-fA-F0-9]{64}$"))return false;
      using(var stream=new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.Read)){
        if(stream.Length!=size)return false;
        using(var hash=System.Security.Cryptography.SHA256.Create()){
          string actual=BitConverter.ToString(hash.ComputeHash(stream)).Replace("-","");
          return String.Equals(actual,digest,StringComparison.OrdinalIgnoreCase);
        }
      }
    }
    public static System.Threading.Tasks.Task<ReleaseCheckResult> Start() {
      return System.Threading.Tasks.Task.Factory.StartNew(delegate {
        try{
          var request=(System.Net.HttpWebRequest)System.Net.WebRequest.Create("https://api.github.com/repos/s10102125/LAYR/releases?per_page=10");
          request.UserAgent="LAYR-UpdateCheck";request.Accept="application/vnd.github+json";request.Timeout=8000;request.ReadWriteTimeout=8000;request.AllowAutoRedirect=false;
          using(var response=request.GetResponse())using(var stream=response.GetResponseStream())using(var reader=new StreamReader(stream)){
            char[] buffer=new char[4096];var output=new System.Text.StringBuilder();int n;
            while((n=reader.Read(buffer,0,buffer.Length))>0){output.Append(buffer,0,n);if(output.Length>1048576)throw new IOException("Response too large.");}
            return ParseRelease(output.ToString());
          }
        }catch(Exception e){return new ReleaseCheckResult{Error=e.GetType().Name};}
      });
    }
  }
  // Lightweight no-focus screenshot feedback. Only shown after an explicit capture.
  public sealed class ScreenshotToast : Form {
    readonly Label mark,heading,detail;
    readonly Button folder,edit,close;
    readonly System.Windows.Forms.Timer timer;
    string output;
    Bitmap editorImage;
    bool opening;
    Action openStatus, recoverStatus;
    public ScreenshotToast(){
      FormBorderStyle=FormBorderStyle.None;ShowInTaskbar=false;TopMost=true;
      StartPosition=FormStartPosition.Manual;ClientSize=new Size(360,116);AutoScaleMode=AutoScaleMode.Dpi;
      BackColor=Color.FromArgb(30,30,32);ForeColor=Color.White;
      Font=new Font("Microsoft JhengHei UI",9F);
      mark=new Label{Text="LAYR  /  截圖",ForeColor=Color.FromArgb(180,180,183),Location=new Point(17,8),Size=new Size(285,18)};
      heading=new Label{Location=new Point(17,29),Size=new Size(306,25),Font=new Font("Microsoft JhengHei UI",12F,FontStyle.Bold)};
      detail=new Label{Location=new Point(17,58),Size=new Size(326,27),AutoEllipsis=true,ForeColor=Color.FromArgb(221,220,218)};
      folder=new Button{Text="開啟資料夾",Location=new Point(17,86),Size=new Size(113,24),FlatStyle=FlatStyle.Flat,BackColor=Color.FromArgb(55,55,58),ForeColor=Color.White};
      folder.FlatAppearance.BorderSize=0;
      edit=new Button{Text="在剪取工具中編輯",Location=new Point(17,86),Size=new Size(142,24),FlatStyle=FlatStyle.Flat,BackColor=Color.FromArgb(55,55,58),ForeColor=Color.White};
      edit.FlatAppearance.BorderSize=0; edit.Click+=delegate{ActivatePrimary();};
      folder.Location=new Point(167,86);
      foreach(Control area in new Control[]{this,mark,heading,detail})area.Click+=delegate{ActivatePrimary();};
      close=new Button{Text="×",Location=new Point(320,4),Size=new Size(32,28),FlatStyle=FlatStyle.Flat,BackColor=BackColor,ForeColor=Color.White};
      close.FlatAppearance.BorderSize=0;
      close.Click+=delegate{Dismiss();};
      folder.Click+=delegate{if(recoverStatus!=null){ActivateRecovery();return;}try{if(!String.IsNullOrEmpty(output)){string dir=Path.GetDirectoryName(output);if(Directory.Exists(dir))Process.Start(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),"explorer.exe"),"\""+dir+"\"");}}catch{}Dismiss();};
      Controls.AddRange(new Control[]{mark,heading,detail,edit,folder,close});
      timer=new System.Windows.Forms.Timer();timer.Tick+=delegate{Dismiss();};
    }
    protected override bool ShowWithoutActivation{get{return true;}}
    protected override CreateParams CreateParams{get{var p=base.CreateParams;p.ExStyle|=0x08000000|0x80;return p;}}
    void ClearEditor(){if(editorImage!=null){editorImage.Dispose();editorImage=null;}Cursor=Cursors.Default;mark.Cursor=heading.Cursor=detail.Cursor=Cursors.Default;}
    void ClearStatusActions(){openStatus=null;recoverStatus=null;}
    public void Dismiss(){timer.Stop();Hide();ClearEditor();ClearStatusActions();}
    public void ActivatePrimary(){
      Action action=openStatus;
      if(action!=null){Dismiss();action();return;}
      OpenEditor();
    }
    public void ActivateRecovery(){
      Action action=recoverStatus;
      if(action!=null){Dismiss();action();}
    }
    void OpenEditor(){
      if(editorImage==null||opening)return;
      opening=true;Bitmap snapshot=editorImage;editorImage=null;Dismiss();
      HotkeyWindow.OpenCaptureEditor(snapshot,delegate(string error){
        try{if(!IsDisposed&&IsHandleCreated)BeginInvoke(new Action(delegate{
          opening=false;
          if(!String.IsNullOrEmpty(error))HotkeyWindow.ShowDeviceFeedback("剪取工具","開啟編輯器未確認",error);
        }));}catch{}
      });
    }
    public void Present(bool ok,bool save,string path,string error,Bitmap image){
      ClearEditor();ClearStatusActions();
      edit.Text="在剪取工具中編輯";folder.Text="開啟資料夾";
      mark.Text="LAYR  /  截圖";
      output=ok&&save?path:null;
      if(ok&&image!=null){try{editorImage=(Bitmap)image.Clone();}catch{}}
      bool canEdit=editorImage!=null;
      Cursor=mark.Cursor=heading.Cursor=detail.Cursor=canEdit?Cursors.Hand:Cursors.Default;
      heading.Text=ok?(save?"截圖已儲存":"已複製到剪貼簿"):"截圖失敗";
      detail.Text=ok?(canEdit?(save?"點通知開啟剪取工具；也可開啟存檔資料夾":"點通知開啟剪取工具，或按 Ctrl + V 貼上"):(save?(path??""):"可使用 Ctrl + V 貼上圖片")):(error??"");
      bool canOpen=ok&&save;folder.Visible=canOpen;edit.Visible=canEdit;
      folder.Location=new Point(canEdit?167:17,86);
      heightAdjust(canOpen||canEdit);
      ShowAtCorner(ok?8000:7500);
    }
    public int BottomOffset {get;set;}
    public void PresentStatus(string category,string title,string message){PresentStatus(category,title,message,null,null);}
    public void PresentStatus(string category,string title,string message,Action open,Action recover){
      ClearEditor();ClearStatusActions();openStatus=open;recoverStatus=recover;
      mark.Text="LAYR  /  "+category;output=null;heading.Text=title;detail.Text=message;
      Cursor=mark.Cursor=heading.Cursor=detail.Cursor=open!=null?Cursors.Hand:Cursors.Default;
      edit.Text="開啟 LAYR";edit.Visible=open!=null;folder.Text="恢復內建鍵盤";folder.Visible=recover!=null;
      edit.Location=new Point(17,86);folder.Location=new Point(167,86);
      ClientSize=new Size(360,open!=null||recover!=null?116:98);ShowAtCorner(recover!=null?12000:8000);
    }
    void ShowAtCorner(int duration){
      Rectangle area=Screen.FromPoint(System.Windows.Forms.Cursor.Position).WorkingArea;
      Location=new Point(Math.Max(area.Left,area.Right-Width-12),Math.Max(area.Top,area.Bottom-Height-12-BottomOffset));
      if(!Visible)Show();
      timer.Stop();timer.Interval=duration;timer.Start();
    }
    void heightAdjust(bool saved){ClientSize=new Size(360,saved?116:92);}
    protected override void Dispose(bool disposing){if(disposing){ClearEditor();timer.Dispose();}base.Dispose(disposing);}
  }
  // Native Windows toast with a bounded in-process activation lifetime. If WinRT is
  // unavailable, use the existing system tray balloon, never a simulated toast form.
  public static class SystemNotice {
    public const string AppId="LAYR.KeyboardManager";
    static Control owner;
    static NotifyIcon tray;
    static readonly List<Entry> entries=new List<Entry>();
    static Entry balloon;
    static readonly object gate=new object();
    public static string LastMode {get;private set;}
    public static void Configure(Control ui,NotifyIcon icon){owner=ui;tray=icon;}
    static string Escape(string s){return System.Security.SecurityElement.Escape(s??"");}
    public static string BuildXml(string title,string detail,string secondaryLabel){
      return "<toast launch=\"primary\"><visual><binding template=\"ToastGeneric\"><text>"+Escape(title)+"</text><text>"+Escape(detail)+"</text></binding></visual>"+
        (String.IsNullOrEmpty(secondaryLabel)?"":"<actions><action content=\""+Escape(secondaryLabel)+"\" arguments=\"secondary\" activationType=\"foreground\"/></actions>")+"</toast>";
    }
    public static bool SecondarySelected(string args){return String.Equals(args,"secondary",StringComparison.Ordinal);}
    static Type WinRt(string full,string ns){return Type.GetType(full+", "+ns+", ContentType=WindowsRuntime",true);}
    sealed class Entry {
      internal object Toast; internal Action Primary,Secondary,Cleanup; internal DateTime Expires;
      internal string Title,Detail;internal bool Warning,TrayShown;
      internal System.Reflection.EventInfo Event,FailedEvent;
      internal Delegate Handler,FailedHandler;internal object Token,FailedToken;
      int completed;
      internal bool Done{get{return System.Threading.Interlocked.CompareExchange(ref completed,0,0)!=0;}}
      internal void Attach(object toast,Type type){
        Toast=toast;
        Event=type.GetEvent("Activated");
        if(Event==null)throw new InvalidOperationException("Toast activation unavailable.");
        Handler=Delegate.CreateDelegate(Event.EventHandlerType,this,GetType().GetMethod("OnActivated"));
        Token=Event.GetAddMethod().Invoke(toast,new object[]{Handler});
        try{
          FailedEvent=type.GetEvent("Failed");
          if(FailedEvent!=null){
            FailedHandler=Delegate.CreateDelegate(FailedEvent.EventHandlerType,this,GetType().GetMethod("OnFailed"));
            FailedToken=FailedEvent.GetAddMethod().Invoke(toast,new object[]{FailedHandler});
          }
        }catch{} // immediate failure is still handled by Show exceptions
      }
      internal void Detach(){
        if(Toast==null)return;
        try{if(Event!=null&&Handler!=null)Event.GetRemoveMethod().Invoke(Toast,new[]{Token??(object)Handler});}catch{}
        try{if(FailedEvent!=null&&FailedHandler!=null)FailedEvent.GetRemoveMethod().Invoke(Toast,new[]{FailedToken??(object)FailedHandler});}catch{}
        Toast=null;
      }
      public void OnActivated(object sender,object args){
        string invoked="";
        try{
          Type t=WinRt("Windows.UI.Notifications.ToastActivatedEventArgs","Windows.UI.Notifications");
          invoked=(string)t.GetProperty("Arguments").GetValue(args,null);
        }catch{}
        Finish(SecondarySelected(invoked)?Secondary:Primary);
      }
      // Don't draw a second faux notification if Windows rejects delivery asynchronously.
      public void OnFailed(object sender,object args){
        try{if(owner!=null&&!owner.IsDisposed&&owner.IsHandleCreated){owner.BeginInvoke(new Action(delegate{if(!Done){Detach();if(!ShowTray(this))Finish(null);}}));return;}}catch{}
        Finish(null);
      }
      internal void Finish(Action action){
        if(System.Threading.Interlocked.Exchange(ref completed,1)!=0)return;
        Action work=delegate{
          try{if(action!=null&&DateTime.UtcNow<=Expires)action();}catch{}
          finally{Detach();if(Cleanup!=null)try{Cleanup();}catch{}Primary=Secondary=Cleanup=null;}
        };
        try{if(owner!=null&&!owner.IsDisposed&&owner.IsHandleCreated){owner.BeginInvoke(work);return;}}catch{}
        // If the UI is gone, only free resources; never invoke PowerShell from a WinRT thread.
        Detach();if(Cleanup!=null)try{Cleanup();}catch{}Primary=Secondary=Cleanup=null;
      }
    }
    // Verify XML, WinRT projection and activation subscription without showing a notification.
    public static string CheckBinding(){
      var entry=new Entry();
      try{
        Type xmlType=WinRt("Windows.Data.Xml.Dom.XmlDocument","Windows.Data.Xml.Dom");
        object xml=Activator.CreateInstance(xmlType);
        xmlType.GetMethod("LoadXml",new[]{typeof(string)}).Invoke(xml,new object[]{BuildXml("LAYR","test",null)});
        Type toastType=WinRt("Windows.UI.Notifications.ToastNotification","Windows.UI.Notifications");
        object toast=Activator.CreateInstance(toastType,new[]{xml});entry.Attach(toast,toastType);
        return "";
      }catch(Exception e){return e.GetBaseException().Message;}finally{entry.Detach();}
    }
    public static void Sweep(){Prune();}
    static void Prune(){
      lock(gate){
        for(int i=entries.Count-1;i>=0;i--)if(entries[i].Done||entries[i].Expires<DateTime.UtcNow){entries[i].Finish(null);entries.RemoveAt(i);}
        while(entries.Count>12){entries[0].Finish(null);entries.RemoveAt(0);}
        int snapshots=0;
        for(int i=entries.Count-1;i>=0;i--)if(entries[i].Cleanup!=null&&!entries[i].Done){
          if(++snapshots>3){entries[i].Finish(null);entries.RemoveAt(i);}
        }
      }
    }
    static bool ShowTray(Entry entry){
      if(entry.Done||tray==null)return false;
      if(entry.TrayShown)return true;
      try{
        if(balloon!=null&&balloon!=entry)balloon.Finish(null);
        balloon=entry;lock(gate)if(!entries.Contains(entry))entries.Add(entry);Prune();
        tray.ShowBalloonTip(5000,entry.Title,entry.Detail,entry.Warning?ToolTipIcon.Warning:ToolTipIcon.Info);
        entry.TrayShown=true;LastMode="Windows tray notification";return true;
      }catch{return false;}
    }
    public static bool Show(string title,string detail,Action open,Action secondary,string label,Action cleanup,bool warning){
      Prune();
      var entry=new Entry{Primary=open,Secondary=secondary,Cleanup=cleanup,Expires=DateTime.UtcNow.AddMinutes(10),Title=title,Detail=detail,Warning=warning};
      try{
        Type manager=WinRt("Windows.UI.Notifications.ToastNotificationManager","Windows.UI.Notifications");
        Type notifierType=WinRt("Windows.UI.Notifications.ToastNotifier","Windows.UI.Notifications");
        object notifier=manager.GetMethod("CreateToastNotifier",new[]{typeof(string)}).Invoke(null,new object[]{AppId});
        // Respect system notification settings including disabled-by-policy.
        object setting=notifierType.GetProperty("Setting").GetValue(notifier,null);
        int state=Convert.ToInt32(setting);
        if(state>=1&&state<=3){LastMode="Windows notifications disabled";entry.Finish(null);return true;}
        if(state!=0)throw new InvalidOperationException("Windows toast registration unavailable.");
        Type xmlType=WinRt("Windows.Data.Xml.Dom.XmlDocument","Windows.Data.Xml.Dom");
        object xml=Activator.CreateInstance(xmlType);
        xmlType.GetMethod("LoadXml",new[]{typeof(string)}).Invoke(xml,new object[]{BuildXml(title,detail,label)});
        Type toastType=WinRt("Windows.UI.Notifications.ToastNotification","Windows.UI.Notifications");
        object toast=Activator.CreateInstance(toastType,new[]{xml});
        entry.Attach(toast,toastType);
        try{toastType.GetProperty("ExpirationTime").SetValue(toast,new DateTimeOffset(entry.Expires),null);}catch{}
        lock(gate)entries.Add(entry);Prune();
        notifierType.GetMethod("Show",new[]{toastType}).Invoke(notifier,new[]{toast});
        LastMode="Windows toast";return true;
      }catch{
        entry.Detach();
        // WinForms NotifyIcon invokes the Windows shell; Windows still decides whether to show it.
        if(ShowTray(entry))return true;
        LastMode="Unavailable";entry.Finish(null);return false;
      }
    }
    public static bool BalloonClicked(){
      Entry entry=balloon;balloon=null;
      if(entry==null||entry.Done)return false;
      entry.Finish(entry.Primary);return true;
    }
    public static void Shutdown(){
      lock(gate){foreach(Entry entry in entries)entry.Finish(null);entries.Clear();balloon=null;}
      owner=null;tray=null;
    }
  }
  // Optical material parameters are bounded and immutable. The native Acrylic
  // mode is the default; screen sampling requires an explicit local choice.
  public sealed class GlassOptions {
    public readonly bool Optical;
    public readonly int Refraction,Dispersion,Blur,Band,BorderWidth,BorderOpacity,Shape,TrackHeight,PanelHeight,CornerRadius,SliderStyle,IconStyle,HideTenths;
    public GlassOptions(bool optical,int refraction,int dispersion,int blur,int band,int borderWidth,int borderOpacity,int shape):this(optical,refraction,dispersion,blur,band,borderWidth,borderOpacity,shape,10){}
    public GlassOptions(bool optical,int refraction,int dispersion,int blur,int band,int borderWidth,int borderOpacity,int shape,int trackHeight):this(optical,refraction,dispersion,blur,band,borderWidth,borderOpacity,shape,trackHeight,74){}
    public GlassOptions(bool optical,int refraction,int dispersion,int blur,int band,int borderWidth,int borderOpacity,int shape,int trackHeight,int panelHeight):this(optical,refraction,dispersion,blur,band,borderWidth,borderOpacity,shape,trackHeight,panelHeight,30,0,0,12){}
    public GlassOptions(bool optical,int refraction,int dispersion,int blur,int band,int borderWidth,int borderOpacity,int shape,int trackHeight,int panelHeight,int cornerRadius,int sliderStyle,int iconStyle,int hideSeconds){
      Optical=optical;Refraction=Clamp(refraction,0,40);Dispersion=Clamp(dispersion,0,12);
      Blur=Clamp(blur,0,8);Band=Clamp(band,4,36);BorderWidth=Clamp(borderWidth,0,30);
      BorderOpacity=Clamp(borderOpacity,0,100);Shape=Clamp(shape,100,350);TrackHeight=Clamp(trackHeight,1,18);PanelHeight=Clamp(panelHeight,34,100);CornerRadius=Clamp(cornerRadius,0,50);SliderStyle=Clamp(sliderStyle,0,2);IconStyle=Clamp(iconStyle,0,2);HideTenths=Clamp(hideSeconds,3,100);
    }
    static int Clamp(int v,int lo,int hi){return Math.Max(lo,Math.Min(hi,v));}
    public static GlassOptions Default{get{return new GlassOptions(false,34,2,0,18,9,78,180);}}
    public bool Same(GlassOptions o){return o!=null&&Optical==o.Optical&&Refraction==o.Refraction&&Dispersion==o.Dispersion&&Blur==o.Blur&&Band==o.Band&&BorderWidth==o.BorderWidth&&BorderOpacity==o.BorderOpacity&&Shape==o.Shape&&TrackHeight==o.TrackHeight&&PanelHeight==o.PanelHeight&&CornerRadius==o.CornerRadius&&SliderStyle==o.SliderStyle&&IconStyle==o.IconStyle&&HideTenths==o.HideTenths;}
    public GlassOptions WithAppearance(int panel,int track,int corner,int slider,int icon,int seconds){return new GlassOptions(Optical,Refraction,Dispersion,Blur,Band,BorderWidth,BorderOpacity,Shape,track,panel,corner,slider,icon,seconds);}
    public GlassOptions WithTrackHeight(int height){return WithAppearance(PanelHeight,height,CornerRadius,SliderStyle,IconStyle,HideTenths);}
    public GlassOptions WithPanelHeight(int height){return WithAppearance(height,TrackHeight,CornerRadius,SliderStyle,IconStyle,HideTenths);}
  }
  public static class GlassPixelGeometry {
    [StructLayout(LayoutKind.Sequential)] struct NativeRect {public int Left,Top,Right,Bottom;}
    [StructLayout(LayoutKind.Sequential)] struct MonitorInfo {public int Size;public NativeRect Monitor,Work;public uint Flags;}
    [DllImport("user32.dll",SetLastError=true)] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll",SetLastError=true)] static extern bool GetWindowRect(IntPtr hwnd,out NativeRect rect);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr hwnd,uint flags);
    [DllImport("user32.dll",EntryPoint="GetMonitorInfoW",SetLastError=true)] static extern bool GetMonitorInfo(IntPtr monitor,ref MonitorInfo info);
    internal static IntPtr EnterPhysical(){
      IntPtr previous=SetThreadDpiAwarenessContext(new IntPtr(-4));
      if(previous==IntPtr.Zero)previous=SetThreadDpiAwarenessContext(new IntPtr(-3));
      return previous;
    }
    internal static void Restore(IntPtr previous){if(previous!=IntPtr.Zero)SetThreadDpiAwarenessContext(previous);}
    static Rectangle Rect(NativeRect r){return Rectangle.FromLTRB(r.Left,r.Top,r.Right,r.Bottom);}
    // GetWindowRect depends on the calling thread's DPI awareness. Query it
    // and the monitor work area in the identical physical-pixel space used by
    // the capture worker; never multiply global coordinates by a scale factor.
    public static bool TryGet(IntPtr hwnd,out Rectangle region,out Rectangle work){
      region=work=Rectangle.Empty;IntPtr previous=IntPtr.Zero;
      if(hwnd==IntPtr.Zero)return false;
      try{
        previous=EnterPhysical();if(previous==IntPtr.Zero)return false;
        NativeRect bounds;if(!GetWindowRect(hwnd,out bounds))return false;
        IntPtr monitor=MonitorFromWindow(hwnd,2);if(monitor==IntPtr.Zero)return false;
        var info=new MonitorInfo{Size=Marshal.SizeOf(typeof(MonitorInfo))};
        if(!GetMonitorInfo(monitor,ref info))return false;
        region=Rect(bounds);work=Rect(info.Work);
        return region.Width>0&&region.Height>0&&work.Width>0&&work.Height>0;
      }catch{return false;}finally{if(previous!=IntPtr.Zero)try{Restore(previous);}catch{}}
    }
    public static bool SameCapture(Rectangle original,Rectangle current,Rectangle work){
      return original.Equals(current)&&current.Width>=32&&current.Height>=24&&current.Width<=840&&current.Height<=240&&work.Contains(current);
    }
    [DllImport("user32.dll")] static extern bool GetCursorPos(out PhysicalPoint point);
    [StructLayout(LayoutKind.Sequential)] struct PhysicalPoint {public int X,Y;}
    [DllImport("user32.dll")] static extern IntPtr MonitorFromPoint(PhysicalPoint point,uint flags);
    public static Rectangle CursorWorkArea(){
      IntPtr previous=IntPtr.Zero;
      try{
        previous=EnterPhysical();if(previous==IntPtr.Zero)return Rectangle.Empty;
        PhysicalPoint point;if(!GetCursorPos(out point))return Rectangle.Empty;
        IntPtr monitor=MonitorFromPoint(point,2);var info=new MonitorInfo{Size=Marshal.SizeOf(typeof(MonitorInfo))};
        return monitor!=IntPtr.Zero&&GetMonitorInfo(monitor,ref info)?Rect(info.Work):Rectangle.Empty;
      }catch{return Rectangle.Empty;}finally{if(previous!=IntPtr.Zero)Restore(previous);}
    }
    [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr hwnd);
    [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr hwnd,IntPtr dc);
    [DllImport("gdi32.dll")] static extern uint GetPixel(IntPtr dc,int x,int y);
    // Read just nine colors in the future icon area, once before showing.
    // No screenshot/image allocation, persistence, uploads or polling.
    internal static Color? SampleIconBackdrop(IntPtr hwnd,RectangleF icon){
      Rectangle region,work;
      if(!TryGet(hwnd,out region,out work)||!work.Contains(region))return null;
      IntPtr previous=IntPtr.Zero,dc=IntPtr.Zero;
      try{
        previous=EnterPhysical();if(previous==IntPtr.Zero)return null;
        dc=GetDC(IntPtr.Zero);if(dc==IntPtr.Zero)return null;
        int red=0,green=0,blue=0,count=0;
        for(int y=0;y<3;y++)for(int x=0;x<3;x++){
          int px=region.Left+(int)((icon.Left+icon.Width*(x+0.5F)/3F)*region.Width);
          int py=region.Top+(int)((icon.Top+icon.Height*(y+0.5F)/3F)*region.Height);
          if(!region.Contains(px,py))continue;
          uint c=GetPixel(dc,px,py);if(c==0xffffffff)continue;
          red+=(int)(c&255);green+=(int)((c>>8)&255);blue+=(int)((c>>16)&255);count++;
        }
        return count<5?(Color?)null:Color.FromArgb(red/count,green/count,blue/count);
      }catch{return null;}
      finally{if(dc!=IntPtr.Zero)ReleaseDC(IntPtr.Zero,dc);if(previous!=IntPtr.Zero)Restore(previous);}
    }
    public static Size CapsulePixels(uint dpi){return CapsulePixels(dpi,74);}
    public static Size CapsulePixels(uint dpi,int height){
      double scale=Math.Max(96,Math.Min(480,(double)dpi))/96.0;
      return new Size((int)Math.Round(360*scale),(int)Math.Round(Math.Max(34,Math.Min(100,height))*scale));
    }
    public static Point OverlayLocation(Rectangle area,Size size){
      // Extra clearance over modern floating taskbars/docks.
      int gap=Math.Min(80,Math.Max(0,area.Height-size.Height));
      return new Point(Math.Max(area.Left,area.Left+(area.Width-size.Width)/2),Math.Max(area.Top,area.Bottom-size.Height-gap));
    }
  }
  // User-supplied sun artwork, embedded as original alpha masks so the
  // installer never depends on external image paths. Pre-scaled to 128px.
  public static class BrightnessGlyph {
    static readonly Lazy<Bitmap> outline=new Lazy<Bitmap>(delegate{return Decode("iVBORw0KGgoAAAANSUhEUgAAAIAAAACACAYAAADDPmHLAAABCGlDQ1BJQ0MgUHJvZmlsZQAAeJxjYGA8wQAELAYMDLl5JUVB7k4KEZFRCuwPGBiBEAwSk4sLGHADoKpv1yBqL+viUYcLcKakFicD6Q9ArFIEtBxopAiQLZIOYWuA2EkQtg2IXV5SUAJkB4DYRSFBzkB2CpCtkY7ETkJiJxcUgdT3ANk2uTmlyQh3M/Ck5oUGA2kOIJZhKGYIYnBncAL5H6IkfxEDg8VXBgbmCQixpJkMDNtbGRgkbiHEVBYwMPC3MDBsO48QQ4RJQWJRIliIBYiZ0tIYGD4tZ2DgjWRgEL7AwMAVDQsIHG5TALvNnSEfCNMZchhSgSKeDHkMyQx6QJYRgwGDIYMZAKbWPz9HbOBQAAAM8UlEQVR42u2dX4gV9xXHP3N3JbpqYu029aUaqoJWja2mkCYNfQk2fYoLaSAtZX3xQWheDM2DfS7kQfKSQmhwSwIhFMRF30JIH8I2VAwJEdumIVm7ltaIFSVZtda9f/ow53DPjjN3fjN37s7cO78fDLt77+y95/c9398553d+v98ZqGebBuaAW3LNyWu+jWgLgAYwDpwAOgnXCbmnIf/j24i0Mfl5TBS9BLSM4lvyWkfusf/j2wiMfoCNwDVRditm9Ovr1+Re6mAFGjUggPbxEeDrxh3E3RfIPY/UBZ9GjSzApBntSU3fn/QWYLTJ0O89ngC+eQL45gngmyeAb54AvnkC+OYJ4JsnQI3n0wNuwbAQIKC7mtYxf3sy5McyECwbg8ByvGAytYGmea1j/tb3V7pp6ve/DqMpiNzbKdEyR7FsG/wKw3K8QLa2gVWEGysOAJuAq8C7wOvAnZJIoEq8QLjkO5ZAhI4h7IUSCaAYrQYOAU8CDwJXgHeAN6QfQYkEjXUjW4CzxG+0+BDYIfeNlSjjSZHnfwKyyteW1zpyT1kBsmKzQzCLw/KsYF2JID6QawI4R3ezRZNwbb1Jd6PFArBzAK7HlQAB8C3g84jiLRE+l3uCEsBVTHYKVr2wPCeYB2XHV8rYwyLY3QTWquCXSiRBYCzVSXFJKt8deW1LSTMYq/xLEcyil2J8uESLeo9pnWX5tqq4q1kBEthRvQ2YkmtbibmROOU3e+Co29lmy3YDdpTMOQheJRIECf2puvLt+3NVyLkoYKfFly6lCF8VEqjsY3KVMYryKF8tQFswLz0QVP9zJMVvuZCgTrtwx3Iq32J8pAq4aRS6DjhfAAnqtEm1H+WfF8xLnwXYDm0305esHVoANteABNq3zZGpXpYBsyBYVwqrIlh9ZkCdClh+MmiV/FTfr7GAfa8xoNGlfTszitYyb1DTpnsoY1dBnQtMgFeEvx4rgAzap12mv+2yg+Yio++mfN4nwFPA22LqWimKsKtd+4C/km/NQEe5JZUCPwl8G9gqyZ77gbXAerlnkfCQ6FcC9Dxwke5JougUUhWXlQBt6aP+nkYqxe6fgukngnGzigTohwQYEpBT8S2jrE3AE8AP5OdOuqlTl9YBbks/5oA/y88rEcuQlwgu/zNw5VfJHSiQ+zO4gCBCqjWS1XsTuJHwPZqtvCs/7XWXew+N2uuGfPaUfJclQuCoeKSPnRTzX5VcSeEkiFsr0FW493A/lm0VvxE4CnyaoGz1tS7+NrpI1EogxafynRsTZEqzVu9F+h6X6x9q5ceRYJ57T+Lq31cdA0Cbrl0N/MqQSz+3mVHZWUjRjMh9SWRYHYkRXALBqz3wmB8F5UdHxkMy/bkbMXV/BPY6KN+OsJ8AH0U+pzUApXd6uBLr0j4SmVysgfZxr/S9GRn9ZwSrkcqOWsXuBn5BuNtlf8I9ScrfAMxEFN9eQcUnWQX9e0ZkdCWBxgSHBJPdjngMLQkCB0CSlP994OMEk1n2ZeX5WGTNQoIkNzey6dBx3GrxKIA/A25mzDC6BHnRq9/PVdluisxpJAhi8PAtAtzzMQBnVXbLTPfaKfcuRWYPeUnQEdlHypevtPKP9WHye+1PWJJEz6Jct1PuzUoEK2+li04FFVV+C/gl8Ir8nqVsmyrfAr4A/En882fy95diqiFcWn1Aou/twHeBH5ponD7leB74rembbykj/7kcUX40Iv+3EOhHkcyda1sj//uKfFanT5me8+7Abaq4T0xylsDMuoeLkqWbTAg+7TKwXSq2y8LRYGxSPvNiwne6BJy3pW8jOcUrwhU1CFfpLmQM+Jrm5/GI4vtZyo1bUp6U72jmlPGC9NFXIk0w/TM5gf0L8HgkBR0UTFCbkn1cvjOPrDPeFcQr/0BGH6uAniIs7gjFbNxwsQrId54i28YXve+AJ8Fy0z9hTH8rg/J/ZxQ+VgJpA5HBlQQt4womvCvoAvliBhD1ntdMQFVGUGW/97Uc8r9Ydyug7P8acNlk7FzAmzVRe6PkPqgMs44k0AzjZen7yOf+00b/0QzAdYC/E664VQU4JfIGka2TgchH62oF1O9NyNw6bfTr+3eARysImsryqMiYto6g718UDKhbLKBTqoMZR8zxCo8Ylel4Rot2MIJJrbJ+b5F+qFRHyyUxs2UFfa5B4QaRNc2q6SLTW3XLDqqp+ybd3bsuO2RfGAJ/qbK9gPtO6BuCRW3cgJq6ZxzMv4J0mXAHbtUjZg0IN4rMaeTWvj9TlhsoA0w9FPGY/Ox1AkjfOwVcp7xSc66tLTJeF5ld+/dYBJtSzbOuiLleWebigSHeB44WoE14uicYkumSpqOfIH1FU/v+gcEwyDB48+gqSPNf/ZCn4UiABwl34vQykQrOP4D7hshHqoz3iey9SK59XxRMXPpYRPp4zPrjwAi5kXCb8jcydPY24crYZ3TP97V73N8hPKg54WhO3yc8QVN1829dXENkfp9wV1E7ZXBMCCZX6V0A0mKwDdgj/+vqOv5DWH/wuiWbbor4NfAF+XbDupZZ0yDn5w7mfykS/a8aokB3VWQ2kDbN7QgmvQLBXmXuslxfiK4DS4AZ4s/ru1xZCi0qMLrZ867DDODpIZj+JZnYpx1mAorBsR5E71XoMq+uZpQA08Q/TjXrDlyXUqvK7pdSCNA2Mj08hIkSlfVhM/rbKQR4qYcFSCt1m3XHsso03aBb4aufDFsgzG0L67cm+D31VWsdA54lwt27lZgi5Zjqfil9cAka1yb0U/3+VsFWi3IHfZBTaxQcaUggUUSCJTAmbG+CgrVz6x0/s0V36/Ywtpu4bwNfn0AAxXCvcQ9FlKsJgD1+d2rNW4PuVqx+p1gdY7bPp7B5MUMwtW6I8V2XIXhdTLGa54076dcdavxwoQG8SrfwUbsP5S8Joc4QFjiIm7dr5245dmQV4YmdYUkCRfv5gMP0tRPBJEjIh8wLtg0TxOVVvhaoetVPA/000CeC6pwIGjdm6DdiEvpJBZOSstXX541p66SY9++ZGcGwtFZE9l7mX/Gaj2CUdO8l4KcUmAqmIBPrF4OWyzgUi0Fxwvvl4P7BHZrl4LhMnVbAcr1aGWYPHboVNudSTB4mWn12CDOBz5rZFSkucY5uLQHXfrZz6qp0HP2WsAptCSvTR/pNoTXdFGpdj98WXsNt4dbUHcQfDDlYJ/MfdQP+aFhNj4ZZ0Pzh0JoeEffHw2t+PNwy3xeIqGnzJWJ8tTBfJMo3Xyau9s0XivTNl4r1zReLLi0jVzUS+HLx3hIA/oERngT4R8aMZLDnHxq1fPZTi4dG+cfGufV5RdcGxlZQ+br/bTfwY5kSjdE9i5D0VG3dR/gv4A+Eu2f3CVAtM5Uro9lALwB+LyP/YkrAZ/HYL3jskdeupuAxtL78IfyjY20fa/HoWP/w6Hjl1+Lh0f7x8ckEHvnHx8cp32WH7P4MqdLoQZE1wBTwJt3dxknlUe6a6d5S5LUkV3JDPnsqkll0XWtoGJ/vuhN6KEmQVfl2l8x0js7GnRjaRHh+7mXCUzc3c1iAm/K/L8tnbYqxQkEOXKbJtvtpoCQYH8DnNUXgt4HN0lFX85inPkHHzAY0cr5CeIL2pLw2SViHbyvh6dr7CWvyaFmWRcLz+V8J4PMSyV+LyNQwcuZN6eppp7QIX2cRmwXLp4BPDMYjMfKjZ9x3ZXABLlahiCi6nyXlpACwlSHTOBTuoJFT+fbs/JmClB9HBptxW8W9y8JjkfcaA8ovaN/OkF43II0EjaopfzvhKlse5S+IqatUxwaI1WaDVVYSLAjWlcBKR8k6wiJGI8PqilvL84J5mVnQZXPfIwUov04rZmMFkOBIFXBTNp8m/ZBn1YKahgnwyrA8eYNmXdI+XbbVtKZnzrEDVVB+UraxjBM6eUig788l6KIUCzDL8iLEVVa+tm2S1ZuS3ylpRGUlgWYrZ6sQN6n/OUzvun9LFVB+rzJrrmXuVpIESYNJMT5chRhAo9AJ4JwRXFfNmpGpXtlmP67QYpZClytFgoUULM8J5qXPAqwJ2gKcTWDth8COEhmbVm/f9XkHK2VRdwhmcVieNZaqUZRZLOJzOpJJmyY8+7aJcM37XeB1MbNlPPdHv3Mb8De6ad24osy6rvAdsQZlyrsaOAQ8SbgL6grwDvCGWAKX9YTSAqw87w96VE2Rvgyr702V7F9XDMsilaKrXHZ3q/4dUN4Tv3SkrzEjPal1IveW5V/bEexUV4VjWXQwplMY6xYquXQ5BC2KZXsQg6gx4A74VnEs/SnVmjdPAE8A3zwBfPME8M0TwDdPAN88Afx8ulb5i/EaKf0a6aldXSS6VkcyjGpTpW8UxSYVl9DXr9E99Olr+Y1Iixadih4CtdvZfFGnEbUCupp2guTl4BO41S7ybcjbNOGu2ltyzdE9mVyr9n9Cq6dQR5eqxgAAAABJRU5ErkJggg==");});
    static readonly Lazy<Bitmap> solid=new Lazy<Bitmap>(delegate{return Decode("iVBORw0KGgoAAAANSUhEUgAAAIAAAACACAYAAADDPmHLAAABCGlDQ1BJQ0MgUHJvZmlsZQAAeJxjYGA8wQAELAYMDLl5JUVB7k4KEZFRCuwPGBiBEAwSk4sLGHADoKpv1yBqL+viUYcLcKakFicD6Q9ArFIEtBxopAiQLZIOYWuA2EkQtg2IXV5SUAJkB4DYRSFBzkB2CpCtkY7ETkJiJxcUgdT3ANk2uTmlyQh3M/Ck5oUGA2kOIJZhKGYIYnBncAL5H6IkfxEDg8VXBgbmCQixpJkMDNtbGRgkbiHEVBYwMPC3MDBsO48QQ4RJQWJRIliIBYiZ0tIYGD4tZ2DgjWRgEL7AwMAVDQsIHG5TALvNnSEfCNMZchhSgSKeDHkMyQx6QJYRgwGDIYMZAKbWPz9HbOBQAAANMElEQVR42u2dXawUVx3Af7N7uYXrJQKKpQTaUgsi0YcaTRMSS5UX9c3c1qYPlNaktjUxgUiThjdfNBESE21a4KHYt6a09VHbpMZobC0gkGAEoQqFGAuNXKSUj8t++DD/P3P2sDM7Mzs7MztzTnKy9+587Pl/nP/3OQfq0xryOQ08BxwEPpF+UL6btu51rSLNk891wCGgG9IPyT3mM65VYOZ7wDLglBD6BtAxCN+R77pyzzJ5xkmCCon+54XAcxESQK8971RBtUT/IuA80JYexgB6/bw841RBRWb//Za4D2MA89r9dZACjZpIgMXy2R0woz25x3zGcwxQHUYY9TOOAVxzDOCaYwDXHAO45hjANccArpW8TeTkdnUdqsuJx4kRDLiBH041W5Mg0uZaPMnsheCxkyUjTGQ86I4MugF8Rt4/C1wzAGgXgNA5g0GjooHmtbmCiG/iaD5+RLIF/Nf4vlG2yaRIWwD8GDgAXAIu46dXdxHk2ZsF2DirCTJ9cXIBc/JM3naS4mYdsAc4LTi8JDjdJjiGEkUqFUF3A/sjkHsB+N6IbY8w5mwKAjsym8LG2JJ7DsgzXgHEf1SkZtgY9wuuS2HEe9IX4pdV6expCyK1m7Nvc85MoIidISgG6ZcSbhMUhczkLK0UF0/QW5tg4rBt4PGg4NwrWhIogp5lcLGFyRR5M4HOlB19CG4zxI6cZ5dN/EE1C4rjbQWo1FAmOCKDjhKvXYuj82YCnSnPAGf6jO2MXMtTv9rE7wywUVRNtfHrFwslviJpqRgq3RiDLwsTLBYxv136DPnn/9MQ38Txx8BnizQI9UeXA1cSMEDRTNBMea0MxDdxfEVwXzgDzAc+MAyVbgomeLwASdAE5knP0+JvDkF805Y6DdxWtEuowOwxLOxuQiZQgB4ri1GTA742W8RMgjPF8e4y4Est5bWik7oJpYBp9c4BG8ri344QVw8arnIaXKn+X1sWXOkAHrFmdBLA1Hs4DExSzXo8T2A7bMGcRlo+XLaJomLocUu3JwWwa0iBKqkChWVDQmM5ymguHX4mhmQCXa61dcQGoTegjxI3W+ldhla4x5Qlklvyvl/L/y/JZzcmYjXFmWWyQ4mqorLN4FSqZ8wuk4Gz8JgWWLDGxYl6DS8LjltlFndpJYESZ9OQIk4J2IwY3wL8peCfkz4t301EiPBhXEUdy6YEhnIusZJRiryWMIEpCRoRnN4FrgJfBM7Su0onrjFqF1FMAmuA9fjp3c8D9wBLgE8ZfvR1/H0CLgD/Av4JnATeAU7QWxuQprhFYVkJHBNmi1I5HePa90Wqln7mx5EErRBOvy5//zyFdetZs30S+DZ+DcIxohNUg/qcvGOXvHPSYgQvIYNCkJC6HiIZWwUGyEbGBJsNw0eNoBsWQ/wWmDJmclLC3wX8RAjWD6n6e3aq2k65tvqMTfsx+Y27UjCC2iJTwO/on5XsGAbx5nEnvq3/vgG81wep/5NZMT+BWjIlxCrgFyK+7Q0f0sQk+vne9oYSF+Q3V4WMaZDKnS/S7mKf33xPcJWLq5dXwEVr2BriC98nSPg38Af8XAIx9b7WzDWBH+Fn85YankhjhAESlRQ6Kz8Cfgr8yhhTOwbOFcaVEhlcKfbPIeBPBq4qVUTbjGHAxRGhAF8F3u0TQ+jm1G1f/l0ZUxpYkuJq7MOhTZlB8+QzruhUpD5FkHdo5Uz4foygtsLHMjYSBJU8Cxd51yGORWsYny9wa/6gDN0cywvWmF3LwEaZAvaVZNbHkQb7ZMy4GT18GHcKeJN09QZFdB3jmzJ2zzFBOuI3RCfuGyPi20ywT2BoOCZIF9l7cQyJbzPBiykjh7VtSvwnC3LxRuEqPll19y5ri/8+/FLz1pgS3zYMLwtMzjOIofcnCZaZtceY+Haa+6DA5uyBAaJ/Swn9/KziBFucKogOBd+Jn2jpVGT227X8FwTG0uxE3iiR+NcZspggGVIlBu8IbFuJXyZXK8NvBf66+DQVxeNiEHYExhVlmYCNksx+dfsW0VsOVTUjtyMw/sCFiXsRMIlfe1cVy3+QR3CCoLys1kyg1vC3SLdgYlxVQVdgLtwjKIuh9V35bNeA6dsWzIW2iRCxnDSDZXJ4EvHfljE8UCP/WGF8gKDU20uBu8xplIVv2kwIBMCXjEBJnVRAS2BPagcMO0l6IpETlp/aFV91jXzGGdgc/v4678uMjsvNTUHCenoLPetg+Cqs64G/GbiI+6wH3Itfnj4v5uy/gL/YZdai+c1Zvxy/uvVcCkv8Kv4qmocScLQy304G7zBWta6w7oxQxWES8yHB9dUUHsg5ofFy2wZca7hhYevTwrr9zM5+oiYCoDeoXuw/bm7gjRgTxlTNOzOi0QmCDSb4NHCUWzcnTBrhahmAPT1AX3nG9SM18P/D4gFHDBx5A3T+MwbztIagk0qfo0J7tpNd1Y1ue/Ih0duumculz9SYAc4QvRxev1tiqOYs8KS03t7A326km1FMQN9xO7AxRqxhguDE7jpFxBTW6QH6X3G3EX8ZOxnSqQs83BCLP8v0pHLomhgDXkDvitu6tUlDAkQxwGpDcmQVAPSANa48qeatYVj/WS1E1OrXE/J/1HuvUtzBDGVoc4KDsKa4O8mty+GHaWo8nmjg1657GTGAvuMc8HYMBtCCSRKGQse9KayXBwSAFHdv459oToZ08oT2zg2suxsYFQhK010gKN9AUJreEwgyQ8G/FB8+TSj4zwQnbbhQ8OhCwTOC6zSh4A+FxjdDwZ6dGMAvWVojn3EIeQN/V6+TxkC7MRmghV8etbtGySAMWJ/C32g77g5gJm5X4+8sEjcZdFFm/sU+NL/58mEJ4NLB5U8H96xRDAs/5lUQ0hXuPyo6qQ7l0grjceDLFFwQMhFxYx6I0Dz4H4UB2lRgW7QY4n9CYG6R7jDNzGhUlkjgbzISb+PQmhbMtW52WXjVloSFLRErTVl40RJA1cAc8EoKXTiu+v8VgblZswhoJBOuFBel6kvDLgqspVDBZbABOjITzgJ7yS4vUbam8fe9AmuzonCmZkRdHj5LdZeHz1Ky5eFltI634DaIqK1H4LaIcaoAcJtEOVWA2yau1qrAbRTpmODmVrGvjyET6Fhfx20VOxQT6GbRb40RE+gY38JtFp0JE4B/xNtrjM928a/JmHHEz84zaOIf31b2AyN2GTaMs/hDDDzzmJS4R6vofU9TziNjLhNUQ7sjYyLcu6hQcBzDEMp3aNRfgK+lhCUprkaiY/MQ47r759eBr+CviTuLf2zcWWM843Zs3M/wN12IW93T79i4FfhVvoep4LFxgw6OvIh/iOI4Hhx5T8iYBk240hwcOeo26OhYM9af1dGxxxnd0bHHGd3RsaY9U4mjY4s8PPo7+PX2/xgydnBD3rFH3lm5w6Orfnz8bcAX8Hfjule6Hh8/ZRB0DrhCcHz8+9LfEQa4bhE+7fHxdwJ/p+LHx/eb+XH0sKqDTUPqP5UIzYjxTQEL8XcyuV3+noqYac0hXbSmoQrjprlN3I2NOkhLfHNl8nZ5x7yMJFxDxpUk5qD3ZxXDV1i207tCt3AmmMj4XbbYT6Jm9L6rhloYtnX7iGsvxjNZi1qF5VoKnOize+Xz5TKqg+YQM99eM7ehKi5QiCvcTYkbWxKUBj9q2D1iuFJJAVTv4LAYZlU9MGJSYEyTyzBx+3AKb2mkxF9LEJ9PWsene9/NGbO/ikkUhelBgbWdEld6VP3aMuBKxdAe0uXrTa5+rIKiP443kFRaKo53F40vz/C1PyB5LX8nz4BHiKs4T3qeWTgl2BMWHpKuMTgtuIeCVKb+6HIJoiQxbookfjPltVF4X2mYQO+7QrDVizfsQIZpNxJGxUz3Lu8ol0YKlwDfJNjN9ATwe4kE5rFAtSUwq2v3kkHguMRUu6kUeu0IQSKlzGIf4If4oWZ7bGflWp4iNY0k0ITWoTLYSzqAZxm801e7QOLbiRgzC2dnJXfkbF3bTDDIO1AcbyuD0awJjYXAX40B2ilXkzGK0vkzhhXdDmFQtbBnCrYJ7E07O4bI12VmCylJxbHOlFXA/gjOnZVgUd5cqxb/AcJT0nYq9gD51+cpTh4VXIWNcT9wd9niJYqoKRFNB4BL+IWSpyVOsK4A4pvbrc/F8FQ6xuxbXQCSFTfrBGenBYeXBKfbiD5gohSSQP9eCtxBUOpVhL7S39vYh8hRDNAlOPCiqDEjuLtDcNkIwXUmuieLpkUMDdFXH1lAZXngQdI2abigg/bl1XuKOsiiTZCGvgb8x8JjhwyLRbM2xJTIXh+gXEs2mcgDj6OyxLuOhuOBR7d0qebNMYBjANccA7jmGMA1xwCuOQZw7lTdXNlGTQivyZVBxR7mPbN1YoSqNo2kLcI/eHFQrl2vn5dnzHc4CTCmEqCBvw7/VYI8RVjTOPyr8kzDSYBqMLkHLANO0X9LGXPLl1Nyr9vRu4KqYB1+LV2YCjhEULfgtnerqLqbBp7DL6v6RPpB+W66bu7x/wH7L8K0MLMD8gAAAABJRU5ErkJggg==");});
    static Bitmap Decode(string encoded){using(var stream=new MemoryStream(Convert.FromBase64String(encoded)))using(var src=new Bitmap(stream))return new Bitmap(src);}
    public static void Draw(Graphics g,int style,RectangleF rect,Color ink){
      if(style==2)return;
      Bitmap mask=style==1?solid.Value:outline.Value;
      using(var attrs=new ImageAttributes()){
        var matrix=new ColorMatrix(new float[][]{
          new float[]{0,0,0,0,0},new float[]{0,0,0,0,0},new float[]{0,0,0,0,0},
          new float[]{0,0,0,1,0},new float[]{ink.R/255F,ink.G/255F,ink.B/255F,0,1}});
        attrs.SetColorMatrix(matrix);
        g.DrawImage(mask,Rectangle.Round(rect),0,0,mask.Width,mask.Height,GraphicsUnit.Pixel,attrs);
      }
    }
  }
  public static class LiquidGlassMaterial {
    static double Clamp(double v,double lo,double hi){return Math.Max(lo,Math.Min(hi,v));}
    public static string CaptureBlockReason(bool selected,bool transparent,bool highContrast,Rectangle region,Rectangle workArea){
      if(highContrast)return "high-contrast";
      if(!transparent)return "transparency-off";
      if(!selected)return "native-selected";
      if(region.Width<32||region.Height<24||region.Width>840||region.Height>240||!workArea.Contains(region))return "invalid-area";
      return "";
    }
    public static bool CaptureAllowed(bool selected,bool transparent,bool highContrast,Rectangle region,Rectangle workArea){
      return CaptureBlockReason(selected,transparent,highContrast,region,workArea)=="";
    }
    // Foreground contrast is calculated from the already-rendered local texture.
    // No extra screen capture, and no full-body tint to hide the glass.
    static double LinearChannel(byte v){
      double c=v/255.0;return c<=0.04045?c/12.92:Math.Pow((c+0.055)/1.055,2.4);
    }
    public static Color ContrastInkColor(Color c){
      double luminance=0.2126*LinearChannel(c.R)+0.7152*LinearChannel(c.G)+0.0722*LinearChannel(c.B);
      return luminance>=0.179129?Color.Black:Color.White;
    }
    public static Color CompositeInk(Color background,Color tint){
      float a=tint.A/255F;
      return ContrastInkColor(Color.FromArgb((int)(background.R*(1-a)+tint.R*a),(int)(background.G*(1-a)+tint.G*a),(int)(background.B*(1-a)+tint.B*a)));
    }
    public static Color ContrastInk(Bitmap texture,RectangleF normalizedArea){
      if(texture==null||texture.Width<1||texture.Height<1)return Color.White;
      double sum=0;
      for(int y=0;y<3;y++)for(int x=0;x<5;x++){
        int px=(int)Clamp((normalizedArea.X+normalizedArea.Width*(x+0.5)/5)*texture.Width,0,texture.Width-1);
        int py=(int)Clamp((normalizedArea.Y+normalizedArea.Height*(y+0.5)/3)*texture.Height,0,texture.Height-1);
        Color c=texture.GetPixel(px,py);
        sum+=0.2126*LinearChannel(c.R)+0.7152*LinearChannel(c.G)+0.0722*LinearChannel(c.B);
      }
      // Black and white cross at relative luminance sqrt(1.05*0.05)-0.05.
      // Select separately for each glyph, text block and progress region.
      return sum/15.0>=0.179129?Color.Black:Color.White;
    }
    static byte[] Pixels(Bitmap b){
      var rect=new Rectangle(0,0,b.Width,b.Height);
      var data=b.LockBits(rect,ImageLockMode.ReadOnly,PixelFormat.Format32bppArgb);
      try{
        byte[] bytes=new byte[b.Width*b.Height*4];
        for(int y=0;y<b.Height;y++)Marshal.Copy(IntPtr.Add(data.Scan0,y*data.Stride),bytes,y*b.Width*4,b.Width*4);
        return bytes;
      }finally{b.UnlockBits(data);}
    }
    static void Write(Bitmap b,byte[] bytes){
      var data=b.LockBits(new Rectangle(0,0,b.Width,b.Height),ImageLockMode.WriteOnly,PixelFormat.Format32bppArgb);
      try{
        for(int y=0;y<b.Height;y++)Marshal.Copy(bytes,y*b.Width*4,IntPtr.Add(data.Scan0,y*data.Stride),b.Width*4);
      }finally{b.UnlockBits(data);}
    }
    static void BlurPass(byte[] src,byte[] dst,int w,int h,int r,bool horizontal){
      if(r<=0){Buffer.BlockCopy(src,0,dst,0,src.Length);return;}
      int lines=horizontal?h:w,length=horizontal?w:h,denom=2*r+1;
      for(int l=0;l<lines;l++){
        int[] sum=new int[3];
        for(int k=-r;k<=r;k++){
          int p=Math.Max(0,Math.Min(length-1,k));int i=(horizontal?l*w+p:p*w+l)*4;
          for(int c=0;c<3;c++)sum[c]+=src[i+c];
        }
        for(int p=0;p<length;p++){
          int i=(horizontal?l*w+p:p*w+l)*4;
          for(int c=0;c<3;c++)dst[i+c]=(byte)(sum[c]/denom);dst[i+3]=255;
          int lo=Math.Max(0,Math.Min(length-1,p-r)),hi=Math.Max(0,Math.Min(length-1,p+r+1));
          int a=(horizontal?l*w+lo:lo*w+l)*4,b=(horizontal?l*w+hi:hi*w+l)*4;
          for(int c=0;c<3;c++)sum[c]+=src[b+c]-src[a+c];
        }
      }
    }
    static double Sample(byte[] source,int w,int h,double x,double y,int channel){
      x=Clamp(x,0,w-1);y=Clamp(y,0,h-1);
      int x0=(int)x,y0=(int)y,x1=Math.Min(w-1,x0+1),y1=Math.Min(h-1,y0+1);
      double fx=x-x0,fy=y-y0;
      double a=source[(y0*w+x0)*4+channel]*(1-fx)+source[(y0*w+x1)*4+channel]*fx;
      double b=source[(y1*w+x0)*4+channel]*(1-fx)+source[(y1*w+x1)*4+channel]*fx;
      return a*(1-fy)+b*fy;
    }
    // Renders the actual sampled texture using an analytic rounded-capsule
    // distance field; channel-specific sampling yields chromatic dispersion.
    // Source and intermediate buffers are never written to disk.
    public static Bitmap Render(Bitmap input,GlassOptions o,bool light){
      if(input==null||o==null||input.Width<1||input.Height<1||input.Width>840||input.Height>240)throw new ArgumentException("Invalid glass texture");
      int w=input.Width,h=input.Height;byte[] raw=null,temp=null,soft=null,result=null;Bitmap output=null;
      try{
        raw=Pixels(input);temp=new byte[raw.Length];soft=new byte[raw.Length];result=new byte[raw.Length];
        double scale=w/360.0;
        int blur=(int)Math.Round(o.Blur*scale);BlurPass(raw,temp,w,h,blur,true);BlurPass(temp,soft,w,h,blur,false);
        double halfWidth=Math.Max(0.5,w/2.0-1.5*scale),halfHeight=Math.Max(0.5,h/2.0-1.5*scale);
        double radius=Math.Min(o.CornerRadius*scale,Math.Min(halfWidth,halfHeight)),band=Math.Max(1,o.Band*scale),strength=o.Refraction*scale,dispersion=o.Dispersion*scale;
        double shape=o.Shape/100.0;
        for(int y=0;y<h;y++)for(int x=0;x<w;x++){
          double dx=x+0.5-w/2.0,dy=y+0.5-h/2.0;
          double qx=Math.Abs(dx)-(halfWidth-radius),qy=Math.Abs(dy)-(halfHeight-radius);
          double ox=Math.Max(qx,0),oy=Math.Max(qy,0),len=Math.Sqrt(ox*ox+oy*oy);
          double distance=radius-len-Math.Min(Math.Max(qx,qy),0);
          double nx=0,ny=0;
          if(len>0){nx=Math.Sign(dx)*ox/len;ny=Math.Sign(dy)*oy/len;}
          else if(qx>qy)nx=Math.Sign(dx);else ny=Math.Sign(dy);
          double edge=Math.Pow(Clamp(1-distance/band,0,1),shape);
          double sx=x-nx*strength*edge,sy=y-ny*strength*edge;
          int i=(y*w+x)*4;
          // Clear glass: almost no tint, so the color comes from the screen
          // behind the capsule instead of a baked-in dark/light wash.
          // Keep the middle clear; the upper-left light adds a thin
          // directional glint rather than a uniform milky wash.
          double tint=0.025;
          double glint=edge*(4+14*Math.Max(0,(-nx-ny)*0.70710678118));
          for(int c=0;c<3;c++){
            // Bitmap channels are B,G,R. Opposite offsets are applied to blue/red.
            double shift=(c-1)*dispersion*edge;
            double value=Sample(soft,w,h,sx+nx*shift,sy+ny*shift,c);
            double baseColor=light?248:(c==0?35:c==1?29:25);
            result[i+c]=(byte)Clamp(Math.Round(value*(1-tint)+baseColor*tint+glint),0,255);
          }
          result[i+3]=255;
        }
        output=new Bitmap(w,h,PixelFormat.Format32bppArgb);Write(output,result);return output;
      }catch{if(output!=null)output.Dispose();throw;}
      finally{foreach(byte[] b in new[]{raw,temp,soft,result})if(b!=null)Array.Clear(b,0,b.Length);}
    }
    static int worker;
    // One bounded, local snapshot of the overlay's rectangle, and only when
    // the overlay is hidden. No clipboard, file I/O, network, or full-screen capture.
    [DllImport("dwmapi.dll")] static extern int DwmFlush();
    internal static Bitmap Capture(Rectangle region,GlassOptions o,bool light){
      if(System.Threading.Interlocked.Exchange(ref worker,1)!=0)return null;
      IntPtr previous=IntPtr.Zero;
      try{
        // CopyFromScreen consumes physical pixels, even if the UI was
        // virtualized. Require a physical context rather than copying its DPI.
        previous=GlassPixelGeometry.EnterPhysical();if(previous==IntPtr.Zero)return null;
        if(region.Width<32||region.Height<24||region.Width>840||region.Height>240)return null;
        try{DwmFlush();}catch{} // allow a just-hidden overlay to leave the compositor
        using(var input=new Bitmap(region.Width,region.Height,PixelFormat.Format32bppArgb)){
          using(var graphics=Graphics.FromImage(input))graphics.CopyFromScreen(region.Location,Point.Empty,region.Size,CopyPixelOperation.SourceCopy);
          try{return Render(input,o,light);}finally{using(var clear=Graphics.FromImage(input))clear.Clear(Color.Black);}
        }
      }catch{return null;}finally{
        if(previous!=IntPtr.Zero)try{GlassPixelGeometry.Restore(previous);}catch{}
        System.Threading.Interlocked.Exchange(ref worker,0);
      }
    }
  }
  // Windows desktop acrylic when available, with translucent glass fallback.
  // Optional optical mode uses a bounded local snapshot, never a recording.
  public sealed class BrightnessOverlay : Form {
    const int EnterMs=150,ExitMs=180,SlideMs=180;
    Func<int,bool> sliderRequest;
    bool sliderDragging,sliderHover,sliderPending,sliderReleaseQueued;
    int sliderTarget,sliderLastSubmitted=-1;
    long sliderSentAt;
    const int SliderIntervalMs=90;
    public bool SliderAvailable {get{return sliderRequest!=null&&!preview&&!syntheticPreview&&percent>=0;}}
    public void KeepAliveForKeyRepeat(){if(Visible&&!preview)presentedAt=motion.ElapsedMilliseconds;}
    public bool SliderDragging {get{return sliderDragging;}}
    public bool SliderPending {get{return sliderPending;}}
    public static int HoldDuration(int seconds){return Math.Max(3,Math.Min(100,seconds))*100;}
    public static bool ShouldKeepVisible(bool previewMode,bool dragging,bool hovering,bool pending,long pendingAge){
      return previewMode||dragging||hovering||(pending&&pendingAge<12000);
    }
    public static long HoldStartAt(long prior,long now,bool previewMode,bool dragging,bool hovering,bool pending,long pendingAge){
      return ShouldKeepVisible(previewMode,dragging,hovering,pending,pendingAge)?now:prior;
    }
    public static bool IdleAnimationFinished(long age,int seconds){return age>=HoldDuration(seconds)+ExitMs;}
    public static bool PointerInside(Point point,Size size,int cornerRadius){
      if(size.Width<=0||size.Height<=0)return false;
      float h=DesignHeight(size),x=point.X*360F/size.Width,y=point.Y*360F/size.Width;
      if(x<1.5F||x>358.5F||y<1.5F||y>h-1.5F)return false;
      float r=Math.Min(Math.Max(0,Math.Min(50,cornerRadius)),(h-3)/2);
      float ox=Math.Max(0,Math.Max(1.5F+r-x,x-(358.5F-r)));
      float oy=Math.Max(0,Math.Max(1.5F+r-y,y-(h-1.5F-r)));
      return ox*ox+oy*oy<=r*r;
    }
    // Width-normalized coordinates keep typography and hit targets the same
    // size as the glass body height changes. Compact mode is a real reflow.
    static float DesignHeight(Size size){return size.Width>0?size.Height*360F/size.Width:74F;}
    static bool Compact(float h){return h<63.5F;}
    static float TrackLeft(float h){return Compact(h)?99F:28F;}
    static float TrackRight(float h){return Compact(h)?260F:332F;}
    static float HeaderY(float h){return Compact(h)?h/2:21F+Math.Max(0,h-74)*0.12F;}
    static float TrackY(float h){return Compact(h)?h/2:52F+(h-74)*0.66F;}
    public static bool CloseHitTest(Point point,Size size){
      if(size.Width<=0||size.Height<=0)return false;
      float h=DesignHeight(size),x=point.X*360F/size.Width,y=point.Y*360F/size.Width;
      return x>=318&&x<=354&&Math.Abs(y-HeaderY(h))<=17F;
    }
    public static bool SliderHitTest(Point point,Size size){
      if(size.Width<=0||size.Height<=0)return false;
      float h=DesignHeight(size),x=point.X*360F/size.Width,y=point.Y*360F/size.Width;
      return x>=TrackLeft(h)-10&&x<=TrackRight(h)+10&&Math.Abs(y-TrackY(h))<=15F;
    }
    public static int SliderTargetAt(int x,int width){return SliderTargetAt(x,new Size(width,(int)Math.Round(width*74.0/360)));}
    public static int SliderTargetAt(int x,Size size){
      if(size.Width<=0||size.Height<=0)return 5;
      float h=DesignHeight(size);
      return Math.Max(5,Math.Min(100,(int)Math.Round((x*360.0/size.Width-TrackLeft(h))*100/(TrackRight(h)-TrackLeft(h)),MidpointRounding.AwayFromZero)));
    }
    void RefreshSlider(){
      if(pixelGlass&&!PaintPixelGlass(255)){DisablePixelGlass();ConfigureBackdrop();UpdateMaterialStatus();}
      Invalidate();
    }
    void ResetSlider(){
      sliderDragging=false;sliderHover=false;sliderPending=false;sliderReleaseQueued=false;sliderLastSubmitted=-1;
      if(Capture)Capture=false;
    }
    public void SetAdjustmentHandler(Func<int,bool> handler){
      ResetSlider();
      sliderRequest=handler;
      UpdateSliderStyle();
      if(Visible)RefreshSlider();
    }
    void UpdateSliderStyle(){
      if(!IsHandleCreated)return;
      try{
        int style=GetGlassStyle(Handle,EXSTYLE);
        int next=SliderAvailable||(!preview&&percent>=0)?style&~0x20:style|0x20;
        if(next!=style)SetGlassStyle(Handle,EXSTYLE,next);
      }catch{}
    }
    void SendLatestSlider(long now){
      if(!SliderAvailable||sliderPending||(!sliderDragging&&!sliderReleaseQueued))return;
      if(sliderTarget==sliderLastSubmitted){sliderReleaseQueued=false;return;}
      if(sliderLastSubmitted>=0&&now-sliderSentAt<SliderIntervalMs)return;
      bool accepted=false;
      try{accepted=sliderRequest(sliderTarget);}catch{}
      if(accepted){sliderPending=true;sliderSentAt=now;sliderLastSubmitted=sliderTarget;sliderReleaseQueued=false;}
      else{sliderDragging=false;sliderReleaseQueued=false;Capture=false;}
    }
    public void CompleteSliderReadback(int confirmed){
      if(!sliderPending||confirmed<0||confirmed>100)return;
      percent=confirmed;shownLevel=fromLevel=confirmed;sliderPending=false;presentedAt=transitionAt=motion.ElapsedMilliseconds;
      // Keep the newest position, never enqueue all intermediate mouse moves.
      SendLatestSlider(presentedAt);RefreshSlider();
    }
    protected override void OnMouseDown(MouseEventArgs e){
      base.OnMouseDown(e);
      if(e.Button!=MouseButtons.Left||preview)return;
      if(CloseHitTest(e.Location,ClientSize)){Dismiss();return;}
      if(!SliderAvailable||!SliderHitTest(e.Location,ClientSize))return;
      if(!sliderPending)sliderLastSubmitted=-1;
      sliderDragging=true;sliderReleaseQueued=false;sliderTarget=SliderTargetAt(e.X,ClientSize);
      Capture=true;presentedAt=motion.ElapsedMilliseconds;SendLatestSlider(presentedAt);RefreshSlider();
    }
    protected override void OnMouseMove(MouseEventArgs e){
      base.OnMouseMove(e);
      if(!sliderDragging)return;
      sliderTarget=SliderTargetAt(e.X,ClientSize);SendLatestSlider(motion.ElapsedMilliseconds);RefreshSlider();
    }
    protected override void OnMouseUp(MouseEventArgs e){
      base.OnMouseUp(e);
      if(!sliderDragging||e.Button!=MouseButtons.Left)return;
      sliderTarget=SliderTargetAt(e.X,ClientSize);
      sliderDragging=false;Capture=false;sliderReleaseQueued=sliderTarget!=sliderLastSubmitted;
      presentedAt=motion.ElapsedMilliseconds;
      SendLatestSlider(presentedAt);RefreshSlider();
    }
    protected override void OnMouseCaptureChanged(EventArgs e){
      base.OnMouseCaptureChanged(e);
      if(sliderDragging&&!Capture){sliderDragging=false;sliderReleaseQueued=false;presentedAt=motion.ElapsedMilliseconds;RefreshSlider();}
    }
    readonly System.Windows.Forms.Timer timer;
    readonly Font labelFont,valueFont;
    readonly Stopwatch motion=Stopwatch.StartNew();
    long presentedAt,transitionAt;
    float fromLevel,shownLevel;
    int percent=-1;
    bool limited,light,highContrast,animate,transparency,nativeBackdrop;
    readonly bool preferNativeBackdrop;
    bool physicalLayout;
    Rectangle lastLayoutArea;
    [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr hwnd);
    NativeGlassSurface glassSurface;
    GlassOptions options=GlassOptions.Default;
    Bitmap opticalTexture;
    Color? iconBackdrop;
    Rectangle iconBackdropBounds;
    Rectangle opticalBounds;
    bool opticalLight,preview,pendingReadback,pixelGlass;
    byte lastPixelAlpha=255;
    System.Threading.Tasks.Task<Bitmap> opticalTask;
    long captureStarted,lastGeometryCheck;
    const int CaptureDeadlineMs=500;
    string opticalReason="not-previewed";
    bool syntheticPreview;
    public string MaterialMode {get;private set;}
    public string MaterialReason {get;private set;}
    bool PhysicalCaptureMatches(){
      Rectangle current,work;
      return IsHandleCreated&&GlassPixelGeometry.TryGet(Handle,out current,out work)&&GlassPixelGeometry.SameCapture(opticalBounds,current,work);
    }
    // Reject a snapshot if layout, monitor, scaling or layered-window
    // presentation changed the actual screen rectangle. Never stretch a
    // captured region from a different screen location.
    void RejectMisalignedTexture(){
      if(opticalTexture==null||syntheticPreview||PhysicalCaptureMatches())return;
      opticalReason="geometry-changed";ResetOptics();if(pixelGlass){if(!PaintPixelGlass(255)){DisablePixelGlass();ConfigureBackdrop();}}else ConfigureBackdrop();
    }
    void UpdateMaterialStatus(){
      MaterialMode=opticalTexture!=null?(pixelGlass?"optical-layered":"optical-region"):
        pixelGlass?"clear-layered":nativeBackdrop?"acrylic-request":highContrast||!transparency?"solid-fallback":"translucent-fallback";
      MaterialReason=syntheticPreview?"synthetic-demo":opticalTexture!=null?(pixelGlass?"":"layered-unavailable"):opticalReason;
    }
    void PrepareBounds(Rectangle area){
      // Creating the HWND first prevents capturing pre-autoscale dimensions.
      lastLayoutArea=area;
      var hwnd=Handle;IntPtr previous=IntPtr.Zero;
      try{
        if(physicalLayout)previous=GlassPixelGeometry.EnterPhysical();
        if(previous!=IntPtr.Zero){
          // Place on the destination monitor before reading its DPI. Use
          // a fixed DIP design and a true device-pixel render surface.
          Location=GlassPixelGeometry.OverlayLocation(area,Size);
          uint dpi=GetDpiForWindow(hwnd);
          ClientSize=GlassPixelGeometry.CapsulePixels(dpi,options.PanelHeight);
        }else{
          int width=Math.Max(1,ClientSize.Width);
          ClientSize=new Size(width,(int)Math.Round(width*options.PanelHeight/360.0));
        }
        PerformLayout();Location=GlassPixelGeometry.OverlayLocation(area,Size);PerformLayout();if(!pixelGlass)SetGlassRegion();
      }finally{if(previous!=IntPtr.Zero)GlassPixelGeometry.Restore(previous);}
    }
    public bool OpticalTextureActive {get{return opticalTexture!=null;}}
    public bool PixelGlassActive {get{return pixelGlass;}}
    public bool PendingReadback {get{return pendingReadback;}}
    public void SetGlassOptions(GlassOptions value){
      value=value??GlassOptions.Default;
      if(!options.Same(value)){Dismiss();options=value;}
    }
    static void DisposeTexture(Bitmap texture){
      if(texture==null)return;
      try{using(var clear=Graphics.FromImage(texture))clear.Clear(Color.Black);}catch{}
      texture.Dispose();
    }
    void ReleaseOptics(){
      if(opticalTexture!=null){DisposeTexture(opticalTexture);opticalTexture=null;}
    }
    void CancelOpticalTask(){
      var pending=opticalTask;opticalTask=null;
      if(pending!=null)pending.ContinueWith(delegate(System.Threading.Tasks.Task<Bitmap> t){
        if(t.Status==System.Threading.Tasks.TaskStatus.RanToCompletion&&t.Result!=null)DisposeTexture(t.Result);
        else if(t.IsFaulted){var ignored=t.Exception;}
      },System.Threading.Tasks.TaskScheduler.Default);
    }
    void ResetOptics(){CancelOpticalTask();ReleaseOptics();}
    void ShowPrepared(){
      presentedAt=transitionAt=motion.ElapsedMilliseconds;
      RejectMisalignedTexture();
      if(transparency&&!highContrast&&(preferNativeBackdrop||opticalTexture!=null)){
        if(nativeBackdrop)DisableBackdrop();
        if(!pixelGlass)EnablePixelGlass();
      }else DisablePixelGlass();
      if(pixelGlass&&!PaintPixelGlass(255))DisablePixelGlass();
      if(!pixelGlass)ConfigureBackdrop();
      RejectMisalignedTexture();
      if(!pixelGlass)Opacity=nativeBackdrop||highContrast||!transparency?1:Visible||!animate?GlassOpacity(light):0.80;
      UpdateSliderStyle();Invalidate();if(!Visible)Show();
      if(pixelGlass&&!PaintPixelGlass(255)){DisablePixelGlass();ConfigureBackdrop();Invalidate();}
      RejectMisalignedTexture();Invalidate();
      UpdateMaterialStatus();
      timer.Stop();timer.Start();
    }
    [StructLayout(LayoutKind.Sequential)] struct PixelPoint {public int X,Y;}
    [StructLayout(LayoutKind.Sequential)] struct PixelSize {public int Width,Height;}
    [StructLayout(LayoutKind.Sequential,Pack=1)] struct PixelBlend {public byte Op,Flags,Alpha,Format;}
    [DllImport("user32.dll",EntryPoint="GetWindowLongW",SetLastError=true)] static extern int GetGlassStyle(IntPtr hwnd,int index);
    [DllImport("user32.dll",EntryPoint="SetWindowLongW",SetLastError=true)] static extern int SetGlassStyle(IntPtr hwnd,int index,int value);
    [DllImport("user32.dll",SetLastError=true)] static extern bool UpdateLayeredWindow(IntPtr hwnd,IntPtr dst,ref PixelPoint position,ref PixelSize size,IntPtr src,ref PixelPoint origin,uint key,ref PixelBlend blend,uint flags);
    const int EXSTYLE=-20,WS_EX_LAYERED=0x00080000;
    void ClearGlassRegion(){
      Region previous=glassRegion;Region=null;glassRegion=null;if(previous!=null)previous.Dispose();
    }
    void EnablePixelGlass(){
      if(highContrast||!transparency)return;
      try{
        Opacity=1;AllowTransparency=false;
        IntPtr hwnd=Handle;
        int style=GetGlassStyle(hwnd,EXSTYLE);
        // SetLayeredWindowAttributes and UpdateLayeredWindow cannot be mixed:
        // reset the layered bit before enabling per-pixel composition.
        SetGlassStyle(hwnd,EXSTYLE,style&~WS_EX_LAYERED);
        SetGlassStyle(hwnd,EXSTYLE,style|WS_EX_LAYERED);
        pixelGlass=(GetGlassStyle(hwnd,EXSTYLE)&WS_EX_LAYERED)!=0;
        if(pixelGlass){ClearGlassRegion();DoubleBuffered=false;}
      }catch{DisablePixelGlass();}
    }
    void DisablePixelGlass(){
      if(!pixelGlass)return;
      pixelGlass=false;ReleaseGlassSurface();
      try{if(IsHandleCreated){int style=GetGlassStyle(Handle,EXSTYLE);SetGlassStyle(Handle,EXSTYLE,style&~WS_EX_LAYERED);}}catch{}
      DoubleBuffered=true;SetGlassRegion();
    }
    bool PaintPixelGlass(byte alpha){
      if(!pixelGlass)return false;
      IntPtr previous=IntPtr.Zero;
      try{
        Rectangle bounds,work;
        if(!GlassPixelGeometry.TryGet(Handle,out bounds,out work)||!work.Contains(bounds)||bounds.Width>1920||bounds.Height>480)return false;
        if(opticalTexture!=null&&!syntheticPreview&&!GlassPixelGeometry.SameCapture(opticalBounds,bounds,work))return false;
        previous=GlassPixelGeometry.EnterPhysical();if(previous==IntPtr.Zero)return false;
        if(glassSurface==null||glassSurface.Width!=bounds.Width||glassSurface.Height!=bounds.Height){
          ReleaseGlassSurface();glassSurface=new NativeGlassSurface(bounds.Width,bounds.Height);
        }
        using(var g=Graphics.FromImage(glassSurface.Bitmap)){g.Clear(Color.Transparent);RenderMaterial(g,false,opticalTexture,bounds.Size,true);}
        var position=new PixelPoint{X=bounds.X,Y=bounds.Y};
        var size=new PixelSize{Width=bounds.Width,Height=bounds.Height};
        var source=new PixelPoint();
        var blend=new PixelBlend{Alpha=alpha,Format=1};
        bool ok=UpdateLayeredWindow(Handle,IntPtr.Zero,ref position,ref size,glassSurface.Dc,ref source,0,ref blend,2);
        if(ok)lastPixelAlpha=alpha;
        return ok;
      }catch{return false;}finally{if(previous!=IntPtr.Zero)GlassPixelGeometry.Restore(previous);}
    }
    [StructLayout(LayoutKind.Sequential)] struct GlassMargins {public int Left,Right,Top,Bottom;}
    [DllImport("dwmapi.dll")] static extern int DwmIsCompositionEnabled([MarshalAs(UnmanagedType.Bool)] out bool enabled);
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd,int attribute,ref int value,int size);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr hwnd,int attribute,out int value,int size);
    [DllImport("dwmapi.dll")] static extern int DwmExtendFrameIntoClientArea(IntPtr hwnd,ref GlassMargins margins);
    const int DWMWA_USE_IMMERSIVE_DARK_MODE=20,DWMWA_SYSTEMBACKDROP_TYPE=38;
    const int DWMSBT_NONE=1,DWMSBT_TRANSIENTWINDOW=3;
    [StructLayout(LayoutKind.Sequential)] struct BitmapInfo {
      public uint Size;public int Width,Height;public ushort Planes,BitCount;
      public uint Compression,SizeImage;public int XPels,YPels;public uint ClrUsed,ClrImportant;
    }
    [DllImport("gdi32.dll")] static extern IntPtr CreateCompatibleDC(IntPtr hdc);
    [DllImport("gdi32.dll")] static extern IntPtr CreateDIBSection(IntPtr hdc,ref BitmapInfo info,uint usage,out IntPtr bits,IntPtr section,uint offset);
    [DllImport("gdi32.dll")] static extern IntPtr SelectObject(IntPtr dc,IntPtr obj);
    [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr obj);
    [DllImport("gdi32.dll")] static extern bool DeleteDC(IntPtr dc);
    [DllImport("gdi32.dll")] static extern bool BitBlt(IntPtr dst,int x,int y,int w,int h,IntPtr src,int sx,int sy,uint operation);
    // A premultiplied alpha DIB keeps the compositor's backdrop visible. Drawing
    // an opaque WinForms background would otherwise hide Acrylic completely.
    sealed class NativeGlassSurface : IDisposable {
      IntPtr dc,dib,previous;
      internal readonly int Width,Height;
      internal Bitmap Bitmap;
      internal IntPtr Dc{get{return dc;}}
      internal NativeGlassSurface(int width,int height){
        Width=width;Height=height;
        try{
          dc=CreateCompatibleDC(IntPtr.Zero);
          if(dc==IntPtr.Zero)throw new InvalidOperationException("Glass DC unavailable");
          var info=new BitmapInfo{Size=40,Width=width,Height=-height,Planes=1,BitCount=32};
          IntPtr bits;dib=CreateDIBSection(dc,ref info,0,out bits,IntPtr.Zero,0);
          if(dib==IntPtr.Zero||bits==IntPtr.Zero)throw new InvalidOperationException("Glass DIB unavailable");
          previous=SelectObject(dc,dib);
          if(previous==IntPtr.Zero||previous==new IntPtr(-1))throw new InvalidOperationException("Glass DIB not selected");
          Bitmap=new Bitmap(width,height,width*4,PixelFormat.Format32bppPArgb,bits);
        }catch{Dispose();throw;}
      }
      internal bool CopyTo(Graphics target){
        IntPtr hdc=target.GetHdc();
        try{return BitBlt(hdc,0,0,Width,Height,dc,0,0,0x00CC0020);}
        finally{target.ReleaseHdc(hdc);}
      }
      public void Dispose(){
        if(Bitmap!=null){Bitmap.Dispose();Bitmap=null;}
        if(dc!=IntPtr.Zero&&previous!=IntPtr.Zero&&previous!=new IntPtr(-1))SelectObject(dc,previous);
        if(dib!=IntPtr.Zero){DeleteObject(dib);dib=IntPtr.Zero;}
        if(dc!=IntPtr.Zero){DeleteDC(dc);dc=IntPtr.Zero;}
      }
    }
    Region glassRegion;
    public int CurrentPercent {get{return percent;}}
    public bool NativeBackdropConfigured {get{return nativeBackdrop;}}
    public static BrightnessOverlay CreatePixelAware(){
      IntPtr previous=IntPtr.Zero;BrightnessOverlay overlay=null;
      try{
        previous=GlassPixelGeometry.EnterPhysical();
        overlay=new BrightnessOverlay();
        if(previous!=IntPtr.Zero){overlay.physicalLayout=true;overlay.AutoScaleMode=AutoScaleMode.None;var hwnd=overlay.Handle;}
        return overlay;
      }catch{if(overlay!=null)overlay.Dispose();return new BrightnessOverlay();}
      finally{if(previous!=IntPtr.Zero)GlassPixelGeometry.Restore(previous);}
    }
    public BrightnessOverlay():this(true){}
    public BrightnessOverlay(bool preferNative){
      preferNativeBackdrop=preferNative;
      MaterialMode=MaterialReason="not-previewed";
      FormBorderStyle=FormBorderStyle.None;ShowInTaskbar=false;TopMost=true;
      StartPosition=FormStartPosition.Manual;AutoScaleMode=AutoScaleMode.Dpi;
      ClientSize=new Size(360,74);BackColor=Color.FromArgb(31,33,38);Cursor=Cursors.Hand;
      DoubleBuffered=true;Font=new Font("Microsoft JhengHei UI",10F);
      labelFont=new Font("Microsoft JhengHei UI",13F,FontStyle.Regular,GraphicsUnit.Pixel);
      valueFont=new Font("Segoe UI",17F,FontStyle.Bold,GraphicsUnit.Pixel);
      timer=new System.Windows.Forms.Timer();timer.Interval=16;timer.Tick+=delegate{Advance();};
      SetGlassRegion();
    }
    protected override bool ShowWithoutActivation{get{return true;}}
    protected override CreateParams CreateParams{get{var p=base.CreateParams;p.ExStyle|=0x08000000|0x80;if(!SliderAvailable&&(preview||percent<0))p.ExStyle|=0x20;return p;}}
    protected override void WndProc(ref Message m){
      if(m.Msg==0x84){
        long packed=m.LParam.ToInt64();
        Point point=PointToClient(new Point(unchecked((short)(packed&0xffff)),unchecked((short)((packed>>16)&0xffff))));
        m.Result=new IntPtr(!preview&&percent>=0&&(CloseHitTest(point,ClientSize)||(SliderAvailable&&(sliderDragging||SliderHitTest(point,ClientSize))))?1:-1);return;
      }
      if(m.Msg==0x21){m.Result=new IntPtr(3);return;} // MA_NOACTIVATE: allow pointer input without stealing focus.
      base.WndProc(ref m);
      if((m.Msg==0x031E||m.Msg==0x001A||m.Msg==0x031A)&&Visible&&!IsDisposed&&timer!=null){
        // A generic setting notification during Show must not discard the
        // freshly acquired optical texture unless the material policy changed.
        bool wasLight=light,wasContrast=highContrast,wasTransparent=transparency;
        ReadTheme();
        if(wasLight!=light||wasContrast!=highContrast||wasTransparent!=transparency){
          ResetOptics();DisablePixelGlass();opticalReason="theme-changed";
          if(transparency&&!highContrast&&preferNativeBackdrop){if(nativeBackdrop)DisableBackdrop();EnablePixelGlass();}
          if(pixelGlass&&!PaintPixelGlass(255))DisablePixelGlass();
          if(!pixelGlass)ConfigureBackdrop();UpdateMaterialStatus();Invalidate();
        }else if(m.Msg==0x031E&&!pixelGlass&&opticalTexture==null){ConfigureBackdrop();UpdateMaterialStatus();Invalidate();}
      }
    }
    static System.Drawing.Drawing2D.GraphicsPath Round(RectangleF rect,float radius){
      var path=new System.Drawing.Drawing2D.GraphicsPath();
      float d=Math.Min(radius*2,Math.Min(rect.Width,rect.Height));
      if(d<=0){path.AddRectangle(rect);return path;}
      path.AddArc(rect.Left,rect.Top,d,d,180,90);
      path.AddArc(rect.Right-d,rect.Top,d,d,270,90);
      path.AddArc(rect.Right-d,rect.Bottom-d,d,d,0,90);
      path.AddArc(rect.Left,rect.Bottom-d,d,d,90,90);
      path.CloseFigure();return path;
    }
    void SetGlassRegion(){
      if(pixelGlass||ClientSize.Width<=2||ClientSize.Height<=2)return;
      using(var path=Round(new RectangleF(0,0,ClientSize.Width,ClientSize.Height),Math.Min(options.CornerRadius*ClientSize.Width/360F,ClientSize.Height/2F))){
        Region next=new Region(path);Region previous=glassRegion;
        Region=next;glassRegion=next;if(previous!=null)previous.Dispose();
      }
    }
    protected override void OnSizeChanged(EventArgs e){
      base.OnSizeChanged(e);SetGlassRegion();
      // Handle creation and DPI autoscaling can resize the form before Show.
      // Keep a completed texture until explicit cancellation; it is drawn scaled.
      if(!pixelGlass)ReleaseGlassSurface();
    }
    void ReleaseGlassSurface(){if(glassSurface!=null){glassSurface.Dispose();glassSurface=null;}}
    public static bool NativeBackdropAllowed(bool prefer,bool transparencyEnabled,bool highContrastEnabled,bool composed){
      return prefer&&transparencyEnabled&&!highContrastEnabled&&composed;
    }
    void DisableBackdrop(){
      nativeBackdrop=false;ReleaseGlassSurface();
      try{
        if(IsHandleCreated){
          int none=DWMSBT_NONE;var margins=new GlassMargins();
          DwmSetWindowAttribute(Handle,DWMWA_SYSTEMBACKDROP_TYPE,ref none,4);
          DwmExtendFrameIntoClientArea(Handle,ref margins);
        }
      }catch{}
      DoubleBuffered=true;
    }
    void ConfigureBackdrop(){
      bool composed=false;
      try{if(DwmIsCompositionEnabled(out composed)!=0)composed=false;}catch{composed=false;}
      if(!NativeBackdropAllowed(preferNativeBackdrop,transparency,highContrast,composed)){
        if(nativeBackdrop)DisableBackdrop();return;
      }
      try{
        // DWM Acrylic cannot coexist with WS_EX_LAYERED/whole-window opacity.
        Opacity=1;AllowTransparency=false;DoubleBuffered=false;
        int dark=light?0:1,type=DWMSBT_TRANSIENTWINDOW,actual;
        var margins=new GlassMargins{Left=-1,Right=-1,Top=-1,Bottom=-1};
        DwmSetWindowAttribute(Handle,DWMWA_USE_IMMERSIVE_DARK_MODE,ref dark,4);
        if(DwmExtendFrameIntoClientArea(Handle,ref margins)!=0||
          DwmSetWindowAttribute(Handle,DWMWA_SYSTEMBACKDROP_TYPE,ref type,4)!=0||
          DwmGetWindowAttribute(Handle,DWMWA_SYSTEMBACKDROP_TYPE,out actual,4)!=0||actual!=DWMSBT_TRANSIENTWINDOW){
          DisableBackdrop();return;
        }
        nativeBackdrop=true;
      }catch{DisableBackdrop();}
    }
    void ReadTheme(){
      highContrast=SystemInformation.HighContrast;
      animate=!highContrast&&SystemInformation.IsMenuAnimationEnabled;
      light=false;transparency=true;
      try{
        object v=Microsoft.Win32.Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize","AppsUseLightTheme",0);
        light=v is int&&(int)v!=0;
        object t=Microsoft.Win32.Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize","EnableTransparency",1);
        transparency=!(t is int)||(int)t!=0;
      }catch{}
      BackColor=highContrast?SystemColors.Window:light?Color.FromArgb(238,242,247):Color.FromArgb(31,33,38);
      ForeColor=highContrast?SystemColors.WindowText:light?Color.FromArgb(21,30,42):Color.FromArgb(249,250,252);
    }
    static float Ease(float t){t=Math.Max(0,Math.Min(1,t));return 1-(1-t)*(1-t)*(1-t);}
    public static float ProgressAt(float start,int target,long elapsed){
      if(target<0)return -1;
      start=Math.Max(0,Math.Min(100,start));target=Math.Max(0,Math.Min(100,target));
      return start+(target-start)*Ease(elapsed/(float)SlideMs);
    }
    static double GlassOpacity(bool lightTheme){return lightTheme?0.95:0.93;}
    void Advance(){
      long now=motion.ElapsedMilliseconds;
      if(opticalTask!=null){
        if(opticalTask.IsCompleted){
          ReadTheme();
          var done=opticalTask;opticalTask=null;
          try{
            if(done.Status==System.Threading.Tasks.TaskStatus.RanToCompletion){
              Bitmap texture=done.Result;
              if(texture!=null){
                bool sameGeometry=PhysicalCaptureMatches();
                if(now-captureStarted<=CaptureDeadlineMs&&sameGeometry&&light==opticalLight&&transparency&&!highContrast&&options.Optical){opticalTexture=texture;opticalReason="";}
                else{
                  opticalReason=now-captureStarted>CaptureDeadlineMs?"capture-timeout":!sameGeometry?"geometry-changed":"theme-changed";
                  DisposeTexture(texture);
                }
              }else opticalReason="capture-unavailable";
            }else if(done.IsFaulted){var ignored=done.Exception;opticalReason="capture-unavailable";}
          }catch{opticalReason="capture-unavailable";}
          ShowPrepared();return;
        }
        if(now-captureStarted>=CaptureDeadlineMs){CancelOpticalTask();opticalReason="capture-timeout";ShowPrepared();}
        return;
      }
      // If Windows cannot keep capture outside a non-activating window,
      // a missed mouse-up must cancel rather than pin the capsule or write.
      if(sliderDragging&&(Control.MouseButtons&MouseButtons.Left)==0){
        sliderDragging=false;sliderReleaseQueued=false;Capture=false;presentedAt=now;RefreshSlider();
      }
      SendLatestSlider(now);
      Point cursor=PointToClient(System.Windows.Forms.Cursor.Position);
      bool inside=!preview&&PointerInside(cursor,ClientSize,options.CornerRadius);
      bool hover=inside&&SliderAvailable&&SliderHitTest(cursor,ClientSize);
      bool hoverChanged=hover!=sliderHover;sliderHover=hover;
      // Never pin on click. Keep the control while the pointer is over it,
      // during capture, or during a bounded readback; restart on mouse leave.
      presentedAt=HoldStartAt(presentedAt,now,preview,sliderDragging||(sliderReleaseQueued&&!sliderPending),inside,sliderPending&&sliderReleaseQueued,now-sliderSentAt);
      long age=now-presentedAt;
      int holdMs=HoldDuration(options.HideTenths);
      if(IdleAnimationFinished(age,options.HideTenths)){Dismiss();return;}
      if(opticalTexture!=null&&!syntheticPreview&&now-lastGeometryCheck>=150){
        lastGeometryCheck=now;RejectMisalignedTexture();
        if(opticalTexture==null){RefreshSlider();UpdateMaterialStatus();Invalidate();}
      }
      float previousLevel=shownLevel;
      if(percent>=0)shownLevel=animate?ProgressAt(fromLevel,percent,now-transitionAt):percent;
      if(pixelGlass){
        byte alpha=255;
        if(animate&&age>=holdMs)alpha=(byte)Math.Max(1,255-(age-holdMs)*255/ExitMs);
        if(alpha!=lastPixelAlpha||hoverChanged||Math.Abs(previousLevel-shownLevel)>0.01F){
          if(!PaintPixelGlass(alpha)){DisablePixelGlass();ConfigureBackdrop();UpdateMaterialStatus();Invalidate();}
        }
        return;
      }
      double target=highContrast||!transparency||nativeBackdrop?1:GlassOpacity(light);
      // Native Acrylic needs a non-layered HWND; never animate its form opacity.
      if(animate&&transparency&&!nativeBackdrop){
        double alpha=age<EnterMs?0.80+(target-0.80)*Ease(age/(float)EnterMs):target;
        if(age>=holdMs)alpha=Math.Max(0.05,target*(1-(age-holdMs)/(double)ExitMs));
        if(Math.Abs(Opacity-alpha)>0.01)Opacity=alpha;
      }else if(Math.Abs(Opacity-target)>0.01)Opacity=target;
      if(hoverChanged||Math.Abs(previousLevel-shownLevel)>0.01F)Invalidate();
    }
    protected override void OnPaintBackground(PaintEventArgs e){
      if(!nativeBackdrop&&!pixelGlass)base.OnPaintBackground(e);
    }
    protected override void OnPaint(PaintEventArgs e){
      base.OnPaint(e);
      if(pixelGlass)return;
      if(nativeBackdrop){
        try{
          if(glassSurface==null)glassSurface=new NativeGlassSurface(ClientSize.Width,ClientSize.Height);
          using(var g=Graphics.FromImage(glassSurface.Bitmap)){
            g.Clear(Color.Transparent);
            RenderMaterial(g,true);
          }
          if(glassSurface.CopyTo(e.Graphics))return;
        }catch{}
        DisableBackdrop();UpdateMaterialStatus();
      }
      RenderMaterial(e.Graphics,false,opticalTexture);
    }
    // Test/render helper: only generates artwork; no background is captured.
    public Bitmap RenderPreview(bool acrylic){
      var bitmap=new Bitmap(ClientSize.Width,ClientSize.Height,PixelFormat.Format32bppPArgb);
      try{using(var g=Graphics.FromImage(bitmap)){g.Clear(Color.Transparent);RenderMaterial(g,acrylic);}return bitmap;}
      catch{bitmap.Dispose();throw;}
    }
    public Bitmap RenderClearPreview(){
      var bitmap=new Bitmap(ClientSize.Width,ClientSize.Height,PixelFormat.Format32bppPArgb);
      try{using(var g=Graphics.FromImage(bitmap)){g.Clear(Color.Transparent);RenderMaterial(g,false,null,null,true);}return bitmap;}
      catch{bitmap.Dispose();throw;}
    }
    public Bitmap RenderOpticalPreview(Bitmap texture){
      var bitmap=new Bitmap(ClientSize.Width,ClientSize.Height,PixelFormat.Format32bppPArgb);
      try{using(var g=Graphics.FromImage(bitmap)){g.Clear(Color.Transparent);RenderMaterial(g,false,texture);}return bitmap;}
      catch{bitmap.Dispose();throw;}
    }
    Color OverlayInk(Bitmap texture,RectangleF rect,float h){
      if(highContrast||texture==null)return ForeColor;
      return LiquidGlassMaterial.ContrastInk(texture,new RectangleF(rect.X/360F,rect.Y/h,rect.Width/360F,rect.Height/h));
    }
    void RenderMaterial(Graphics g,bool acrylic,Bitmap texture=null,Size? pixelSize=null,bool clear=false){
      g.TextRenderingHint=System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
      g.SmoothingMode=System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
      g.PixelOffsetMode=System.Drawing.Drawing2D.PixelOffsetMode.HighQuality;
      g.InterpolationMode=System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic;
      Size canvas=pixelSize??ClientSize;
      float h=DesignHeight(canvas),scale=canvas.Width/360F;
      bool compact=Compact(h);
      float headerY=HeaderY(h);
      g.ScaleTransform(scale,scale);
      var body=new RectangleF(1.5F,1.5F,357F,h-3F);
      bool optical=texture!=null&&!highContrast;
      bool translucent=(clear||acrylic)&&!highContrast;
      // Clear mode is compositor alpha, not acrylic and not a screenshot.
      // Its centre shows the live desktop; stronger rim light creates curvature.
      Color top=highContrast?SystemColors.Window:light?Color.FromArgb(250,249,253):Color.FromArgb(44,39,54);
      Color bottom=highContrast?SystemColors.Window:light?Color.FromArgb(233,230,243):Color.FromArgb(24,22,31);
      if(translucent){
        top=light?Color.FromArgb(clear?164:18,250,247,255):Color.FromArgb(clear?143:20,31,26,42);
        bottom=light?Color.FromArgb(clear?128:8,234,229,245):Color.FromArgb(clear?174:22,24,20,32);
      }
      float corner=Math.Min(options.CornerRadius,(h-3)/2);
      using(var capsule=Round(body,corner))
      using(var material=new System.Drawing.Drawing2D.LinearGradientBrush(body,top,bottom,90F)){
        if(optical){
          using(var brush=new TextureBrush(texture,System.Drawing.Drawing2D.WrapMode.Clamp)){
            brush.ScaleTransform(360F/texture.Width,h/texture.Height);g.FillPath(brush,capsule);
          }
        }else g.FillPath(material,capsule);
        int rimAlpha=optical?options.BorderOpacity*255/100:190;
        float rimWidth=optical?options.BorderWidth/10F:1.25F;
        if(highContrast){using(var edge=new Pen(SystemColors.WindowText,1.5F))g.DrawPath(edge,capsule);}
        else if(rimWidth>0&&rimAlpha>0){
          using(var rim=new System.Drawing.Drawing2D.LinearGradientBrush(body,Color.FromArgb(rimAlpha,255,255,255),Color.FromArgb(45,255,255,255),120F))
          using(var edge=new Pen(rim,rimWidth))g.DrawPath(edge,capsule);
          var inner=new RectangleF(4,4,352,h-8F);
          using(var path=Round(inner,Math.Max(1,corner-2.5F)))
          using(var glint=new System.Drawing.Drawing2D.LinearGradientBrush(inner,Color.FromArgb(58,255,255,255),Color.FromArgb(4,255,255,255),110F))
          using(var pen=new Pen(glint,0.7F))g.DrawPath(pen,path);
          // Slim directional reflection, not a thick bevel.
          using(var sheen=new System.Drawing.Drawing2D.LinearGradientBrush(new RectangleF(27,3,220,5),Color.FromArgb(175,255,255,255),Color.FromArgb(0,255,255,255),0F))
          using(var pen=new Pen(sheen,1.0F)){pen.StartCap=pen.EndCap=System.Drawing.Drawing2D.LineCap.Round;g.DrawLine(pen,30,3.5F,239,3.5F);}
        }
      }
      bool showIcon=options.IconStyle!=2;
      if(showIcon){
        var iconRect=new RectangleF(18,headerY-11,22,22);
        Color glyphInk=highContrast?SystemColors.WindowText:optical?OverlayInk(texture,iconRect,h):light?Color.Black:Color.White;
        if(clear&&translucent&&!optical&&iconBackdrop.HasValue){
          float f=Math.Max(0,Math.Min(1,headerY/h));
          Color tint=Color.FromArgb((int)(top.A+(bottom.A-top.A)*f),(int)(top.R+(bottom.R-top.R)*f),(int)(top.G+(bottom.G-top.G)*f),(int)(top.B+(bottom.B-top.B)*f));
          glyphInk=LiquidGlassMaterial.CompositeInk(iconBackdrop.Value,tint);
        }
        BrightnessGlyph.Draw(g,options.IconStyle,iconRect,glyphInk);
      }
      using(var titleFormat=new StringFormat{Alignment=StringAlignment.Near,LineAlignment=StringAlignment.Center})
      using(var rightFormat=new StringFormat{Alignment=StringAlignment.Far,LineAlignment=StringAlignment.Center}){
        System.Action<string,Font,RectangleF,StringFormat> drawText=delegate(string text,Font font,RectangleF rect,StringFormat format){
          using(var ink=new SolidBrush(OverlayInk(texture,rect,h)))g.DrawString(text,font,ink,rect,format);
        };
        if(percent<0){
          if(pendingReadback&&compact){
            drawText("亮度調整中 · 等待確認",labelFont,new RectangleF(showIcon?50:24,h/2-13,280,26),titleFormat);
          }else if(pendingReadback){
            drawText("已送出亮度調整",labelFont,new RectangleF(showIcon?50:24,h/2-20,280,20),titleFormat);
            drawText("等待螢幕回報，尚未確認",labelFont,new RectangleF(showIcon?50:24,h/2,280,20),titleFormat);
          }else drawText(limited?"已達亮度界限":"亮度已調整",labelFont,new RectangleF(showIcon?50:24,h/2-15,280,30),titleFormat);
        }else{
          bool showingTarget=sliderDragging||sliderPending||sliderReleaseQueued;
          drawText(preview?(compact?"預覽":"亮度預覽"):"亮度",labelFont,new RectangleF(showIcon?47:24,headerY-13,compact?49:120,26),titleFormat);
          drawText(percent+"%",valueFont,new RectangleF(compact?268:240,headerY-14,compact?54:68,28),rightFormat);
          if(!preview){
            // Thinner, rounded close glyph, no filled button competing with the control.
            using(var pen=new Pen(OverlayInk(texture,new RectangleF(324,headerY-12,24,24),h),1.35F)){
              pen.StartCap=pen.EndCap=System.Drawing.Drawing2D.LineCap.Round;
              g.DrawLine(pen,332,headerY-4,340,headerY+4);g.DrawLine(pen,332,headerY+4,340,headerY-4);
            }
          }
          float thickness=options.TrackHeight,cy=TrackY(h);
          var bar=new RectangleF(TrackLeft(h),cy-thickness/2,TrackRight(h)-TrackLeft(h),thickness);
          Color inkColor=OverlayInk(texture,bar,h);
          bool darkInk=inkColor.GetBrightness()<0.5F;
          float width=bar.Width*Math.Max(0,Math.Min(100,showingTarget?sliderTarget:shownLevel))/100F;
          Color rail=highContrast?SystemColors.Control:Color.FromArgb(darkInk?58:70,darkInk?Color.FromArgb(33,35,47):Color.White);
          Color fill=highContrast?SystemColors.Highlight:darkInk?Color.FromArgb(220,67,72,87):Color.FromArgb(236,247,250,255);
          // Minimal fluid rail: one quiet shape with no protruding thumb.
          // A discrete fine grabber and the previous lens are optional.
          if(options.SliderStyle==0){
            using(var shape=Round(bar,thickness/2))
            using(var trackBrush=new SolidBrush(rail)){
              g.FillPath(trackBrush,shape);
              if(width>0.01F){
                var progress=new RectangleF(bar.X,bar.Y,width,bar.Height);
                using(var progressShape=Round(progress,thickness/2))
                using(var solid=new SolidBrush(fill))g.FillPath(solid,progressShape);
              }
              if(!highContrast&&thickness>=3&&width>thickness+3){
                using(var line=new Pen(Color.FromArgb(darkInk?85:185,Color.White),0.65F)){
                  line.StartCap=line.EndCap=System.Drawing.Drawing2D.LineCap.Round;
                  g.DrawLine(line,bar.Left+thickness/2,bar.Top+1,bar.Left+width-thickness/2,bar.Top+1);
                }
              }
            }
          }else{
            using(var shape=Round(bar,thickness/2))
            using(var trackBrush=new SolidBrush(rail)){
              g.FillPath(trackBrush,shape);
              if(width>0.01F){
                var progress=new RectangleF(bar.X,bar.Y,width,bar.Height);
                using(var progressShape=Round(progress,thickness/2))
                using(var gradient=new System.Drawing.Drawing2D.LinearGradientBrush(progress,fill,highContrast?fill:Color.FromArgb(darkInk?200:205,fill),90F))g.FillPath(gradient,progressShape);
              }
              if(!highContrast){using(var pen=new Pen(Color.FromArgb(45,Color.White),0.7F))g.DrawPath(pen,shape);}
            }
            if(SliderAvailable||preview){
              float x=bar.Left+width;
              if(options.SliderStyle==1){
                float kh=Math.Max(12F,thickness+3F);
                var grip=new RectangleF(x-3,cy-kh/2,6,kh);
                using(var shape=Round(grip,3))
                using(var brush=new SolidBrush(highContrast?SystemColors.HighlightText:darkInk?Color.FromArgb(245,32,38,52):Color.White)){
                  g.FillPath(brush,shape);
                  if(!highContrast){using(var pen=new Pen(Color.FromArgb(110,Color.White),0.7F))g.DrawPath(pen,shape);}
                }
              }else{
                float kh=Math.Max(10.5F,thickness+4.5F)+(sliderHover||showingTarget?1.5F:0),kw=kh+6F;
                var knob=new RectangleF(x-kw/2,cy-kh/2,kw,kh);
                using(var lens=Round(knob,kh/2)){
                  if(highContrast){using(var brush=new SolidBrush(SystemColors.Highlight))g.FillPath(brush,lens);using(var pen=new Pen(SystemColors.HighlightText,1F))g.DrawPath(pen,lens);}
                  else{
                    using(var gradient=new System.Drawing.Drawing2D.LinearGradientBrush(knob,Color.FromArgb(246,255,255,255),Color.FromArgb(218,214,221,238),110F))g.FillPath(gradient,lens);
                    using(var rim=new System.Drawing.Drawing2D.LinearGradientBrush(knob,Color.FromArgb(240,255,255,255),Color.FromArgb(120,99,105,132),120F))
                    using(var pen=new Pen(rim,0.85F))g.DrawPath(pen,lens);
                  }
                }
              }
            }
          }

        }
      }
    }
    // Synthetic texture preview is used for pixel-alpha regression; it
    // displays artwork only and never reads the desktop or sets hardware.
    public void PreviewTexture(Bitmap texture,Rectangle area){
      Dismiss();ReadTheme();preview=true;syntheticPreview=true;pendingReadback=false;percent=65;fromLevel=shownLevel=65;
      PrepareBounds(area);
      Rectangle region,work;
      opticalReason=GlassPixelGeometry.TryGet(Handle,out region,out work)?LiquidGlassMaterial.CaptureBlockReason(options.Optical,transparency,highContrast,region,work):"physical-geometry-unavailable";
      if(opticalReason==""){opticalTexture=(Bitmap)texture.Clone();opticalBounds=region;opticalLight=light;}
      else syntheticPreview=false;
      ShowPrepared();
    }
    // A clearly labelled, generated test pattern; does not sample the desktop.
    public void DemoOptics(Rectangle area){
      Dismiss();ReadTheme();PrepareBounds(area);
      Rectangle region,work;
      string reason=GlassPixelGeometry.TryGet(Handle,out region,out work)?LiquidGlassMaterial.CaptureBlockReason(options.Optical,transparency,highContrast,region,work):"physical-geometry-unavailable";
      if(reason!=""){Preview(area);return;}
      using(var sample=new Bitmap(Width,Height,PixelFormat.Format32bppArgb)){
        using(var g=Graphics.FromImage(sample)){
          // A synthetic sharp orange/violet scene makes edge refraction
          // visible; no personal wallpaper/screenshot is needed.
          g.SmoothingMode=System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
          g.Clear(Color.FromArgb(39,26,62));
          using(var violet=new SolidBrush(Color.FromArgb(108,57,180)))g.FillEllipse(violet,-Width/12,-Height/2,Width*2/3,Height*2);
          using(var warm=new SolidBrush(Color.FromArgb(224,105,55)))g.FillEllipse(warm,Width/2,-Height/2,Width*2/3,Height*2);
          using(var pen=new Pen(Color.FromArgb(200,255,237,210),Math.Max(1,Height/35F))){
            for(int y=Height/5;y<Height;y+=Math.Max(1,Height/4))g.DrawLine(pen,0,y,Width,y);
            for(int x=0;x<Width;x+=Math.Max(1,Width/9))g.DrawLine(pen,x,0,x-Height/2,Height);
          }
        }
        using(var rendered=LiquidGlassMaterial.Render(sample,options,light))PreviewTexture(rendered,area);
      }
    }
    public void Present(int readback,bool atLimit,Rectangle area){PresentCore(readback,atLimit,area,false,false);}
    public void PresentUnconfirmed(Rectangle area){PresentCore(-1,false,area,false,true);}
    public void Preview(Rectangle area){PresentCore(65,false,area,true,false);}
    public void PreviewPanelHeight(int height){PreviewAppearance(height,options.TrackHeight,options.CornerRadius,options.SliderStyle,options.IconStyle,options.HideTenths);}
    public void PreviewTrackHeight(int height){PreviewAppearance(options.PanelHeight,height,options.CornerRadius,options.SliderStyle,options.IconStyle,options.HideTenths);}
    public void PreviewAppearance(int panel,int track,int radius,int style,int icon,int seconds){
      if(!preview||(!Visible&&opticalTask==null))return;
      GlassOptions next=options.WithAppearance(panel,track,radius,style,icon,seconds);
      if(next.Same(options))return;
      bool geometry=next.PanelHeight!=options.PanelHeight||next.CornerRadius!=options.CornerRadius;
      if(!geometry){options=next;presentedAt=motion.ElapsedMilliseconds;if(Visible)RefreshSlider();return;}
      bool demo=syntheticPreview;
      bool optical=opticalTexture!=null||opticalTask!=null;
      if(demo){options=next;DemoOptics(lastLayoutArea);return;}
      ResetOptics();iconBackdrop=null;DisablePixelGlass();if(nativeBackdrop)DisableBackdrop();
      options=next;PrepareBounds(lastLayoutArea);
      if(optical||options.Optical)opticalReason="geometry-changed";
      ShowPrepared();
    }
    void PresentCore(int readback,bool atLimit,Rectangle area,bool isPreview,bool isPending){
      if(syntheticPreview||isPreview)Dismiss();
      SetAdjustmentHandler(null);
      bool wasVisible=Visible;
      ReadTheme();preview=isPreview;syntheticPreview=false;pendingReadback=isPending;
      int previous=percent;percent=readback>=0&&readback<=100?readback:-1;limited=atLimit;
      fromLevel=wasVisible&&previous>=0&&percent>=0?shownLevel:percent;
      shownLevel=animate?fromLevel:percent;
      // The active monitor work area constrains position even with negative coordinates.
      PrepareBounds(area);
      Rectangle region=Rectangle.Empty,physicalWork=Rectangle.Empty;
      string blocked=LiquidGlassMaterial.CaptureBlockReason(options.Optical,transparency,highContrast,new Rectangle(0,0,32,24),new Rectangle(0,0,32,24));
      if(blocked==""){
        if(!GlassPixelGeometry.TryGet(Handle,out region,out physicalWork))blocked="physical-geometry-unavailable";
        else blocked=LiquidGlassMaterial.CaptureBlockReason(options.Optical,transparency,highContrast,region,physicalWork);
      }
      bool allowed=blocked=="";
      opticalReason=blocked;
      if(allowed&&opticalTexture!=null&&region.Equals(opticalBounds)&&light==opticalLight){ShowPrepared();return;}
      if(allowed&&opticalTask!=null&&region.Equals(opticalBounds)&&light==opticalLight)return;
      ResetOptics();
      if(allowed&&!wasVisible){
        // The snapshot is taken before the overlay becomes visible and is never refreshed while it is on-screen.
        if(nativeBackdrop)DisableBackdrop();
        var selected=options;bool sampleLight=light;opticalBounds=region;opticalLight=light;
        captureStarted=motion.ElapsedMilliseconds;MaterialMode="sampling";MaterialReason="";
        opticalTask=System.Threading.Tasks.Task.Factory.StartNew(delegate{return LiquidGlassMaterial.Capture(region,selected,sampleLight);},
          System.Threading.CancellationToken.None,System.Threading.Tasks.TaskCreationOptions.None,System.Threading.Tasks.TaskScheduler.Default);
        timer.Start();return;
      }
      if(allowed)opticalReason="already-visible";
      if(!wasVisible){
        iconBackdrop=null;
        if(!options.Optical&&transparency&&!highContrast&&options.IconStyle!=2){
          Rectangle bounds,work;
          if(GlassPixelGeometry.TryGet(Handle,out bounds,out work)){
            float h=DesignHeight(bounds.Size);
            iconBackdrop=GlassPixelGeometry.SampleIconBackdrop(Handle,new RectangleF(18F/360F,(HeaderY(h)-11)/h,22F/360F,22F/h));
            iconBackdropBounds=bounds;
          }
        }
      }else if(iconBackdrop.HasValue){
        Rectangle bounds,work;if(!GlassPixelGeometry.TryGet(Handle,out bounds,out work)||bounds!=iconBackdropBounds)iconBackdrop=null;
      }
      ShowPrepared();
    }
    public void Dismiss(){SetAdjustmentHandler(null);if(timer!=null)timer.Stop();if(MaterialMode=="sampling"){MaterialMode="not-previewed";MaterialReason="cancelled";}Hide();iconBackdrop=null;DisablePixelGlass();ResetOptics();ReleaseGlassSurface();}
    protected override void Dispose(bool disposing){
      if(disposing){DisablePixelGlass();ResetOptics();timer.Dispose();ReleaseGlassSurface();labelFont.Dispose();valueFont.Dispose();if(glassRegion!=null){Region=null;glassRegion.Dispose();glassRegion=null;}}
      base.Dispose(disposing);
    }
  }
  public sealed class BrightnessIntent {
    public readonly int Delta,Screens;
    public readonly bool External;
    public readonly IntPtr Monitor;
    public readonly string Display;
    public readonly Rectangle Area;
    public readonly long At;
    public BrightnessIntent(int delta,bool external,IntPtr monitor,string display,int screens,Rectangle area,long at){
      Delta=Math.Max(-100,Math.Min(100,delta));External=external;Monitor=monitor;Display=display;Screens=screens;Area=area;At=at;
    }
    public bool SameTarget(BrightnessIntent other){
      return other!=null&&External==other.External&&Monitor==other.Monitor&&Screens==other.Screens&&String.Equals(Display,other.Display,StringComparison.OrdinalIgnoreCase);
    }
  }
  public sealed class BrightnessRepeatBuffer {
    const long Expiry=1800;
    BrightnessIntent pending;
    public bool HasPending{get{return pending!=null;}}
    public void Clear(){pending=null;}
    public void Offer(BrightnessIntent next){
      if(next==null||next.Delta==0)return;
      int amount=next.Delta;
      if(pending!=null&&next.At>=pending.At&&next.At-pending.At<=Expiry&&next.SameTarget(pending)&&Math.Sign(next.Delta)==Math.Sign(pending.Delta))amount+=pending.Delta;
      pending=new BrightnessIntent(amount,next.External,next.Monitor,next.Display,next.Screens,next.Area,next.At);
    }
    public BrightnessIntent Take(long now){
      var value=pending;pending=null;
      return value!=null&&now>=value.At&&now-value.At<=Expiry?value:null;
    }
  }
  public sealed class HotkeyWindow : NativeWindow, IDisposable {
    const int WM_HOTKEY=0x0312;
    const uint MOD_NOREPEAT=0x4000;
    [DllImport("user32.dll",SetLastError=true)] static extern bool RegisterHotKey(IntPtr hWnd,int id,uint modifiers,uint vk);
    [DllImport("user32.dll",SetLastError=true)] static extern bool UnregisterHotKey(IntPtr hWnd,int id);
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll",SetLastError=true)] static extern bool LockWorkStation();
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll",SetLastError=true)] static extern IntPtr SendMessageTimeout(IntPtr hwnd,uint message,IntPtr wparam,IntPtr lparam,uint flags,uint timeout,out IntPtr result);
    [DllImport("shell32.dll")] static extern int SHGetKnownFolderPath(ref Guid folder,uint flags,IntPtr token,out IntPtr path);
    readonly Dictionary<int,ShortcutRule> active=new Dictionary<int,ShortcutRule>();
    public string LastReport {get;private set;}
    public int ActiveCount {get{return active.Count+screenshotCount;}}
    public int FailureCount {get;private set;}
    [StructLayout(LayoutKind.Sequential)] struct KeyboardInput {public ushort Vk,Scan;public uint Flags,Time;public UIntPtr Extra;}
    [StructLayout(LayoutKind.Sequential)] struct MouseInput {public int X,Y;public uint Data,Flags,Time;public UIntPtr Extra;}
    [StructLayout(LayoutKind.Explicit)] struct InputUnion {
      [FieldOffset(0)] public KeyboardInput Keyboard;
      [FieldOffset(0)] public MouseInput Mouse;
    }
    [StructLayout(LayoutKind.Sequential)] struct Input {public uint Type;public InputUnion Data;}
    [DllImport("user32.dll",SetLastError=true)] static extern uint SendInput(uint count,Input[] inputs,int size);
    FunctionRowHook fnHook, probeHook, screenshotHook;
    int screenshotGeneration, screenshotCount;
    public static int ScreenshotHookAction(uint key,uint mods,uint flags,bool clipboard,bool save){return FunctionRowHook.ScreenshotAction(key,mods,flags,clipboard,save);}
    public static int SnippingHookAction(uint key,uint mods,uint flags,bool snip,bool save){return FunctionRowHook.ScreenshotAction(key,mods,flags,false,save,snip);}
    // When a low-level hook eats Insert, Windows otherwise sees a lone Win key.
    // The unassigned VK E8 down/up pair marks this one accepted Win+Insert chord.
    // No synthetic Windows-key events and no interception of the physical Win key.
    public static ushort[] ScreenshotStartMaskKeys(uint key,uint mods,uint flags,bool save,bool posted){
      if(!posted||FunctionRowHook.ScreenshotAction(key,mods,flags,false,save)!=2)return new ushort[0];
      return new ushort[]{0xE8,0xE8};
    }
    internal static void TryMaskScreenshotStartMenu(uint key,uint mods,uint flags){
      try{
        ushort[] keys=ScreenshotStartMaskKeys(key,mods,flags,true,true);
        if(keys.Length!=2||FunctionRowHook.ExactModifiers()!=8||GetAsyncKeyState(0xE8)<0)return;
        Input down=SnipKey(keys[0],false),up=SnipKey(keys[1],true);
        uint sent=SendInput(2,new[]{down,up},Marshal.SizeOf(typeof(Input)));
        if(sent==1)SendInput(1,new[]{up},Marshal.SizeOf(typeof(Input)));
      }catch{} // Masking is best-effort; a successful capture must still be delivered.
    }
    [DllImport("user32.dll")] static extern int GetMessageTime();
    public void FunctionHeartbeat(){if(fnHook!=null)fnHook.Beat();if(screenshotHook!=null)screenshotHook.Beat();advancedHeartbeat=Stopwatch.GetTimestamp();}
    CaptureBox probePlain, probeReturn;
    int probeGeneration;
    public bool StartFunctionProbe(CaptureBox plain,CaptureBox other){
      StopFunctionProbe();probePlain=plain;probeReturn=other;
      probeHook=new FunctionRowHook(new FunctionRowRule[0],Handle,probeGeneration,true);
      if(probeHook.StartOK())return true;
      StopFunctionProbe();return false;
    }
    public void StopFunctionProbe(){
      unchecked{probeGeneration++;}
      if(probeHook!=null){probeHook.Dispose();probeHook=null;}
      probePlain=null;probeReturn=null;
    }
    readonly Dictionary<uint,FunctionRowRule> fnRows=new Dictionary<uint,FunctionRowRule>();
    readonly Dictionary<uint,uint> fnReturns=new Dictionary<uint,uint>();
    int fnGeneration;
    public static bool FunctionReturnKey(uint key) {return (key>=124&&key<=135)||(key>=166&&key<=183);}
    public static FunctionRowRule CalibrateFunctionRow(uint plain,uint fn,string action){
      return CalibrateFunctionRow(plain,fn,action,"");
    }
    public static bool ValidFunctionAction(string action,string payload){
      return action=="LaunchApp"?ValidAppId(payload):AllowedAction(action)&&String.IsNullOrEmpty(payload);
    }
    public static FunctionRowRule CalibrateFunctionRow(uint plain,uint fn,string action,string payload){
      if(!ValidFunctionAction(action,payload))return null;
      if(plain>=112&&plain<=123&&FunctionReturnKey(fn))return new FunctionRowRule{Key=plain,ReturnKey=fn,Action=action,Payload=payload,MediaFirst=false};
      if(fn>=112&&fn<=123&&FunctionReturnKey(plain))return new FunctionRowRule{Key=fn,ReturnKey=plain,Action=action,Payload=payload,MediaFirst=true};
      return null;
    }
    public static uint[] FunctionInterceptKeys(FunctionRowRule row){
      return row.MediaFirst?new uint[]{row.ReturnKey}:new uint[]{row.Key,row.ReturnKey};
    }
    public static uint FunctionActionKey(FunctionRowRule row){return row.MediaFirst?row.ReturnKey:row.Key;}
    public static bool IsBrightnessAction(string action){return action=="BrightnessUp"||action=="BrightnessDown"||action=="BrightnessExternalUp"||action=="BrightnessExternalDown";}
    public static bool FunctionBrightnessRepeat(FunctionRowRule row,uint key){return row!=null&&IsBrightnessAction(row.Action)&&key==FunctionActionKey(row);}
    public static bool BrightnessRepeatDue(uint previous,uint now){return unchecked(now-previous)>=100;}
    public static uint ShortcutHotkeyModifiers(string action,uint modifiers){return IsBrightnessAction(action)?modifiers:MOD_NOREPEAT|modifiers;}
    public static bool FunctionHookDecision(uint key,uint flags,bool modifier,bool mapped) {
      return FunctionRowHook.ShouldIntercept(key,flags,modifier,mapped);
    }
    public static string ValidateFunctionRows(FunctionRowRule[] rows,ShortcutRule[] shortcuts) {
      if(rows==null||rows.Length>12)return "功能列最多 12 組。";
      var used=new HashSet<uint>();
      foreach(var r in rows) {
        if(r==null||r.Key<112||r.Key>123||!FunctionReturnKey(r.ReturnKey)||!ValidFunctionAction(r.Action,r.Payload))
          return "必須選擇 F1–F12，並辨識不同的 F13–F24 或多媒體實體按鍵與有效動作。";
        if(!used.Add(r.Key)||!used.Add(r.ReturnKey))return "功能列或 Fn 輸出重複；無法安全區分。";
      }
      if(shortcuts!=null)foreach(var r in shortcuts)
        if(r!=null&&r.Modifiers==0&&used.Contains(r.Key))return "與現有單鍵快捷鍵衝突："+Describe(r.Key,0);
      return null;
    }
    public bool ActivateFunctionRows(FunctionRowRule[] rows,ShortcutRule[] shortcuts) {
      StopFunctionRows();
      string error=ValidateFunctionRows(rows,shortcuts);
      if(error!=null){LastReport+="；功能列未套用："+error;return false;}
      if(rows.Length==0)return true;
      foreach(var row in rows){
        fnRows.Add(FunctionActionKey(row),new FunctionRowRule{Key=row.Key,ReturnKey=row.ReturnKey,Action=row.Action,Payload=row.Payload,MediaFirst=row.MediaFirst});
        if(!row.MediaFirst)fnReturns.Add(row.ReturnKey,row.Key);
      }
      fnHook=new FunctionRowHook(rows,Handle,fnGeneration);
      if(!fnHook.StartOK()){StopFunctionRows();LastReport+="；功能列無法啟用，保留原按鍵。";return false;}
      fnHook.Beat();
      LastReport+="；已啟用 "+rows.Length+" 組功能列反轉";return true;
    }
    public void StopFunctionRows(){
      unchecked{fnGeneration++;}
      if(fnHook!=null){fnHook.Dispose();fnHook=null;}
      fnRows.Clear();fnReturns.Clear();
    }
    static void SendFunction(uint key) {
      Input down=new Input();down.Type=1;down.Data.Keyboard.Vk=(ushort)key;
      Input up=down;up.Data.Keyboard.Flags=2;
      uint sent=SendInput(2,new[]{down,up},Marshal.SizeOf(typeof(Input)));
      if(sent==1)SendInput(1,new[]{up},Marshal.SizeOf(typeof(Input)));
      if(sent!=2)throw new InvalidOperationException("無法送出原 F 鍵；請暫停功能列反轉。");
    }
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd,out uint pid);
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] static extern IntPtr GetShellWindow();
    [DllImport("kernel32.dll",SetLastError=true)] static extern IntPtr OpenProcess(uint access,bool inherit,uint pid);
    [DllImport("advapi32.dll",SetLastError=true)] static extern bool OpenProcessToken(IntPtr process,uint access,out IntPtr token);
    [DllImport("advapi32.dll",SetLastError=true)] static extern bool GetTokenInformation(IntPtr token,int kind,out int elevation,int size,out int returned);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    sealed class ActiveGesture {
      public AdvancedRule Rule;
      public GestureState State=new GestureState();
      public IntPtr Target;
    }
    readonly Dictionary<int,ActiveGesture> advancedActive=new Dictionary<int,ActiveGesture>();
    AdvancedRule[] advancedRules=new AdvancedRule[0];
    readonly System.Windows.Forms.Timer gestureTimer;
    string activeScope="";
    IntPtr currentScopeWindow;
    string advancedSignature="";
    long advancedHeartbeat=Stopwatch.GetTimestamp();
    public string AdvancedReport{get;private set;}
    public bool AdvancedRegistrationFailed{get;private set;}
    public int AdvancedCount{get{return advancedActive.Count;}}
    const int AdvancedBase=0x5200;
    static long ClockMs(){return (long)(Stopwatch.GetTimestamp()*1000.0/Stopwatch.Frequency);}
    static bool ValidScope(string scope){
      return String.IsNullOrEmpty(scope)||System.Text.RegularExpressions.Regex.IsMatch(scope,@"^[A-Za-z0-9_. -]{1,80}\.exe$",System.Text.RegularExpressions.RegexOptions.IgnoreCase);
    }
    public static bool ValidLaunchPath(string payload){
      if(String.IsNullOrEmpty(payload)||payload.Length>260||!System.Text.RegularExpressions.Regex.IsMatch(payload,@"^[A-Za-z]:\\[^\r\n]+\.exe$",System.Text.RegularExpressions.RegexOptions.IgnoreCase)||payload.IndexOfAny(new[]{'"','|','<','>','*','?'})>=0||payload.Substring(2).Contains(":"))return false;
      try{return String.Equals(Path.GetFullPath(payload),payload,StringComparison.OrdinalIgnoreCase)&&!payload.StartsWith(@"\\");}catch{return false;}
    }
    public static bool ValidAppId(string id){
      // Opaque AppsFolder identity, never a URI, file path, argument or shell expression.
      return !String.IsNullOrEmpty(id)&&id.Length<=260&&id==id.Trim()&&
        System.Text.RegularExpressions.Regex.IsMatch(id,@"\A[A-Za-z0-9_{][A-Za-z0-9_.!{}+\- ]{0,259}\z");
    }
    public static InstalledAppInfo[] FilterInstalledApps(InstalledAppInfo[] source,string query){
      var apps=new List<InstalledAppInfo>();var ids=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
      query=(query??"").Trim();
      if(source!=null)foreach(var item in source){
        if(item==null||String.IsNullOrWhiteSpace(item.Name)||!ValidAppId(item.Id)||!ids.Add(item.Id))continue;
        if(item.Name.IndexOf(query,StringComparison.CurrentCultureIgnoreCase)>=0||item.Id.IndexOf(query,StringComparison.OrdinalIgnoreCase)>=0)apps.Add(item);
      }
      apps.Sort(delegate(InstalledAppInfo a,InstalledAppInfo b){int c=StringComparer.CurrentCultureIgnoreCase.Compare(a.Name,b.Name);return c!=0?c:StringComparer.OrdinalIgnoreCase.Compare(a.Id,b.Id);});
      return apps.ToArray();
    }
    const string AppsFolderName="shell:::{4234d49b-0245-4df3-b780-3893943456e1}";
    public static System.Threading.Tasks.Task<InstalledAppInfo[]> ScanInstalledAppsAsync(){
      var result=new System.Threading.Tasks.TaskCompletionSource<InstalledAppInfo[]>();
      var thread=new System.Threading.Thread(delegate(){
        try{
          dynamic shell=Activator.CreateInstance(Type.GetTypeFromProgID("Shell.Application"));
          dynamic folder=shell.NameSpace(AppsFolderName);
          if(folder==null)throw new InvalidOperationException("Windows AppsFolder unavailable.");
          var items=new List<InstalledAppInfo>();
          foreach(dynamic item in folder.Items()){
            if(items.Count>=4096)break;
            try{
              string id=(string)item.Path,name=(string)item.Name;
              if(ValidAppId(id)&&!String.IsNullOrWhiteSpace(name))items.Add(new InstalledAppInfo{Name=name,Id=id});
            }catch{}
          }
          result.TrySetResult(FilterInstalledApps(items.ToArray(),""));
        }catch(Exception e){result.TrySetException(e.GetBaseException());}
      });
      thread.IsBackground=true;thread.SetApartmentState(System.Threading.ApartmentState.STA);thread.Start();
      return result.Task;
    }
    public static string ValidateAdvanced(AdvancedRule[] rows,ShortcutRule[] shortcuts,FunctionRowRule[] fn){
      if(rows==null||rows.Length>24)return "最多 24 組進階快捷鍵 / maximum 24 advanced rules.";
      for(int i=0;i<rows.Length;i++){
        var r=rows[i];
        if(r==null||!AllowedKey(r.Key,r.Modifiers)||Array.IndexOf(new[]{"Press","Double","Hold"},r.Gesture)<0||!ValidScope(r.Scope))return "Invalid advanced key, trigger or app scope.";
        string payload=r.Payload??"";
        if(r.Action=="Text"){if(payload.Length<1||payload.Length>500||payload.IndexOf('\0')>=0)return "Text must be 1–500 characters.";}
        else if(r.Action=="Launch"){if(!ValidLaunchPath(payload))return "Choose a local .exe path (no arguments).";}
        else if(r.Action=="LaunchApp"){if(!ValidAppId(payload))return "Choose an installed application from the app picker.";}
        else if(r.Action=="Macro"){
          var steps=payload.Split(';');
          if(steps.Length<1||steps.Length>5)return "Macro must contain 1–5 built-in actions.";
          foreach(string step in steps)if(!AllowedAction(step)||step=="Lock"||step=="Snip"||step=="Settings")return "Macro contains an unsupported action.";
        }else if(!AllowedAction(r.Action)||payload.Length!=0)return "Invalid action or unexpected payload.";
        if(shortcuts!=null)foreach(var x in shortcuts)if(x!=null&&x.Key==r.Key&&x.Modifiers==r.Modifiers)return "Advanced rule conflicts with ordinary shortcut: "+Describe(r.Key,r.Modifiers);
        if(fn!=null&&r.Modifiers==0)foreach(var x in fn)if(x!=null&&(x.Key==r.Key||x.ReturnKey==r.Key))return "Advanced rule conflicts with Fn mapping: "+Describe(r.Key,0);
        for(int j=0;j<i;j++){var x=rows[j];if(x.Key==r.Key&&x.Modifiers==r.Modifiers&&(String.IsNullOrEmpty(x.Scope)||String.IsNullOrEmpty(r.Scope)||String.Equals(x.Scope,r.Scope,StringComparison.OrdinalIgnoreCase)))return "Overlapping advanced shortcuts: "+Describe(r.Key,r.Modifiers);}
      }
      return null;
    }
    public static bool ScopeMatches(string scope,string foreground){return String.IsNullOrEmpty(scope)||String.Equals(scope,foreground,StringComparison.OrdinalIgnoreCase);}
    static string ForegroundExe(IntPtr hwnd){
      try{uint pid;GetWindowThreadProcessId(hwnd,out pid);if(pid==0)return "";using(Process p=Process.GetProcessById((int)pid))return p.ProcessName+".exe";}catch{return "";}
    }
    void ClearAdvancedRegistration(){
      foreach(int id in advancedActive.Keys)UnregisterHotKey(Handle,id);
      advancedActive.Clear();pendingAction=null;advancedSignature="";
    }
    void StopAdvanced(){
      ClearAdvancedRegistration();advancedRules=new AdvancedRule[0];AdvancedReport="";AdvancedRegistrationFailed=false;currentScopeWindow=IntPtr.Zero;activeScope="";
      if(gestureTimer!=null)gestureTimer.Stop();
    }
    public bool ActivateAdvanced(AdvancedRule[] rows,ShortcutRule[] shortcuts,FunctionRowRule[] fn){
      StopAdvanced();
      string issue=ValidateAdvanced(rows,shortcuts,fn);
      if(issue!=null){AdvancedReport=issue;LastReport+="; "+issue;return false;}
      advancedRules=rows;
      if(rows.Length==0)return true;
      advancedHeartbeat=Stopwatch.GetTimestamp();
      RefreshAdvanced();gestureTimer.Start();LastReport+="; "+AdvancedReport;return !AdvancedRegistrationFailed;
    }
    void RefreshAdvanced(){
      if(advancedRules.Length==0)return;
      IntPtr fore=GetForegroundWindow();
      if(fore!=currentScopeWindow){currentScopeWindow=fore;activeScope=ForegroundExe(fore);}
      List<int> picked=new List<int>();
      if(fore!=IntPtr.Zero)for(int i=0;i<advancedRules.Length;i++)if(ScopeMatches(advancedRules[i].Scope,activeScope))picked.Add(i);
      string signature=String.Join(",",picked.ConvertAll(i=>i.ToString(CultureInfo.InvariantCulture)).ToArray());
      if(signature==advancedSignature)return;
      ClearAdvancedRegistration();advancedSignature=signature;
      var failures=new List<string>();
      foreach(int i in picked){
        var r=advancedRules[i];int id=AdvancedBase+i;
        if(RegisterHotKey(Handle,id,r.Gesture=="Press"?ShortcutHotkeyModifiers(r.Action,r.Modifiers):MOD_NOREPEAT|r.Modifiers,r.Key))advancedActive.Add(id,new ActiveGesture{Rule=r});
        else failures.Add(Describe(r.Key,r.Modifiers));
      }
      AdvancedRegistrationFailed=failures.Count>0;
      // A scope is a complete set. On collision release every registration in that scope.
      // Keep the signature to avoid re-registering every 50 ms; a new scope or explicit reapply can retry.
      if(AdvancedRegistrationFailed){ClearAdvancedRegistration();advancedSignature=signature;}
      AdvancedReport=String.Format("Advanced: {0} active, {1} unavailable",advancedActive.Count,failures.Count);
      if(AdvancedRegistrationFailed)AdvancedReport+="; scope paused: "+String.Join(", ",failures.ToArray());
    }
    static bool Held(uint key,uint mods){
      if(GetAsyncKeyState((int)key)>=0)return false;
      if((mods&1)!=0&&GetAsyncKeyState(18)>=0)return false;
      if((mods&2)!=0&&GetAsyncKeyState(17)>=0)return false;
      if((mods&4)!=0&&GetAsyncKeyState(16)>=0)return false;
      if((mods&8)!=0&&GetAsyncKeyState(91)>=0&&GetAsyncKeyState(92)>=0)return false;
      return true;
    }
    AdvancedRule pendingAction;
    IntPtr pendingTarget;
    long pendingAt;
    bool FreshAdvanced(){return Stopwatch.GetTimestamp()-advancedHeartbeat<Stopwatch.Frequency*3/2;}
    void QueueAdvanced(AdvancedRule rule,IntPtr hwnd){
      if(pendingAction!=null)return;
      pendingAction=rule;pendingTarget=hwnd;pendingAt=ClockMs();
    }
    void GestureTick(){
      if(!FreshAdvanced()){ClearAdvancedRegistration();return;}
      RefreshAdvanced();
      IntPtr fore=GetForegroundWindow();long now=ClockMs();
      foreach(var state in advancedActive.Values){
        if(state.Target!=fore){state.State=new GestureState();state.Target=IntPtr.Zero;continue;}
        if(state.State.Tick(state.Rule.Gesture,now,Held(state.Rule.Key,state.Rule.Modifiers)))QueueAdvanced(state.Rule,fore);
      }
      if(pendingAction!=null){
        if(pendingTarget!=fore||now-pendingAt>2000){pendingAction=null;return;}
        if(FunctionRowHook.ModifiersDown())return;
        var rule=pendingAction;pendingAction=null;
        try{RunAdvanced(rule);}catch(Exception e){AdvancedReport=e.Message;MessageBox.Show(e.Message,"LAYR");}
      }
    }
    static void SendText(string value){
      var list=new List<Input>();
      foreach(char c in value){
        Input down=new Input();down.Type=1;down.Data.Keyboard.Scan=c;down.Data.Keyboard.Flags=4;
        Input up=down;up.Data.Keyboard.Flags=6;list.Add(down);list.Add(up);
      }
      var inputs=list.ToArray();
      if(SendInput((uint)inputs.Length,inputs,Marshal.SizeOf(typeof(Input)))!=inputs.Length)throw new InvalidOperationException("Text input was blocked by Windows.");
    }
    static dynamic VerifiedDesktopApplication(){
      // Refuse to launch an application from the elevated LAYR process.
      // Use the existing non-elevated Explorer desktop shell, never Process.Start as fallback.
      uint pid;IntPtr desktop=GetShellWindow();GetWindowThreadProcessId(desktop,out pid);
      if(desktop==IntPtr.Zero||pid==0)throw new InvalidOperationException("Desktop shell unavailable.");
      using(Process p=Process.GetProcessById((int)pid))if(!String.Equals(p.ProcessName,"explorer",StringComparison.OrdinalIgnoreCase))throw new InvalidOperationException("Explorer desktop unavailable.");
      IntPtr process=OpenProcess(0x1000,false,pid),token=IntPtr.Zero;
      if(process==IntPtr.Zero)throw new InvalidOperationException("Cannot verify desktop shell.");
      try{
        int elevation,returned;
        if(!OpenProcessToken(process,8,out token)||!GetTokenInformation(token,20,out elevation,4,out returned)||elevation!=0)throw new InvalidOperationException("Desktop shell is elevated or unverifiable; launch refused.");
      }finally{if(token!=IntPtr.Zero)CloseHandle(token);CloseHandle(process);}
      dynamic shell=Activator.CreateInstance(Type.GetTypeFromProgID("Shell.Application"));
      dynamic windows=shell.Windows();object location=0,root=0;int shellHwnd=0;
      dynamic view=windows.FindWindowSW(ref location,ref root,8,out shellHwnd,1);
      if(view==null)throw new InvalidOperationException("Cannot obtain desktop shell.");
      uint actualPid;GetWindowThreadProcessId(new IntPtr(shellHwnd),out actualPid);
      if(actualPid!=pid)throw new InvalidOperationException("Desktop shell identity changed.");
      return view.Document.Application;
    }
    static void LaunchAsDesktopUser(string path){
      if(!ValidLaunchPath(path)||!File.Exists(path))throw new InvalidOperationException("Application file not found or invalid.");
      dynamic application=VerifiedDesktopApplication();
      application.ShellExecute(path,"",Path.GetDirectoryName(path),"open",1);
    }
    static void LaunchInstalledAppAsDesktopUser(string id){
      if(!ValidAppId(id))throw new InvalidOperationException("Invalid installed application identity.");
      dynamic application=VerifiedDesktopApplication();
      dynamic folder=application.NameSpace(AppsFolderName);
      if(folder==null)throw new InvalidOperationException("Windows AppsFolder unavailable.");
      // Resolve only an existing AppsFolder item; no arbitrary path, URL, or elevated fallback.
      dynamic match=null;
      try{match=folder.ParseName(id);}catch{}
      string actual=null;
      if(match!=null){try{actual=(string)match.Path;}catch{}}
      if(!String.Equals(actual,id,StringComparison.OrdinalIgnoreCase)){
        actual=null;int count=0;
        foreach(dynamic item in folder.Items()){
          if(++count>4096)break;
          string candidate=null;try{candidate=(string)item.Path;}catch{}
          if(String.Equals(candidate,id,StringComparison.OrdinalIgnoreCase)){actual=candidate;break;}
        }
      }
      if(!ValidAppId(actual)||!String.Equals(actual,id,StringComparison.OrdinalIgnoreCase))
        throw new InvalidOperationException("找不到已安裝的應用程式／Application not found. Please select it again.");
      application.ShellExecute(@"shell:AppsFolder\"+actual,"","","open",1);
    }
    void RunAdvanced(AdvancedRule r){
      if(r.Action=="Text"){SendText(r.Payload);return;}
      if(r.Action=="Launch"){LaunchAsDesktopUser(r.Payload);return;}
      if(r.Action=="LaunchApp"){LaunchInstalledAppAsDesktopUser(r.Payload);return;}
      if(r.Action=="Macro"){foreach(string step in r.Payload.Split(';'))RunAction(step);return;}
      RunAction(r.Action);
    }
    public static string LastCaptureError { get; private set; }
    public static string LastSavedPath { get; private set; }
    public HotkeyWindow() { CreateHandle(new CreateParams { Parent = new IntPtr(-3) });gestureTimer=new System.Windows.Forms.Timer();gestureTimer.Interval=50;gestureTimer.Tick+=delegate {GestureTick();}; }
    public static string Describe(uint key,uint mods) {
      string name=(key>=48&&key<=57)?((char)key).ToString():((Keys)key).ToString();
      return ((mods&2)!=0?"Ctrl + ":"")+((mods&1)!=0?"Alt + ":"")+((mods&4)!=0?"Shift + ":"")+((mods&8)!=0?"Win + ":"")+name;
    }
    public static bool AllowedAction(string action) {
      return Array.IndexOf(new[]{"Clipboard","Save","Snip","VolumeUp","VolumeDown","Mute","PlayPause","Previous","Next","Calculator","Explorer","Settings","Lock","BrightnessUp","BrightnessDown","BrightnessExternalUp","BrightnessExternalDown"},action)>=0;
    }
    public static bool AllowedKey(uint key,uint mods) {
      if(mods>15||key==123)return false; // F12 is reserved by Windows.
      if((key>=112&&key<=135)||key==45||key==36||key==35||key==33||key==34||key==19||key==145||(key>=166&&key<=183)||key==44)return true;
      // Ordinary typing keys may never be swallowed by a bare key or Shift-only binding.
      if((mods&11)==0)return false;
      if(((key>=48&&key<=57)||(key>=65&&key<=90))||(key>=96&&key<=111)||(key>=186&&key<=222))return true;
      return false;
    }
    public static string ValidateRules(ShortcutRule[] rules) {
      if(rules==null||rules.Length>16)return "最多 16 組快捷鍵。";
      var seen=new HashSet<uint>();
      foreach(var r in rules) {
        if(r==null||!AllowedKey(r.Key,r.Modifiers)||!AllowedAction(r.Action))return "無效或受保留的按鍵／功能。單鍵僅允許功能鍵、導覽鍵或多媒體鍵。";
        if(!seen.Add((r.Modifiers<<16)|r.Key))return "快捷鍵重複："+Describe(r.Key,r.Modifiers);
      }
      return null;
    }
    public bool ActivateRules(ShortcutRule[] rules) {
      Stop();LastReport="";FailureCount=0;
      string invalid=ValidateRules(rules);
      if(invalid!=null){LastReport=invalid;return false;}
      int id=0x4B60;
      var bad=new List<string>();
      bool pairSave=false,pairClipboard=false,pairSnip=false;
      foreach(var r in rules){
        if(r.Key==45&&r.Modifiers==8&&r.Action=="Save")pairSave=true;
        if(r.Key==45&&r.Modifiers==0&&r.Action=="Clipboard")pairClipboard=true;
        if(r.Key==45&&r.Modifiers==0&&r.Action=="Snip")pairSnip=true;
      }
      if(pairSave){
        screenshotHook=new FunctionRowHook(new FunctionRowRule[0],Handle,screenshotGeneration,false,true,pairClipboard,pairSnip);
        if(screenshotHook.StartOK()){screenshotCount=(pairClipboard||pairSnip)?2:1;screenshotHook.Beat();}
        else {StopScreenshotPair();} // Native registration remains a best-effort fallback.
      }
      foreach(var r in rules) {
        if(screenshotHook!=null&&r.Key==45&&((r.Modifiers==8&&r.Action=="Save")||(pairClipboard&&r.Modifiers==0&&r.Action=="Clipboard")||(pairSnip&&r.Modifiers==0&&r.Action=="Snip")))continue;
        if(RegisterHotKey(Handle,id,ShortcutHotkeyModifiers(r.Action,r.Modifiers),r.Key))active.Add(id,new ShortcutRule{Key=r.Key,Modifiers=r.Modifiers,Action=r.Action});
        else bad.Add(Describe(r.Key,r.Modifiers)+"（"+Marshal.GetLastWin32Error().ToString()+"）");
        id++;
      }
      FailureCount=bad.Count;
      LastReport=bad.Count==0?("已啟用 "+ActiveCount+" 組快捷鍵"):"已啟用 "+ActiveCount+" 組；無法註冊："+String.Join("、",bad.ToArray());
      if(pairSave)LastReport+=screenshotHook!=null?"；Ins 截圖組合已啟用":"；Ins 專用辨識不可用，已改用一般熱鍵註冊";
      return bad.Count==0;
    }
    void StopScreenshotPair(){
      unchecked{screenshotGeneration++;}
      if(screenshotHook!=null){screenshotHook.Dispose();screenshotHook=null;}
      screenshotCount=0;
    }
    public void Stop() {
      System.Threading.Interlocked.Increment(ref brightnessGeneration);
      brightnessEndpoint=null;brightnessRepeats.Clear();lastRelativeEndpoint=null;lastRelativeIntent=null;brightnessBlockedUntil=0;HideBrightnessOverlay();
      CancelSnippingTool();StopScreenshotPair();StopFunctionRows();StopFunctionProbe();StopAdvanced();
      foreach(int id in active.Keys)UnregisterHotKey(Handle,id);
      active.Clear();
    }
    static void AppCommand(int command) {
      IntPtr hwnd=GetForegroundWindow(), result;
      if(hwnd==IntPtr.Zero||SendMessageTimeout(hwnd,0x0319,hwnd,new IntPtr(command<<16),2,350,out result)==IntPtr.Zero)
        throw new InvalidOperationException("目前應用程式沒有回應多媒體指令。");
    }
    // Brightness actions are requested explicitly. Keep native IO off the UI thread,
    // never make an arbitrary multi-monitor DDC write, and never retry after an uncertain write.
    const int BrightUnavailable=0,BrightApplied=1,BrightFailed=2,BrightLimit=3,BrightAmbiguous=4,BrightCancelled=5,BrightPending=6;
    const int WM_BRIGHTNESS_RESULT=0x8044;
    int brightnessGeneration,brightnessBusy;
    bool brightnessWasSlider;
    int lastBrightnessWarning=-1;
    long lastBrightnessWarningAt;
    readonly Stopwatch brightnessNoticeClock=Stopwatch.StartNew();
    Rectangle brightnessArea;
    sealed class BrightnessEndpoint {internal string WmiId,Display,Description;internal IntPtr Monitor;internal long Confirmed,Minimum,Maximum;}
    readonly BrightnessRepeatBuffer brightnessRepeats=new BrightnessRepeatBuffer();
    BrightnessIntent brightnessInFlight,lastRelativeIntent;
    BrightnessEndpoint lastRelativeEndpoint;
    long lastRelativeAt,brightnessBlockedUntil;
    public static bool BrightnessReadbackMatches(long target,long actual,long second){return target==actual&&target==second;}
    public static bool BrightnessBaselineMatches(long previous,long current,long min,long max,long previousMin,long previousMax){return current==previous&&min==previousMin&&max==previousMax&&current>=min&&current<=max;}
    BrightnessEndpoint brightnessEndpoint;
    volatile BrightnessEndpoint completionEndpoint;
    static BrightnessOverlay brightnessOverlay;
    [DllImport("user32.dll",SetLastError=true)] static extern bool PostMessage(IntPtr hwnd,uint msg,IntPtr wparam,IntPtr lparam);
    [StructLayout(LayoutKind.Sequential)] struct BrightnessPoint {public int X,Y;}
    [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)] struct PhysicalMonitor {
      public IntPtr Handle;
      [MarshalAs(UnmanagedType.ByValTStr,SizeConst=128)] public string Description;
    }
    [DllImport("user32.dll")] static extern IntPtr MonitorFromPoint(BrightnessPoint point,uint flags);
    [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)] struct BrightnessMonitorInfo {
      public uint Size;
      public int Left,Top,Right,Bottom,WorkLeft,WorkTop,WorkRight,WorkBottom;
      public uint Flags;
      [MarshalAs(UnmanagedType.ByValTStr,SizeConst=32)] public string Device;
    }
    [DllImport("user32.dll",CharSet=CharSet.Unicode,EntryPoint="GetMonitorInfoW")] static extern bool GetBrightnessMonitorInfo(IntPtr monitor,ref BrightnessMonitorInfo info);
    static string BrightnessDisplayName(IntPtr monitor){
      try{var info=new BrightnessMonitorInfo();info.Size=(uint)Marshal.SizeOf(typeof(BrightnessMonitorInfo));return GetBrightnessMonitorInfo(monitor,ref info)?info.Device:null;}catch{return null;}
    }
    [DllImport("dxva2.dll",SetLastError=true)] static extern bool GetNumberOfPhysicalMonitorsFromHMONITOR(IntPtr monitor,out uint count);
    [DllImport("dxva2.dll",SetLastError=true)] static extern bool GetPhysicalMonitorsFromHMONITOR(IntPtr monitor,uint count,[Out] PhysicalMonitor[] physical);
    [DllImport("dxva2.dll",SetLastError=true)] static extern bool DestroyPhysicalMonitor(IntPtr physical);
    [DllImport("dxva2.dll",SetLastError=true)] static extern bool GetMonitorCapabilities(IntPtr physical,out uint capabilities,out uint temperatures);
    [DllImport("dxva2.dll",SetLastError=true)] static extern bool GetMonitorBrightness(IntPtr physical,out uint minimum,out uint current,out uint maximum);
    [DllImport("dxva2.dll",SetLastError=true)] static extern bool SetMonitorBrightness(IntPtr physical,uint brightness);
    public static uint BrightnessStep(uint min,uint current,uint max,int delta){
      if(min>=max||current<min||current>max||delta==0)return current;
      long range=(long)max-min;
      long step=Math.Max(1,(range*Math.Min(100,Math.Abs((long)delta))+99)/100);
      // Do not write zero on an unknown DDC range: preserve an observable image.
      long floor=min==0?Math.Min((long)max,Math.Max(1,(range+19)/20)):min;
      // A down gesture must never increase a display that is already below the safe floor.
      if(delta<0&&current<=floor)return current;
      return (uint)Math.Max(delta<0?floor:min,Math.Min((long)max,(long)current+(delta>0?step:-step)));
    }
    public static uint BrightnessTarget(uint min,uint max,int target){
      if(min>=max)return min;
      long range=(long)max-min;
      long floor=min==0?Math.Min((long)max,Math.Max(1,(range+19)/20)):min;
      long value=min+(range*Math.Max(5,Math.Min(100,target))+50)/100;
      return (uint)Math.Max(floor,Math.Min((long)max,value));
    }
    public static int ChooseWmiTarget(int current,int target,byte[] advertised){
      target=Math.Max(5,Math.Min(100,target));
      if(advertised==null||advertised.Length==0)return target;
      int best=current,distance=Int32.MaxValue;
      foreach(byte level in advertised){
        if(level<5||level>100)continue;
        int d=Math.Abs(level-target);
        if(d<distance||(d==distance&&Math.Abs(level-current)<Math.Abs(best-current))){best=level;distance=d;}
      }
      return best;
    }
    public static bool BrightnessFallbackAllowed(int wmiResult,int logicalScreens,bool explicitExternal){
      return wmiResult==BrightUnavailable&&(explicitExternal||logicalScreens==1);
    }
    public static bool PlainFunctionFallbackAllowed(uint plain,uint mods,bool plainCommand,bool otherCommand,bool probeOk,bool editing){
      return plain>=112&&plain<=122&&mods==0&&!plainCommand&&otherCommand&&probeOk&&!editing;
    }
    public static int BrightnessPercentage(uint min,uint current,uint max){
      if(min>=max||current<min||current>max)return -1;
      if(current==max)return 100;if(current==min)return 0;
      return Math.Max(1,Math.Min(99,(int)Math.Round(((long)current-min)*100.0/((long)max-min),MidpointRounding.AwayFromZero)));
    }
    public static int PackBrightnessResult(int status,int percent){return (status&255)|((percent>=0&&percent<=100?percent+1:0)<<8);}
    public static int BrightnessResultPercent(int packed){int p=(packed>>8)&255;return p>=1&&p<=101?p-1:-1;}
    // WMI exposes the supported levels. Never send a value between advertised
    // levels, and never brighten in response to a down gesture.
    public static int ChooseWmiLevel(int current,int delta,byte[] advertised){
      if(current<0||current>100||delta==0)return current;
      if(delta<0&&current<=5)return current;
      int target=Math.Max(5,Math.Min(100,current+delta));
      if(advertised==null||advertised.Length==0)return target;
      int best=current,bestDistance=Int32.MaxValue;
      foreach(byte level in advertised){
        if(level<5||level>100||(delta>0?level<=current:level>=current))continue;
        int distance=Math.Abs(level-target);
        if(distance<bestDistance||(distance==bestDistance&&Math.Abs(level-current)<Math.Abs(best-current))){
          best=level;bestDistance=distance;
        }
      }
      return best;
    }
    public static bool BrightnessDirectionChanged(long before,long actual,int delta){
      return delta>0?actual>before:delta<0&&actual<before;
    }
    public static int BrightnessWriteOutcome(bool accepted,bool confirmed){
      return confirmed?BrightApplied:accepted?BrightPending:BrightFailed;
    }
    public static bool BrightnessWarningDue(int current,int previous,long ageMs){
      return current!=previous||ageMs>=12000;
    }
    sealed class WmiPanel {internal string Id;internal int Current;internal byte[] Levels;}
    static ManagementObjectSearcher BrightnessQuery(ManagementScope scope,string query,int timeout){
      var options=new System.Management.EnumerationOptions();options.Timeout=TimeSpan.FromMilliseconds(timeout);
      return new ManagementObjectSearcher(scope,new ObjectQuery(query),options);
    }
    static int ReadWmiPanel(ManagementScope scope,string id){
      using(var query=BrightnessQuery(scope,"SELECT * FROM WmiMonitorBrightness WHERE Active=TRUE",700))
      using(var results=query.Get())foreach(ManagementObject monitor in results)using(monitor){
        if(String.Equals(id,Convert.ToString(monitor["InstanceName"]),StringComparison.OrdinalIgnoreCase)){
          object raw=monitor["CurrentBrightness"];int value=raw==null?-1:Convert.ToInt32(raw);
          return value>=0&&value<=100?value:-1;
        }
      }
      return -1;
    }
    static int TryWmiBrightness(int amount,BrightnessEndpoint expected,bool absolute,Func<bool> activeRequest,out int percent,out BrightnessEndpoint selected){
      percent=-1;selected=null;bool attempted=false,accepted=false;
      try{
        var scope=new ManagementScope(@"root\WMI");
        var panels=new List<WmiPanel>();
        using(var query=BrightnessQuery(scope,"SELECT * FROM WmiMonitorBrightness WHERE Active=TRUE",2000))
        using(var results=query.Get())foreach(ManagementObject monitor in results)using(monitor){
          string id=Convert.ToString(monitor["InstanceName"]);object raw=monitor["CurrentBrightness"];
          if(String.IsNullOrEmpty(id)||raw==null)continue;
          int current=Convert.ToInt32(raw);if(current<0||current>100)continue;
          byte[] levels=null;try{levels=monitor["Level"] as byte[];}catch{}
          panels.Add(new WmiPanel{Id=id,Current=current,Levels=levels});
        }
        if(panels.Count==0)return BrightUnavailable;
        if(panels.Count!=1)return BrightAmbiguous; // do not change two built-in panels arbitrarily
        WmiPanel panel=panels[0];
        if(expected!=null&&!String.Equals(expected.WmiId,panel.Id,StringComparison.OrdinalIgnoreCase))return BrightUnavailable;
        int value=-1;
        // Ensure exactly one matching endpoint before the single write.
        ManagementObject target=null;int matches=0;
        try{
          using(var methods=BrightnessQuery(scope,"SELECT * FROM WmiMonitorBrightnessMethods WHERE Active=TRUE",2000))
          using(var endpoints=methods.Get())foreach(ManagementObject endpoint in endpoints){
            if(String.Equals(panel.Id,Convert.ToString(endpoint["InstanceName"]),StringComparison.OrdinalIgnoreCase)){
              matches++;
              if(target==null)target=endpoint;else endpoint.Dispose();
            }else endpoint.Dispose();
          }
          if(matches!=1)return matches==0?BrightUnavailable:BrightAmbiguous;
          if(!activeRequest())return BrightCancelled;
          // Query the panel immediately before a write. During a burst refuse
          // stale/regressing readbacks rather than calculating from an old level.
          int fresh=-1,previousRead=panel.Current;
          foreach(int delay in new[]{0,100,180}){
            if(delay>0)System.Threading.Thread.Sleep(delay);
            if(!activeRequest())return BrightCancelled;
            int read=-1;try{read=ReadWmiPanel(scope,panel.Id);}catch{}
            if(read>=0&&(absolute||(expected!=null?BrightnessBaselineMatches(expected.Confirmed,read,0,100,expected.Minimum,expected.Maximum):read==previousRead))){
              fresh=read;break;
            }
            previousRead=read;
          }
          if(fresh<0)return BrightFailed;
          panel.Current=fresh;
          value=absolute?ChooseWmiTarget(fresh,amount,panel.Levels):ChooseWmiLevel(fresh,amount,panel.Levels);
          selected=new BrightnessEndpoint{WmiId=panel.Id,Minimum=0,Maximum=100};
          if(value==fresh){
            System.Threading.Thread.Sleep(100);
            if(!activeRequest())return BrightCancelled;
            int limitRead=-1;try{limitRead=ReadWmiPanel(scope,panel.Id);}catch{}
            if(!BrightnessReadbackMatches(value,fresh,limitRead))return BrightFailed;
            percent=fresh;selected.Confirmed=fresh;return BrightLimit;
          }
          if(!activeRequest())return BrightCancelled;
          using(var args=target.GetMethodParameters("WmiSetBrightness")){
            args["Timeout"]=(uint)0;args["Brightness"]=(byte)value;
            attempted=true;
            try{
              using(var result=target.InvokeMethod("WmiSetBrightness",args,new InvokeMethodOptions(null,TimeSpan.FromSeconds(3)))){
                accepted=result!=null&&result["ReturnValue"]!=null&&Convert.ToUInt32(result["ReturnValue"])==0;
              }
            }catch{} // even if the provider reports failure, it may have applied the single write
          }
        }finally{if(target!=null)target.Dispose();}
        // Read the SAME active panel afresh; no second write and no provider switch.
        var elapsed=Stopwatch.StartNew();
        long prior=-1;
        foreach(int delay in new[]{0,120,180,250,350}){
          if(!activeRequest())return BrightCancelled;
          if(elapsed.ElapsedMilliseconds>1600)break;
          if(delay>0)System.Threading.Thread.Sleep(delay);
          if(!activeRequest())return BrightCancelled;
          try{
            int after=ReadWmiPanel(scope,panel.Id);
            if(BrightnessReadbackMatches(value,after,prior)){percent=after;selected.Confirmed=after;return BrightApplied;}
            prior=after;
          }catch{prior=-1;}
        }
        return BrightnessWriteOutcome(accepted,false);
      }catch{return attempted?BrightnessWriteOutcome(accepted,false):BrightUnavailable;}
    }
    static int TryDdcBrightness(IntPtr logicalMonitor,int amount,BrightnessEndpoint expected,bool absolute,Func<bool> activeRequest,out int percent,out BrightnessEndpoint selected){
      percent=-1;selected=null;
      if(logicalMonitor==IntPtr.Zero)return BrightUnavailable;
      PhysicalMonitor[] physical=new PhysicalMonitor[1];bool attempted=false,accepted=false;
      try{
        uint count,capabilities,temperatures,min,current,max;
        if(!GetNumberOfPhysicalMonitorsFromHMONITOR(logicalMonitor,out count)||count!=1)return count>1?BrightAmbiguous:BrightUnavailable;
        if(!GetPhysicalMonitorsFromHMONITOR(logicalMonitor,1,physical)||physical[0].Handle==IntPtr.Zero)return BrightUnavailable;
        IntPtr handle=physical[0].Handle;
        string display=BrightnessDisplayName(logicalMonitor),description=physical[0].Description;
        if(expected!=null&&(!String.Equals(expected.Display,display,StringComparison.OrdinalIgnoreCase)||!String.Equals(expected.Description,description,StringComparison.Ordinal)))return BrightUnavailable;
        if(!GetMonitorCapabilities(handle,out capabilities,out temperatures)||(capabilities&2)==0)return BrightUnavailable;
        if(!GetMonitorBrightness(handle,out min,out current,out max)||min>=max||current<min||current>max)return BrightUnavailable;
        if(!absolute&&expected!=null&&!BrightnessBaselineMatches(expected.Confirmed,current,min,max,expected.Minimum,expected.Maximum)){
          bool matched=false;
          foreach(int delay in new[]{100,180}){
            System.Threading.Thread.Sleep(delay);if(!activeRequest())return BrightCancelled;
            if(GetMonitorBrightness(handle,out min,out current,out max)&&BrightnessBaselineMatches(expected.Confirmed,current,min,max,expected.Minimum,expected.Maximum)){matched=true;break;}
          }
          if(!matched)return BrightFailed;
        }
        if(!absolute&&expected==null){
          uint stableMin,stableCurrent,stableMax;
          if(!activeRequest())return BrightCancelled;
          if(!GetMonitorBrightness(handle,out stableMin,out stableCurrent,out stableMax)||!BrightnessBaselineMatches(current,stableCurrent,stableMin,stableMax,min,max))return BrightFailed;
        }
        uint next=absolute?BrightnessTarget(min,max,amount):BrightnessStep(min,current,max,amount);
        if(!String.IsNullOrEmpty(display)&&!String.IsNullOrEmpty(description))selected=new BrightnessEndpoint{Monitor=logicalMonitor,Display=display,Description=description,Minimum=min,Maximum=max};
        if(next==current){
          System.Threading.Thread.Sleep(100);if(!activeRequest())return BrightCancelled;
          uint readMin,readCurrent,readMax;
          if(!GetMonitorBrightness(handle,out readMin,out readCurrent,out readMax)||readMin!=min||readMax!=max||!BrightnessReadbackMatches(next,current,readCurrent))return BrightFailed;
          percent=BrightnessPercentage(min,current,max);if(selected!=null)selected.Confirmed=current;return BrightLimit;
        }
        if(!activeRequest())return BrightCancelled;
        attempted=true;
        try{accepted=SetMonitorBrightness(handle,next);}catch{}
        var elapsed=Stopwatch.StartNew();
        long prior=-1;
        foreach(int delay in new[]{0,120,180,250,350}){
          if(!activeRequest())return BrightCancelled;
          if(elapsed.ElapsedMilliseconds>1600)break;
          if(delay>0)System.Threading.Thread.Sleep(delay);
          if(!activeRequest())return BrightCancelled;
          uint afterMin,after,afterMax;
          try{
            if(GetMonitorBrightness(handle,out afterMin,out after,out afterMax)&&afterMin==min&&afterMax==max&&after>=min&&after<=max){
              if(BrightnessReadbackMatches(next,after,prior)){percent=BrightnessPercentage(min,after,max);if(selected!=null)selected.Confirmed=after;return BrightApplied;}
              prior=after;
            }else prior=-1;
          }catch{prior=-1;}
        }
        return BrightnessWriteOutcome(accepted,false);
      }catch{return attempted?BrightnessWriteOutcome(accepted,false):BrightUnavailable;}
      finally{if(physical[0].Handle!=IntPtr.Zero){try{DestroyPhysicalMonitor(physical[0].Handle);}catch{}}}
    }
    BrightnessIntent CaptureBrightnessIntent(int delta,bool externalOnly){
      IntPtr monitor=IntPtr.Zero;int screens=0;Rectangle area=Rectangle.Empty;string display=null;
      try{screens=Screen.AllScreens.Length;var p=Cursor.Position;area=BrightnessWorkArea();monitor=MonitorFromPoint(new BrightnessPoint{X=p.X,Y=p.Y},0);display=BrightnessDisplayName(monitor);}catch{}
      return new BrightnessIntent(delta,externalOnly,monitor,display,screens,area,brightnessNoticeClock.ElapsedMilliseconds);
    }
    void ChangeBrightness(int delta,bool externalOnly=false){
      if(brightnessNoticeClock.ElapsedMilliseconds<brightnessBlockedUntil)return;
      var intent=CaptureBrightnessIntent(delta,externalOnly);
      if(brightnessOverlay!=null&&!brightnessOverlay.IsDisposed&&(brightnessOverlay.SliderAvailable||brightnessOverlay.SliderPending||brightnessOverlay.SliderDragging))brightnessOverlay.SetAdjustmentHandler(null);
      if(System.Threading.Volatile.Read(ref brightnessBusy)!=0){brightnessRepeats.Offer(intent);if(brightnessOverlay!=null&&!brightnessOverlay.IsDisposed)brightnessOverlay.KeepAliveForKeyRepeat();return;}
      brightnessRepeats.Clear();
      StartRelativeBrightness(intent);
    }
    void StartRelativeBrightness(BrightnessIntent intent){
      if(intent==null)return;
      long now=brightnessNoticeClock.ElapsedMilliseconds;
      BrightnessEndpoint guard=lastRelativeIntent!=null&&lastRelativeIntent.SameTarget(intent)&&now-lastRelativeAt<=1800?lastRelativeEndpoint:null;
      StartBrightness(intent.Delta,intent.External,guard,false,intent);
    }
    bool ChangeBrightnessAbsolute(int target){
      var endpoint=brightnessEndpoint;
      if(endpoint==null||brightnessRepeats.HasPending||brightnessNoticeClock.ElapsedMilliseconds<brightnessBlockedUntil)return false;
      lastRelativeEndpoint=null;lastRelativeIntent=null;
      return StartBrightness(target,false,endpoint,true,null);
    }
    bool StartBrightness(int amount,bool externalOnly,BrightnessEndpoint expected,bool absolute,BrightnessIntent intent){
      if(System.Threading.Interlocked.CompareExchange(ref brightnessBusy,1,0)!=0)return false;
      brightnessWasSlider=absolute;brightnessInFlight=intent;
      brightnessEndpoint=null;
      if(!absolute&&brightnessOverlay!=null&&!brightnessOverlay.IsDisposed)brightnessOverlay.SetAdjustmentHandler(null);
      int generation=System.Threading.Volatile.Read(ref brightnessGeneration);
      IntPtr target=Handle, monitor=expected!=null?expected.Monitor:intent!=null?intent.Monitor:IntPtr.Zero;
      int logicalScreens=intent!=null?intent.Screens:0;
      if(intent!=null)brightnessArea=intent.Area;
      bool queued=System.Threading.ThreadPool.QueueUserWorkItem(delegate(object unused){
        Func<bool> activeRequest=delegate{return System.Threading.Volatile.Read(ref brightnessGeneration)==generation;};
        int result=BrightCancelled,percent=-1;
        bool posted=false;BrightnessEndpoint selected=null;
        try{
          if(activeRequest()){
            result=BrightUnavailable;
            // Relative bursts and absolute slider gestures stay on the confirmed endpoint.
            if(expected!=null){
              if(expected.WmiId!=null)result=TryWmiBrightness(amount,expected,absolute,activeRequest,out percent,out selected);
              else if(!String.IsNullOrEmpty(expected.Display)&&String.Equals(expected.Display,BrightnessDisplayName(monitor),StringComparison.OrdinalIgnoreCase))result=TryDdcBrightness(monitor,amount,expected,absolute,activeRequest,out percent,out selected);
            }else{
              if(!externalOnly)result=TryWmiBrightness(amount,null,false,activeRequest,out percent,out selected);
              if(activeRequest()&&BrightnessFallbackAllowed(result,logicalScreens,externalOnly)){
                // A queued adjustment must not migrate to another screen after topology changes.
                if(intent!=null&&Screen.AllScreens.Length==logicalScreens&&!String.IsNullOrEmpty(intent.Display)&&String.Equals(intent.Display,BrightnessDisplayName(monitor),StringComparison.OrdinalIgnoreCase))
                  result=TryDdcBrightness(monitor,amount,null,false,activeRequest,out percent,out selected);
              }else if(result==BrightUnavailable&&logicalScreens>1)result=BrightAmbiguous;
            }
          }
        }catch{result=BrightFailed;percent=-1;selected=null;}
        finally{
          if(!activeRequest()){result=BrightCancelled;percent=-1;selected=null;}
          completionEndpoint=(result==BrightApplied||result==BrightLimit)&&percent>=0?selected:null;
          // Even cancelled workers release the single-flight slot on the UI
          // thread. Old generations cannot publish results or restore a queue.
          try{posted=PostMessage(target,WM_BRIGHTNESS_RESULT,new IntPtr(PackBrightnessResult(result,percent)),new IntPtr(generation));}catch{}
          if(!posted)System.Threading.Interlocked.Exchange(ref brightnessBusy,0);
        }
      });
      if(!queued)System.Threading.Interlocked.Exchange(ref brightnessBusy,0);
      return queued;
    }
    static Rectangle BrightnessWorkArea(){
      Rectangle area=GlassPixelGeometry.CursorWorkArea();
      return area.Width>0?area:Screen.FromPoint(Cursor.Position).WorkingArea;
    }
    public static GlassOptions BrightnessGlassOptions=GlassOptions.Default;
    static void HideBrightnessOverlay(){if(brightnessOverlay!=null&&!brightnessOverlay.IsDisposed){try{bool wasVisible=brightnessOverlay.Visible;brightnessOverlay.Dismiss();if(wasVisible)DwmFlush();}catch{}}}
    public static void EndBrightnessPreview(){HideBrightnessOverlay();}
    public static void UpdateBrightnessPreviewAppearance(int panel,int track,int radius,int style,int icon,int seconds){
      if(brightnessOverlay!=null&&!brightnessOverlay.IsDisposed)brightnessOverlay.PreviewAppearance(panel,track,radius,style,icon,seconds);
    }
    public static void UpdateBrightnessPreviewPanel(int height){
      if(brightnessOverlay!=null&&!brightnessOverlay.IsDisposed)brightnessOverlay.PreviewPanelHeight(height);
    }
    public static void UpdateBrightnessPreviewTrack(int height){
      if(brightnessOverlay!=null&&!brightnessOverlay.IsDisposed)brightnessOverlay.PreviewTrackHeight(height);
    }
    public static string BrightnessMaterialMode{get{return brightnessOverlay==null||brightnessOverlay.IsDisposed?"not-previewed":brightnessOverlay.MaterialMode;}}
    public static string BrightnessMaterialReason{get{return brightnessOverlay==null||brightnessOverlay.IsDisposed?"not-previewed":brightnessOverlay.MaterialReason;}}
    public static void DemoBrightnessGlass(GlassOptions options){
      try{
        if(brightnessOverlay==null||brightnessOverlay.IsDisposed)brightnessOverlay=BrightnessOverlay.CreatePixelAware();
        HideBrightnessOverlay();brightnessOverlay.SetGlassOptions(options);
        brightnessOverlay.DemoOptics(BrightnessWorkArea());
      }catch{}
    }
    public static void PreviewBrightnessGlass(GlassOptions options){
      try{
        if(brightnessOverlay==null||brightnessOverlay.IsDisposed)brightnessOverlay=BrightnessOverlay.CreatePixelAware();
        HideBrightnessOverlay();brightnessOverlay.SetGlassOptions(options);
        brightnessOverlay.Preview(BrightnessWorkArea());
      }catch{}
    }
    void ShowBrightnessResult(int packed){
      int result=packed&255;
      if(result==BrightCancelled)return;
      if(result==BrightApplied||result==BrightLimit||result==BrightPending){
        if(result!=BrightPending)lastBrightnessWarning=-1;
        try{
          if(brightnessOverlay==null||brightnessOverlay.IsDisposed)brightnessOverlay=BrightnessOverlay.CreatePixelAware();
          Rectangle area=brightnessArea.Width>0?brightnessArea:BrightnessWorkArea();
          brightnessOverlay.SetGlassOptions(BrightnessGlassOptions);
          if(result==BrightPending)brightnessOverlay.PresentUnconfirmed(area);
          else{
            brightnessOverlay.Present(BrightnessResultPercent(packed),result==BrightLimit,area);
            if(brightnessEndpoint!=null)brightnessOverlay.SetAdjustmentHandler(ChangeBrightnessAbsolute);
          }
        }catch{}
        return;
      }
      HideBrightnessOverlay();
      long now=brightnessNoticeClock.ElapsedMilliseconds;
      if(!BrightnessWarningDue(result,lastBrightnessWarning,now-lastBrightnessWarningAt))return;
      lastBrightnessWarning=result;lastBrightnessWarningAt=now;
      Action openDisplay=delegate{try{Process.Start("ms-settings:display");}catch{}};
      if(result==BrightAmbiguous){ShowDeviceFeedback("亮度","請選擇螢幕","有多個可能的亮度端點。外接螢幕可使用游標所在的亮度動作。",openDisplay,null);return;}
      if(result==BrightFailed){ShowDeviceFeedback("亮度","螢幕未確認亮度調整","請點通知開啟 Windows 顯示設定。若仍無法調光，請檢查顯示驅動或 DDC/CI。",openDisplay,null);return;}
      ShowDeviceFeedback("亮度","這個螢幕未提供亮度控制","點通知開啟顯示設定；外接螢幕請確認 DDC/CI 已開啟。",openDisplay,null);
    }
    void RunAction(string action) {
      string windows=Environment.GetFolderPath(Environment.SpecialFolder.Windows);
      switch(action) {
        case "Clipboard": if(!Capture())throw new InvalidOperationException(LastCaptureError);break;
        case "Save": if(!SaveCapture())throw new InvalidOperationException(LastCaptureError);break;
        case "Snip": QueueSnippingTool();break;
        case "VolumeUp": AppCommand(10);break;
        case "VolumeDown": AppCommand(9);break;
        case "Mute": AppCommand(8);break;
        case "PlayPause": AppCommand(14);break;
        case "Previous": AppCommand(12);break;
        case "Next": AppCommand(11);break;
        case "Calculator": Process.Start(Path.Combine(windows,"System32","calc.exe"));break;
        case "Explorer": Process.Start(Path.Combine(windows,"explorer.exe"));break;
        case "Settings": Process.Start("ms-settings:");break;
        case "BrightnessUp": ChangeBrightness(10);break;
        case "BrightnessDown": ChangeBrightness(-10);break;
        case "BrightnessExternalUp": ChangeBrightness(10,true);break;
        case "BrightnessExternalDown": ChangeBrightness(-10,true);break;
        case "Lock": if(!LockWorkStation())throw new InvalidOperationException("無法鎖定電腦。");break;
      }
    }
    public static string ScreenshotsFolder() {
      Guid folder=new Guid("B7BEDE81-DF94-4682-A7D8-57A52620B86F");
      IntPtr path=IntPtr.Zero;
      try {
        int result=SHGetKnownFolderPath(ref folder,0x8000,IntPtr.Zero,out path);
        if(result==0 && path!=IntPtr.Zero) {
          string value=Marshal.PtrToStringUni(path);
          if(!String.IsNullOrEmpty(value))return value;
        }
      } finally { if(path!=IntPtr.Zero)Marshal.FreeCoTaskMem(path); }
      string pictures=Environment.GetFolderPath(Environment.SpecialFolder.MyPictures);
      if(String.IsNullOrEmpty(pictures))throw new IOException("找不到 Windows 圖片資料夾。");
      return Path.Combine(pictures,"Screenshots");
    }
    // A custom destination is explicitly selected on this device. No fallback on errors,
    // UNC/device/relative paths, network drives, or junctions/symlinks in its ancestry.
    public static string CustomCaptureFolder="";
    public static string ValidateCustomCaptureFolder(string requested) {
      if(String.IsNullOrEmpty(requested))return "";
      if(requested.Length<4||requested.Length>240||!Char.IsLetter(requested[0])||requested[1]!=':'||requested[2]!='\\'||
         requested.IndexOf(':',2)>=0||requested.IndexOfAny(new char[]{'/', '"', '<', '>', '|', '*', '?'})>=0)
        throw new IOException("請選擇現有的本機資料夾，不支援網路、裝置或相對路徑。");
      foreach(string segment in requested.Substring(3).Split('\\')) {
        if(segment=="."||segment==".."||segment.EndsWith(".")||segment.EndsWith(" "))
          throw new IOException("資料夾路徑含有不支援的名稱。");
      }
      string full=Path.GetFullPath(requested).TrimEnd('\\');
      string root=Path.GetPathRoot(full);
      if(String.IsNullOrEmpty(root)||full.Length<=root.Length||!Directory.Exists(full))
        throw new IOException("指定的截圖資料夾不存在或已拔除。");
      DriveType kind=new DriveInfo(root).DriveType;
      if(kind!=DriveType.Fixed && kind!=DriveType.Removable)
        throw new IOException("只支援本機固定或卸除式磁碟。");
      for(DirectoryInfo entry=new DirectoryInfo(full);entry!=null;entry=entry.Parent) {
        if((entry.Attributes & FileAttributes.ReparsePoint)!=0)throw new IOException("不支援符號連結、接合點或其他重新解析路徑。");
      }
      return full;
    }
    public static string ConfiguredScreenshotsFolder() {
      return String.IsNullOrEmpty(CustomCaptureFolder)?ScreenshotsFolder():ValidateCustomCaptureFolder(CustomCaptureFolder);
    }
    public static string SaveConfiguredPng(Bitmap image) {
      bool useDefault=String.IsNullOrEmpty(CustomCaptureFolder);
      return SavePngCore(image,ConfiguredScreenshotsFolder(),useDefault);
    }
    // CreateNew prevents overwriting existing screenshots, including simultaneous captures.
    public static string SavePng(Bitmap image,string folder) {return SavePngCore(image,folder,true);}
    static string SavePngCore(Bitmap image,string folder,bool createFolder) {
      if(createFolder)Directory.CreateDirectory(folder);
      string prefix="Screenshot_"+DateTime.Now.ToString("yyyy-MM-dd_HH-mm-ss-fff",CultureInfo.InvariantCulture);
      for(int i=0;i<100;i++) {
        string path=Path.Combine(folder,prefix+(i==0?"":"_"+i.ToString(CultureInfo.InvariantCulture))+".png");
        FileStream stream;
        try { stream=new FileStream(path,FileMode.CreateNew,FileAccess.Write,FileShare.None); }
        catch(IOException) { if(File.Exists(path))continue;throw; }
        try { using(stream)image.Save(stream,ImageFormat.Png); }
        catch { try { File.Delete(path); } catch {} throw; }
        return path;
      }
      throw new IOException("無法建立唯一的截圖檔名。");
    }
    // Invoke the documented Windows Win+Shift+S shortcut, not an unsupported clipboard callback.
    // Wait until physical modifiers are released, then send only this fixed six-event sequence.
    static System.Windows.Forms.Timer snipTimer;
    static long snipRequested;
    static IntPtr snipTarget;
    static Input SnipKey(ushort vk,bool up){
      Input input=new Input();input.Type=1;input.Data.Keyboard.Vk=vk;
      input.Data.Keyboard.Flags=(up?2u:0u)|(vk==91?1u:0u);return input;
    }
    public static ushort[] NativeSnipKeys(){return new ushort[]{91,16,83,83,16,91};}
    static void CancelSnippingTool(){if(snipTimer!=null)snipTimer.Stop();snipTarget=IntPtr.Zero;}
    static void QueueSnippingTool(){
      HideCaptureFeedback();snipRequested=ClockMs();snipTarget=GetForegroundWindow();
      if(snipTimer==null){
        snipTimer=new System.Windows.Forms.Timer();snipTimer.Interval=40;
        snipTimer.Tick+=delegate{
          if(snipTarget==IntPtr.Zero||GetForegroundWindow()!=snipTarget||ClockMs()-snipRequested>1800){
            CancelSnippingTool();ShowDeviceFeedback("剪取工具","未啟動","請放開修飾鍵後重試。");return;
          }
          if(FunctionRowHook.ModifiersDown()||GetAsyncKeyState(83)<0||GetAsyncKeyState(45)<0)return;
          CancelSnippingTool();HideCaptureFeedback();
          try{
            var keys=NativeSnipKeys();
            var inputs=new Input[keys.Length];
            for(int i=0;i<keys.Length;i++)inputs[i]=SnipKey(keys[i],i>=3);
            uint sent=SendInput((uint)inputs.Length,inputs,Marshal.SizeOf(typeof(Input)));
            if(sent!=(uint)inputs.Length){
              // Release only the modifiers pressed by this attempted injection.
              if(sent>=3&&sent<4)SendInput(1,new[]{SnipKey(83,true)},Marshal.SizeOf(typeof(Input)));
              if(sent>=2&&sent<5)SendInput(1,new[]{SnipKey(16,true)},Marshal.SizeOf(typeof(Input)));
              if(sent>=1&&sent<6)SendInput(1,new[]{SnipKey(91,true)},Marshal.SizeOf(typeof(Input)));
              throw new InvalidOperationException("Windows 未接受剪取工具快捷鍵。");
            }
          }catch(Exception e){ShowDeviceFeedback("剪取工具","啟動未確認",e.Message);}
          // Native Snipping Tool handles capture, notification, editing and its automatic save setting.
        };
      }
      snipTimer.Start();
    }
    // Pass a WinRT shared-file token, never a URL/filePath supplied by a user or a remote location.
    // Clipboard captures remain in memory unless the user explicitly clicks Edit.
    public static string SnippingEditorUri(string token){
      if(String.IsNullOrWhiteSpace(token)||token.Length>2048)throw new ArgumentException("無效的剪取工具共用權杖。");
      return "ms-screensketch:edit?source=LAYR&isTemporary=true&sharedAccessToken="+Uri.EscapeDataString(token);
    }
    public static bool IsEditorCacheFile(string name){
      return !String.IsNullOrEmpty(name)&&System.Text.RegularExpressions.Regex.IsMatch(name,@"^LAYR-Editor-[0-9a-f]{32}\.png$",System.Text.RegularExpressions.RegexOptions.CultureInvariant);
    }
    static string SaveEditorImage(Bitmap image){
      string parent=Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
      if(String.IsNullOrEmpty(parent))throw new IOException("找不到本機使用者暫存位置。");
      parent=ValidateCustomCaptureFolder(parent);
      string folder=Path.Combine(parent,"LAYR-EditorCache");
      Directory.CreateDirectory(folder);
      folder=ValidateCustomCaptureFolder(folder);
      foreach(string path in Directory.GetFiles(folder,"LAYR-Editor-*.png")){
        try{if(IsEditorCacheFile(Path.GetFileName(path))&&(File.GetAttributes(path)&FileAttributes.ReparsePoint)==0&&File.GetLastWriteTimeUtc(path)<DateTime.UtcNow.AddDays(-1))File.Delete(path);}catch{}
      }
      string output=Path.Combine(folder,"LAYR-Editor-"+Guid.NewGuid().ToString("N")+".png");
      var stream=new FileStream(output,FileMode.CreateNew,FileAccess.Write,FileShare.None);
      try{using(stream)image.Save(stream,ImageFormat.Png);}
      catch{try{File.Delete(output);}catch{}throw;}
      return output;
    }
    static object AwaitWinRt(object operation,Type resultType){
      var assembly=System.Reflection.Assembly.Load("System.Runtime.WindowsRuntime, Version=4.0.0.0, Culture=neutral, PublicKeyToken=b77a5c561934e089");
      Type extensions=assembly.GetType("System.WindowsRuntimeSystemExtensions",true);
      foreach(var method in extensions.GetMethods()){
        var args=method.GetParameters();
        if(method.Name!="AsTask"||!method.IsGenericMethodDefinition||method.GetGenericArguments().Length!=1||args.Length!=1||args[0].ParameterType.Name!="IAsyncOperation`1")continue;
        var task=(System.Threading.Tasks.Task)method.MakeGenericMethod(resultType).Invoke(null,new[]{operation});
        if(!task.Wait(5000))throw new TimeoutException("剪取工具存取等待逾時。");
        return task.GetType().GetProperty("Result").GetValue(task,null);
      }
      throw new InvalidOperationException("Windows 共用檔案元件不可用。");
    }
    internal static void OpenCaptureEditor(Bitmap image,Action<string> completed){
      System.Threading.Tasks.Task.Factory.StartNew(delegate{
        string path=null,token=null,error=null;
        Type manager=null;
        try{
          path=SaveEditorImage(image);
          Type storage=Type.GetType("Windows.Storage.StorageFile, Windows.Storage, ContentType=WindowsRuntime",true);
          object operation=storage.GetMethod("GetFileFromPathAsync",new[]{typeof(string)}).Invoke(null,new object[]{path});
          object file=AwaitWinRt(operation,storage);
          manager=Type.GetType("Windows.ApplicationModel.DataTransfer.SharedStorageAccessManager, Windows.ApplicationModel.DataTransfer, ContentType=WindowsRuntime",true);
          token=(string)manager.GetMethod("AddFile",new[]{storage}).Invoke(null,new[]{file});
          var info=new ProcessStartInfo(SnippingEditorUri(token)){UseShellExecute=true};
          Process.Start(info);
        }catch(Exception e){
          error="無法開啟原生剪取工具："+e.GetBaseException().Message+"；原本的剪貼簿或 PNG 仍保留。";
          if(manager!=null&&!String.IsNullOrEmpty(token)){try{manager.GetMethod("RemoveFile",new[]{typeof(string)}).Invoke(null,new object[]{token});}catch{}}
          if(path!=null){try{File.Delete(path);}catch{}}
        }finally{image.Dispose();if(completed!=null)completed(error);}
      },System.Threading.CancellationToken.None,System.Threading.Tasks.TaskCreationOptions.None,System.Threading.Tasks.TaskScheduler.Default);
    }
    static Control feedbackOwner;
    [DllImport("dwmapi.dll")] static extern int DwmFlush();
    public static void ConfigureFeedback(Control ui,NotifyIcon tray){
      feedbackOwner=ui;SystemNotice.Configure(ui,tray);
    }
    static void HideCaptureFeedback(){
      HideBrightnessOverlay();
    }
    public static bool CaptureNoticesEnabled=true;
    public static bool ShouldNotify(bool success,bool enabled){return !success||enabled;}
    static void ShowCaptureFeedback(bool ok,bool save,Bitmap image){
      if(!ShouldNotify(ok,CaptureNoticesEnabled))return;
      Bitmap snapshot=null;
      try{
        // Keep bounded, ephemeral copies in memory for on-click editor handoff only.
        if(ok&&image!=null&&(long)image.Width*image.Height<=16000000L)try{snapshot=(Bitmap)image.Clone();}catch{}
        Bitmap owned=snapshot;string saved=ok&&save?LastSavedPath:null;
        Action edit=null,folder=null,cleanup=null;
        if(owned!=null){
          edit=delegate{OpenCaptureEditor((Bitmap)owned.Clone(),delegate(string error){
            if(!String.IsNullOrEmpty(error))PostFeedback(delegate{ShowDeviceFeedback("剪取工具","開啟編輯器未確認",error);});
          });};
          cleanup=delegate{owned.Dispose();};
        }
        if(!String.IsNullOrEmpty(saved))folder=delegate{
          string path=Path.GetDirectoryName(saved);if(Directory.Exists(path))Process.Start(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),"explorer.exe"),"\""+path+"\"");
        };
        if(edit==null)edit=folder;
        string title=ok?(save?"截圖已儲存":"已複製到剪貼簿"):"截圖失敗";
        string detail=ok?(owned!=null?"點通知開啟剪取工具"+(save?"，或開啟存檔資料夾。":"；也可按 Ctrl + V 貼上。"):(save?(saved??""):"可使用 Ctrl + V 貼上圖片")):(LastCaptureError??"");
        SystemNotice.Show(title,detail,edit,owned!=null?folder:null,owned!=null&&folder!=null?"開啟資料夾":null,cleanup,!ok);
      }catch{if(snapshot!=null)snapshot.Dispose();} // notification can never invalidate capture
    }
    public static bool ShowDeviceFeedback(string category,string title,string message){return ShowDeviceFeedback(category,title,message,null,null);}
    public static bool ShowDeviceFeedback(string category,string title,string message,Action open,Action recover){
      return SystemNotice.Show(title,message,open,recover,recover!=null?"恢復內建鍵盤":null,null,recover!=null);
    }
    static void PostFeedback(Action action){
      try{if(feedbackOwner!=null&&!feedbackOwner.IsDisposed&&feedbackOwner.IsHandleCreated)feedbackOwner.BeginInvoke(action);}catch{}
    }
    // Shared delivery path for actual screenshots and isolated synthetic-image tests.
    public static string DeliverCapture(Bitmap image,bool save,string folder) {
      if(save)return SavePng(image,folder);
      for(int i=0;;i++){
        try { Clipboard.SetImage(image);return null; }
        catch(ExternalException){if(i>=3)throw;System.Threading.Thread.Sleep(35);}
      }
    }
    public static bool Capture() { return CaptureCore(false); }
    public static bool SaveCapture() { return CaptureCore(true); }
    static bool CaptureCore(bool save) {
      HideCaptureFeedback();
      LastCaptureError="";
      if(save)LastSavedPath=null;
      Bitmap image=null;
      IntPtr previous=IntPtr.Zero;
      try {
        try {
          // Physical-pixel bounds, including monitors on the left or above the primary.
          previous=SetThreadDpiAwarenessContext(new IntPtr(-4));
          if(previous==IntPtr.Zero)previous=SetThreadDpiAwarenessContext(new IntPtr(-3));
          int x=GetSystemMetrics(76), y=GetSystemMetrics(77);
          int w=GetSystemMetrics(78), h=GetSystemMetrics(79);
          if(w<=0 || h<=0 || (long)w*h>100000000L)
            throw new InvalidOperationException("無法取得合理的完整螢幕尺寸。");
          image=new Bitmap(w,h,PixelFormat.Format32bppRgb);
          using(Graphics g=Graphics.FromImage(image)) {
            g.CopyFromScreen(x,y,0,0,new Size(w,h),CopyPixelOperation.SourceCopy);
          }
        } finally {
          if(previous!=IntPtr.Zero)SetThreadDpiAwarenessContext(previous);
        }
        // Only a user-triggered action captures the screen. No network transfer.
        string path=save?SaveConfiguredPng(image):DeliverCapture(image,false,null);
        if(save)LastSavedPath=path;
        ShowCaptureFeedback(true,save,image);
        return true;
      } catch(Exception e) {
        LastCaptureError=e.Message;
        ShowCaptureFeedback(false,save,null);
        return false;
      } finally {
        if(image!=null)image.Dispose();
      }
    }
    protected override void WndProc(ref Message m) {
      if(m.Msg==WM_BRIGHTNESS_RESULT){
        bool current=m.LParam.ToInt32()==brightnessGeneration;
        bool slider=brightnessWasSlider;
        var done=brightnessInFlight;brightnessInFlight=null;
        brightnessEndpoint=current?completionEndpoint:null;completionEndpoint=null;
        System.Threading.Interlocked.Exchange(ref brightnessBusy,0);
        if(!current){
          StartRelativeBrightness(brightnessRepeats.Take(brightnessNoticeClock.ElapsedMilliseconds));return;
        }
        int packed=m.WParam.ToInt32(),result=packed&255;
        bool confirmed=(result==BrightApplied||result==BrightLimit)&&BrightnessResultPercent(packed)>=0;
        if(confirmed&&done!=null&&brightnessEndpoint!=null){
          lastRelativeIntent=done;lastRelativeEndpoint=brightnessEndpoint;lastRelativeAt=brightnessNoticeClock.ElapsedMilliseconds;
        }else{lastRelativeIntent=null;lastRelativeEndpoint=null;}
        if(!confirmed||brightnessEndpoint==null)brightnessRepeats.Clear(); // never repeat an uncertain or unidentified write
        if(result==BrightPending||result==BrightFailed)brightnessBlockedUntil=brightnessNoticeClock.ElapsedMilliseconds+1500;
        var next=brightnessRepeats.Take(brightnessNoticeClock.ElapsedMilliseconds);
        if(slider&&next==null){
          if(brightnessOverlay==null||brightnessOverlay.IsDisposed||!brightnessOverlay.Visible||!brightnessOverlay.SliderPending){brightnessEndpoint=null;return;}
          if(confirmed&&brightnessEndpoint!=null){brightnessOverlay.CompleteSliderReadback(BrightnessResultPercent(packed));return;}
        }
        // Do not re-arm a drag callback between queued keyboard requests.
        ShowBrightnessResult(packed);
        if(next!=null)StartRelativeBrightness(next);
        return;
      }
      if(m.Msg==0x8043){
        if(screenshotHook!=null&&m.LParam.ToInt32()==screenshotGeneration&&unchecked((uint)(Environment.TickCount-GetMessageTime()))<1500){
          int action=m.WParam.ToInt32();
          if(action==1)Capture();
          else if(action==2)SaveCapture();
          else if(action==3)QueueSnippingTool();
        }
        return;
      }
      if(m.Msg==0x8042){
        if(probeHook!=null&&m.LParam.ToInt32()==probeGeneration){
          CaptureBox box=probePlain!=null&&probePlain.Focused?probePlain:probeReturn!=null&&probeReturn.Focused?probeReturn:null;
          if(box!=null){uint key=(uint)m.WParam.ToInt32();box.SetCapture(key,0);}
        }
        return;
      }
      if(m.Msg==0x8041) {
        if(fnHook!=null&&m.LParam.ToInt32()==fnGeneration&&!FunctionRowHook.ModifiersDown()&&unchecked((uint)(Environment.TickCount-GetMessageTime()))<1500) {
          uint key=(uint)m.WParam.ToInt32(), original;
          FunctionRowRule row;
          try{
            if(fnRows.TryGetValue(key,out row)){if(row.Action=="LaunchApp")LaunchInstalledAppAsDesktopUser(row.Payload);else RunAction(row.Action);}
            else if(fnReturns.TryGetValue(key,out original))SendFunction(original);
          }catch(Exception e){StopFunctionRows();LastReport="功能列反轉已停止："+e.Message;MessageBox.Show(LastReport,"LAYR 功能列");}
        }
        return;
      }
      ActiveGesture g;
      if(m.Msg==WM_HOTKEY&&advancedActive.TryGetValue(m.WParam.ToInt32(),out g)){
        long l=m.LParam.ToInt64();IntPtr fore=GetForegroundWindow();
        if(FreshAdvanced()&&unchecked((uint)(Environment.TickCount-GetMessageTime()))<1000&&fore!=IntPtr.Zero&&ScopeMatches(g.Rule.Scope,ForegroundExe(fore))&&((l>>16)&0xFFFF)==g.Rule.Key&&(l&15)==g.Rule.Modifiers){
          if(g.Target!=fore){g.State=new GestureState();g.Target=fore;}
          if(g.State.Press(g.Rule.Gesture,ClockMs()))QueueAdvanced(g.Rule,fore);
        }
        return;
      }
      ShortcutRule r;
      if(m.Msg==WM_HOTKEY && active.TryGetValue(m.WParam.ToInt32(),out r)) {
        long l=m.LParam.ToInt64();
        if(((l>>16)&0xFFFF)==r.Key && (l&15)==r.Modifiers&&(!IsBrightnessAction(r.Action)||unchecked((uint)(Environment.TickCount-GetMessageTime()))<1000)) {
          try{RunAction(r.Action);}catch(Exception e){MessageBox.Show(e.Message,"LAYR");}
        }
        return;
      }
      base.WndProc(ref m);
    }
    public void Dispose() { Stop();gestureTimer.Dispose();if(snipTimer!=null){snipTimer.Dispose();snipTimer=null;}if(brightnessOverlay!=null){brightnessOverlay.Dispose();brightnessOverlay=null;}SystemNotice.Shutdown();feedbackOwner=null;DestroyHandle(); }
  }
}
'@
  $script:shotHelper=New-Object KeySwitch21.HotkeyWindow
  [KeySwitch21.HotkeyWindow]::ConfigureFeedback($f,$tip)
  [KeySwitch21.HotkeyWindow]::CaptureNoticesEnabled=[bool]$script:cfg.CaptureNotices
  [KeySwitch21.HotkeyWindow]::BrightnessGlassOptions=Get-GlassOptions $script:cfg.BrightnessGlass
  [KeySwitch21.HotkeyWindow]::CustomCaptureFolder=if($script:cfg.CaptureFolder -is [string]){$script:cfg.CaptureFolder}else{'<invalid>'}
}catch{Log "Screenshot helper unavailable: $_"}
try{
  $script:deviceWatch=New-Object KeySwitch21.DeviceWatch
  if($script:deviceWatch.Registered){Log 'USB/keyboard device notifications registered'}
  else{Log 'Device notifications unavailable; safety polling remains active'}
}catch{Log "Device notification window unavailable: $_"}
$shotForm=New-Object Windows.Forms.Form
$shotForm.Text='LAYR | 快捷鍵管理'
$shotForm.ClientSize=New-Object Drawing.Size(700,510)
$shotForm.FormBorderStyle='FixedDialog'
$shotForm.MaximizeBox=$false;$shotForm.MinimizeBox=$false
$shotForm.StartPosition='CenterParent'
$shotForm.Font=$f.Font;$shotForm.BackColor=$f.BackColor;$shotForm.ForeColor=$f.ForeColor;$shotForm.AutoScaleMode='Dpi'
Enable-WindowFit $shotForm
function ShotLabel($text,$x,$y,$w,$h){
  $ctl=New-Object Windows.Forms.Label
  $ctl.Text=$text;$ctl.Location=New-Object Drawing.Point($x,$y);$ctl.Size=New-Object Drawing.Size($w,$h);$shotForm.Controls.Add($ctl);return $ctl
}
function ShotButton($text,$x,$y,$w,$h){
  $ctl=New-Object Windows.Forms.Button
  $ctl.Text=$text;$ctl.Location=New-Object Drawing.Point($x,$y);$ctl.Size=New-Object Drawing.Size($w,$h);Style-Button $ctl;$shotForm.Controls.Add($ctl);return $ctl
}
$shotTitle=ShotLabel '快捷鍵' 24 18 650 32
$shotTitle.Font=New-Object Drawing.Font('Microsoft JhengHei UI',17,[Drawing.FontStyle]::Bold)
$null=ShotLabel '可設定最多 16 組快捷鍵。Fn 組合須由鍵盤傳送可辨識的按鍵；無訊號或系統保留鍵無法重新指定。' 24 57 650 48
$shotList=New-Object Windows.Forms.ListBox
$shotList.Location=New-Object Drawing.Point(24,111);$shotList.Size=New-Object Drawing.Size(652,158)
$shotForm.Controls.Add($shotList)
$null=ShotLabel '按鍵／組合鍵' 24 279 250 23
$null=ShotLabel '執行功能' 322 279 350 23
$shotCapture=$null
if($script:shotHelper){$shotCapture=New-Object KeySwitch21.CaptureBox}
else{$shotCapture=New-Object Windows.Forms.TextBox;$shotCapture.Enabled=$false}
$shotCapture.Location=New-Object Drawing.Point(24,305);$shotCapture.Size=New-Object Drawing.Size(282,30);$shotForm.Controls.Add($shotCapture)
$shotAction=New-Object Windows.Forms.ComboBox
$shotAction.DropDownStyle='DropDownList';$shotAction.Location=New-Object Drawing.Point(322,305);$shotAction.Size=New-Object Drawing.Size(354,30)
foreach($name in $script:shortcutActions.Keys){[void]$shotAction.Items.Add($name)}
$shotAction.SelectedIndex=0;$shotForm.Controls.Add($shotAction)
$shotAdd=ShotButton '新增' 24 345 90 32
$shotEdit=ShotButton '修改選取' 124 345 110 32
$shotDelete=ShotButton '刪除選取' 244 345 110 32
$shotOnly=New-Object Windows.Forms.CheckBox
$shotOnly.Text='只在指定 USB／藍牙鍵盤連線時啟用';$shotOnly.Location=New-Object Drawing.Point(24,387);$shotOnly.Size=New-Object Drawing.Size(450,28);$shotForm.Controls.Add($shotOnly)
$shotEnabled=New-Object Windows.Forms.CheckBox
$shotEnabled.Text='啟用快捷鍵';$shotEnabled.Location=New-Object Drawing.Point(490,387);$shotEnabled.Size=New-Object Drawing.Size(180,28);$shotForm.Controls.Add($shotEnabled)
$shotStatus=ShotLabel '尚未啟用' 24 419 652 42
$shotApply=ShotButton '儲存並套用' 24 462 145 34
Style-Button $shotApply $true
$shotClose=ShotButton '取消／關閉' 531 462 145 34
$shotTest=ShotButton '測試截圖' 181 462 110 34
$shotSave=ShotButton '測試儲存' 303 462 110 34
Name-Control $shotCapture '辨識按鍵或組合鍵，Tab 離開' 'Capture shortcut; Tab to leave'
Name-Control $shotAction '快捷鍵動作' 'Shortcut action'
Name-Control $shotList '已設定快捷鍵' 'Configured shortcuts'
Name-Control $shotStatus '快捷鍵狀態' 'Shortcut status'
$shotForm.CancelButton=$shotClose
$script:editableRules=@()
function Get-ShortcutRules($source){
  $result=New-Object 'System.Collections.Generic.List[KeySwitch21.ShortcutRule]'
  foreach($entry in @($source)){
    if($null -eq $entry){continue}
    $r=New-Object KeySwitch21.ShortcutRule
    $r.Key=[uint32]$entry.Key;$r.Modifiers=[uint32]$entry.Modifiers;$r.Action=[string]$entry.Action
    $result.Add($r)
  }
  return $result.ToArray()
}
function Action-Name([string]$action){
  foreach($name in $script:shortcutActions.Keys){if($script:shortcutActions[$name] -eq $action){return $name}}
  return $action
}
function Render-Rules{
  $shotList.Items.Clear()
  foreach($r in $script:editableRules){[void]$shotList.Items.Add( ('{0}    →    {1}' -f [KeySwitch21.HotkeyWindow]::Describe($r.Key,$r.Modifiers),(Action-Name $r.Action)) )}
}
# Monotonic timestamps measure the age of the actual observation, not when a delayed scan is read.
function Observation-AgeMs([long]$observed,[long]$now){
  if($observed -le 0 -or $now -lt $observed){return [double]::PositiveInfinity}
  return (($now-$observed)*1000.0/[Diagnostics.Stopwatch]::Frequency)
}
function Invalidate-ShotProof{
  $script:shotConnected=$false;$script:shotLastChecked=0L
  $script:shotBluetoothContainer=[Guid]::Empty;$script:shotTaskId=''
}
# Treat initial activation as one transaction; do not silently leave half a configuration intercepting input.
function Activate-ShortcutSet($helper,$normal,$rows,$advanced){
  try{
    $ok=$helper.ActivateRules($normal)
    if($ok -and @($rows).Count -gt 0){$ok=$helper.ActivateFunctionRows($rows,$normal)}
    if($ok -and @($advanced).Count -gt 0){$ok=$helper.ActivateAdvanced($advanced,$normal,$rows)}
    $report=[string]$helper.LastReport
    if(!$ok){$helper.Stop();return [pscustomobject]@{OK=$false;Report=('快捷鍵整組已暫停：'+$report+'；請排除衝突後重新套用。')}}
    return [pscustomobject]@{OK=$true;Report=$report}
  }catch{
    $helper.Stop()
    return [pscustomobject]@{OK=$false;Report=('快捷鍵整組已暫停：'+$_.Exception.Message)}
  }
}
function Update-Shot([switch]$Force){
  if(!$script:shotHelper){$shotStatus.Text='快捷鍵元件不可用。';return}
  try{
    # The standalone emergency command must stop ALL custom input, even during editing.
    if(Test-Path -LiteralPath $fnPause){
      if($script:shotWanted -ne -2){$script:shotHelper.Stop();$script:shotWanted=-2}
      if($script:cfg.ShortcutsEnabled -or $script:cfg.FunctionRowsEnabled -or $script:cfg.AdvancedEnabled -or $script:cfg.AutoProfile){
        Remember-ShortcutPause $script:cfg
        $script:cfg.ShortcutsEnabled=$false;$script:cfg.FunctionRowsEnabled=$false;$script:cfg.AdvancedEnabled=$false;$script:cfg.AutoProfile=$false
        Save-Config
      }
      $shotStatus.Text='所有自訂快捷鍵已安全暫停；規則仍保留。'
      return
    }
    if($script:shortcutEditing){return}
    # Do not re-arm on a device/power notification before the main timer invalidates its scans.
    if($script:deviceWatch -and (($script:cfg.AutoProfile -and $script:deviceWatch.Serial -ne $script:lastDeviceSerial) -or ($script:cfg.ShotOnlyUSB -and $script:deviceWatch.HardSerial -ne $script:lastHardDeviceSerial))){
      Invalidate-ShotProof
      if($script:shotWanted -ne -1){$script:shotHelper.Stop();$script:shotWanted=-1}
      return
    }
    if($script:cfg.AutoProfile -and !(Test-ProfileGate)){
      if($script:shotWanted -ne 3){$script:shotHelper.Stop();$script:shotWanted=3}
      $shotStatus.Text='自動設定檔等待唯一、安全且最新的裝置確認；快捷鍵暫停。'
      return
    }
    [KeySwitch21.ShortcutRule[]]$rules=@(Get-ShortcutRules $script:cfg.ShortcutRules)
    if(!$script:cfg.ShortcutsEnabled){[KeySwitch21.ShortcutRule[]]$rules=@()}
    [KeySwitch21.FunctionRowRule[]]$fnRules=@()
    if($script:cfg.FunctionRowsEnabled){$fnRules=@(Get-FunctionRows $script:cfg.FunctionRows)}
    [KeySwitch21.AdvancedRule[]]$advRules=@()
    if($script:cfg.AdvancedEnabled){$advRules=@(Get-AdvancedRules $script:cfg.AdvancedRules)}
    $boundProfile=Find-Profile $script:cfg.ActiveProfile
    if($boundProfile -and $boundProfile.DeviceId){$script:cfg.ShotOnlyUSB=$true;$script:cfg.ShotReceiver=$boundProfile.DeviceId}
    $requested=($rules.Count -gt 0 -or $fnRules.Count -gt 0 -or $advRules.Count -gt 0)
    $waiting=$false
    if($requested -and $script:cfg.ShotOnlyUSB){
      $id=[string]$script:cfg.ShotReceiver
      if($Force -or ($script:shotTaskId -and $script:shotTaskId -ne $id)){Invalidate-ShotProof}
      if($script:shotCheckedId -ne $id){
        $script:shotConnected=$false;$script:shotBluetoothContainer=[Guid]::Empty;$script:shotLastChecked=0L
      }
      $now=[Diagnostics.Stopwatch]::GetTimestamp()
      if($script:shotTask -and $script:shotTask.IsCompleted){
        $task=$script:shotTask;$script:shotTask=$null
        if($task.IsFaulted){Log "Selected keyboard scan failed: $($task.Exception.GetBaseException().Message)"}
        if($task.Status -eq [Threading.Tasks.TaskStatus]::RanToCompletion -and $script:shotTaskId -eq $id -and (Observation-AgeMs $script:shotStarted $now) -le 2500){
          $found=@($task.Result | Where-Object {$_.InstanceId -eq $id -and $_.Kind -in @('USB','Bluetooth') -and $_.Connected})
          $script:shotConnected=$found.Count -eq 1
          $script:shotBluetoothContainer=[Guid]::Empty
          if($script:shotConnected -and $found[0].Kind -eq 'Bluetooth'){$script:shotBluetoothContainer=$found[0].ContainerId}
          $script:shotCheckedId=$id;$script:shotLastChecked=$script:shotStarted
        }else{$script:shotConnected=$false;$script:shotLastChecked=0L}
      }
      $age=Observation-AgeMs $script:shotLastChecked $now
      if((Safe-Id $id) -and !$script:shotTask -and ($script:shotRefresh -or $age -ge 1200 -or $script:shotCheckedId -ne $id)){
        $script:shotTaskId=$id;$script:shotStarted=$now;$script:shotRefresh=$false
        $script:shotTask=[KeySwitch22.DeviceProbe]::SnapshotSelectedAsync([string[]]@($id))
      }
      if($script:shotBluetoothContainer -ne [Guid]::Empty -and ![KeySwitch22.DeviceProbe]::BluetoothConnected($script:shotBluetoothContainer)){$script:shotConnected=$false}
      if(!(Safe-Id $id) -or !$script:shotConnected -or $age -gt 2500){$requested=$false;$waiting=$true}
    }
    $wanted=if($requested){1}elseif($waiting){2}else{0}
    if(!$Force -and $script:shotWanted -eq $wanted){
      if($requested -and !$script:shotActivationFailed){
        $script:shotHelper.FunctionHeartbeat()
        if($script:shotHelper.AdvancedRegistrationFailed){
          $scopeReport=[string]$script:shotHelper.AdvancedReport
          $shotStatus.Text='目前應用程式的進階快捷鍵已暫停：'+$scopeReport
          if($script:lastAdvancedWarning -ne $scopeReport){
            $script:lastAdvancedWarning=$scopeReport
            $tip.ShowBalloonTip(5000,'LAYR 進階快捷鍵衝突',$shotStatus.Text,[Windows.Forms.ToolTipIcon]::Warning)
          }
        }elseif($shotStatus.Text -like '目前應用程式的進階快捷鍵已暫停：*'){
          $shotStatus.Text='一般快捷鍵及功能列依設定啟用；'+$script:shotHelper.AdvancedReport
        }
      }
      return
    }
    $script:shotWanted=$wanted
    if(!$requested){$script:shotHelper.Stop();$shotStatus.Text=if($waiting){'指定外接鍵盤連線未確認，快捷鍵暫停；請檢查連線或重新選擇裝置。'}else{'快捷鍵已關閉。'};return}
    $activation=Activate-ShortcutSet $script:shotHelper $rules $fnRules $advRules
    $script:shotActivationFailed=!$activation.OK
    $script:lastAdvancedWarning=''
    $shotStatus.Text=$activation.Report
    if(!$activation.OK){
      if($script:lastShortcutWarning -ne $shotStatus.Text){
        $script:lastShortcutWarning=$shotStatus.Text
        $tip.ShowBalloonTip(5000,'LAYR 快捷鍵衝突或啟用失敗',$shotStatus.Text,[Windows.Forms.ToolTipIcon]::Warning)
      }
    }else{$script:lastShortcutWarning='' }
  }catch{
    $script:shotHelper.Stop();$script:shotWanted=-1
    $shotStatus.Text='無法確認快捷鍵或外接鍵盤狀態，已暫停快捷鍵。'
  }
}
function Open-Shot{
  if(!$script:shotHelper){State '快捷鍵模組無法載入，請重新安裝。';return}
  $script:shortcutEditing=$true
  $script:shotHelper.Stop()
  try{
    $script:editableRules=@(Get-ShortcutRules $script:cfg.ShortcutRules)
    Render-Rules
    $shotCapture.SetCapture(0,0)
    $shotOnly.Checked=[bool]$script:cfg.ShotOnlyUSB
    $shotEnabled.Checked=[bool]$script:cfg.ShortcutsEnabled
    $shotStatus.Text='編輯時暫停快捷鍵，以便偵測按鍵。'
    $shotForm.DialogResult=[Windows.Forms.DialogResult]::None
    [void]$shotForm.ShowDialog($(if($deviceOptions.Visible){$deviceOptions}else{$f}))
  }finally{
    $script:shortcutEditing=$false
    Update-Shot -Force
    Refresh-ShieldUi;Log ("Shortcut status: "+$shotStatus.Text)
  }
}
function Edit-Rule([bool]$replace){
  try{
    if(!$shotCapture.CapturedKey){throw '請先點選按鍵欄，再按下要設定的按鍵或 Fn 組合。'}
    if($shotCapture.MediaCommand){throw '僅收到應用程式指令，請改用可辨識的實體按鍵。'}
    if($replace -and $shotList.SelectedIndex -lt 0){throw '請先選擇要修改的規則。'}
    $rule=New-Object KeySwitch21.ShortcutRule
    $rule.Key=$shotCapture.CapturedKey;$rule.Modifiers=$shotCapture.CapturedModifiers;$rule.Action=$script:shortcutActions[[string]$shotAction.SelectedItem]
    $new=@($script:editableRules)
    if($replace){$new[$shotList.SelectedIndex]=$rule}else{$new+= $rule}
    [KeySwitch21.ShortcutRule[]]$typed=@($new)
    $issue=[KeySwitch21.HotkeyWindow]::ValidateRules($typed)
    if($issue){throw $issue}
    $script:editableRules=$new
    Render-Rules
    $shotCapture.SetCapture(0,0)
    $shotStatus.Text='已修改清單。按「儲存並套用」生效。'
  }catch{$shotStatus.Text=$_.Exception.Message}
}
$shotList.Add_SelectedIndexChanged({
  if($shotList.SelectedIndex -lt 0){return}
  $r=$script:editableRules[$shotList.SelectedIndex]
  $shotCapture.SetCapture($r.Key,$r.Modifiers)
  $shotAction.SelectedItem=Action-Name $r.Action
})
$shotAdd.Add_Click({Edit-Rule $false})
$shotEdit.Add_Click({Edit-Rule $true})
$shotDelete.Add_Click({
  $idx=$shotList.SelectedIndex
  if($idx -lt 0){return}
  $next=@()
  for($i=0;$i -lt $script:editableRules.Count;$i++){if($i -ne $idx){$next+= $script:editableRules[$i]}}
  $script:editableRules=$next;Render-Rules;$shotCapture.SetCapture(0,0)
})
$shotApply.Add_Click({
  try{
    [KeySwitch21.ShortcutRule[]]$rules=@($script:editableRules)
    $issue=[KeySwitch21.HotkeyWindow]::ValidateRules($rules)
    if($issue){throw $issue}
    if($shotEnabled.Checked -and $script:cfg.FunctionRowsEnabled){
      $issue=[KeySwitch21.HotkeyWindow]::ValidateFunctionRows([KeySwitch21.FunctionRowRule[]]@(Get-FunctionRows $script:cfg.FunctionRows),$rules)
      if($issue){throw $issue}
    }
    if($script:cfg.AdvancedEnabled -and $shotEnabled.Checked){
      $issue=[KeySwitch21.HotkeyWindow]::ValidateAdvanced([KeySwitch21.AdvancedRule[]]@(Get-AdvancedRules $script:cfg.AdvancedRules),$rules,[KeySwitch21.FunctionRowRule[]]@())
      if($issue){throw $issue}
    }
    $id=[string]$script:cfg.ShotReceiver
    if((($rules.Count -gt 0 -and $shotEnabled.Checked) -or $script:cfg.FunctionRowsEnabled) -and $shotOnly.Checked){
      if($ex.SelectedItem -and (Safe-Id $ex.SelectedItem.Id)){$id=$ex.SelectedItem.Id}
      elseif(Safe-Id $script:cfg.External){$id=$script:cfg.External}
      if(!(Safe-Id $id)){throw '請先選擇外接 USB／藍牙鍵盤，或取消連線限定。'}
    }
    if($shotEnabled.Checked -and (Test-Path -LiteralPath $fnPause)){Remove-Item -LiteralPath $fnPause -Force}
    $script:cfg.ShortcutRules=@($rules);$script:cfg.ShortcutsEnabled=$shotEnabled.Checked
    $script:cfg.ShotOnlyUSB=$shotOnly.Checked;$script:cfg.ShotReceiver=$id
    Save-Config
    $shotForm.DialogResult=[Windows.Forms.DialogResult]::OK
  }catch{$shotStatus.Text=$_.Exception.Message}
})
$shotTest.Add_Click({
  if([KeySwitch21.HotkeyWindow]::Capture()){$shotStatus.Text='已複製完整螢幕到剪貼簿。'}else{$shotStatus.Text=[KeySwitch21.HotkeyWindow]::LastCaptureError}
})
$shotSave.Add_Click({
  if([KeySwitch21.HotkeyWindow]::SaveCapture()){$shotStatus.Text="已儲存：$([KeySwitch21.HotkeyWindow]::LastSavedPath)"}else{$shotStatus.Text=[KeySwitch21.HotkeyWindow]::LastCaptureError}
})
$shotClose.Add_Click({$shotForm.DialogResult=[Windows.Forms.DialogResult]::Cancel})
$bShot.Add_Click({Open-Studio})
$mShot.Add_Click({Open-Studio})
function Open-CaptureFolder{
  $folder=[KeySwitch21.HotkeyWindow]::ConfiguredScreenshotsFolder()
  if(![KeySwitch21.HotkeyWindow]::CustomCaptureFolder){[void][IO.Directory]::CreateDirectory($folder)}
  Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList ('"'+$folder+'"')
}
$mScreenshots.Add_Click({try{Open-CaptureFolder}catch{Notice "無法開啟截圖資料夾：$($_.Exception.Message)" 'Error'}})
$mShotOff.Add_Click({
  try{Remember-ShortcutPause $script:cfg;Set-Content -LiteralPath $fnPause -Value 'STOP' -Encoding ASCII;$script:cfg.ShortcutsEnabled=$false;$script:cfg.FunctionRowsEnabled=$false;$script:cfg.AdvancedEnabled=$false;$script:cfg.AutoProfile=$false;Update-Shot -Force;Save-Config;State '自訂快捷鍵與功能列已暫停；規則仍保留。'}catch{State "無法儲存快捷鍵設定：$_"}
})
foreach($c in $shotForm.Controls){
  if($c -isnot [Windows.Forms.Button]){$c.ForeColor=$ink}
  if($c -is [Windows.Forms.ComboBox] -or $c -is [Windows.Forms.TextBox] -or $c -is [Windows.Forms.ListBox]){$c.BackColor=$surface}
}

# Function-row configuration: explicit two-key calibration, opt-in, no driver.
$fnForm=New-Object Windows.Forms.Form
$fnForm.Text='LAYR | 功能列反轉（Fn Lock Beta）'
$fnForm.ClientSize=New-Object Drawing.Size(730,550)
$fnForm.FormBorderStyle='FixedDialog';$fnForm.MaximizeBox=$false;$fnForm.MinimizeBox=$false
$fnForm.StartPosition='CenterParent';$fnForm.AutoScaleMode='Dpi'
$fnForm.Font=$f.Font;$fnForm.BackColor=$baseColor;$fnForm.ForeColor=$ink
Enable-WindowFit $fnForm
function FnLabel($text,$x,$y,$w,$h){
  $ctl=New-Object Windows.Forms.Label
  $ctl.Text=$text;$ctl.Location=New-Object Drawing.Point($x,$y);$ctl.Size=New-Object Drawing.Size($w,$h);$fnForm.Controls.Add($ctl);return $ctl
}
function FnButton($text,$x,$y,$w,$h){
  $ctl=New-Object Windows.Forms.Button
  $ctl.Text=$text;$ctl.Location=New-Object Drawing.Point($x,$y);$ctl.Size=New-Object Drawing.Size($w,$h);Style-Button $ctl;$fnForm.Controls.Add($ctl);return $ctl
}
$fnTitle=FnLabel '功能列反轉' 24 18 680 35
$fnTitle.Font=New-Object Drawing.Font('Microsoft JhengHei UI',17,[Drawing.FontStyle]::Bold)
$null=FnLabel '依序按同一顆 F 鍵的兩種按法，再選動作、加入並儲存。支援單按為多媒體鍵或一般 F 鍵的兩種鍵盤。' 24 59 680 44
$fnList=New-Object Windows.Forms.ListView
$fnList.Location=New-Object Drawing.Point(24,111);$fnList.Size=New-Object Drawing.Size(682,156)
$fnList.View='Details';$fnList.FullRowSelect=$true;$fnList.MultiSelect=$false;$fnList.HideSelection=$false
$fnList.BackColor=$surface;$fnList.ForeColor=$ink
[void]$fnList.Columns.Add('單按 F 鍵',113);[void]$fnList.Columns.Add('執行功能',273);[void]$fnList.Columns.Add('Fn 組合送出原 F 鍵',275)
$fnForm.Controls.Add($fnList)
Name-Control $fnList '功能列規則' 'Function row rules'
$null=FnLabel '① 單按這顆鍵' 24 279 210 25
$null=FnLabel '② Fn + 同一顆鍵' 254 279 238 25
$null=FnLabel '③ 選擇執行動作' 498 279 210 25
if($script:shotHelper){
  $fnPlain=New-Object KeySwitch21.CaptureBox
  $fnReturn=New-Object KeySwitch21.CaptureBox
  $fnPlain.ProbeOnly=$true;$fnReturn.ProbeOnly=$true
}else{
  $fnPlain=New-Object Windows.Forms.TextBox;$fnReturn=New-Object Windows.Forms.TextBox
  $fnPlain.Enabled=$false;$fnReturn.Enabled=$false
}
$fnPlain.Location=New-Object Drawing.Point(24,306);$fnPlain.Size=New-Object Drawing.Size(214,30)
$fnReturn.Location=New-Object Drawing.Point(254,306);$fnReturn.Size=New-Object Drawing.Size(228,30)
foreach($ctl in @($fnPlain,$fnReturn)){$ctl.BackColor=$surface;$ctl.ForeColor=$ink;$fnForm.Controls.Add($ctl)}
$fnAction=New-Object Windows.Forms.ComboBox
$fnAction.DropDownStyle='DropDownList';$fnAction.Location=New-Object Drawing.Point(498,306);$fnAction.Size=New-Object Drawing.Size(208,30)
$fnAction.BackColor=$surface;$fnAction.ForeColor=$ink
foreach($name in $script:shortcutActions.Keys){[void]$fnAction.Items.Add($name)}
$fnAction.SelectedIndex=0;$fnForm.Controls.Add($fnAction)
$fnAdd=FnButton '加入／更新此 F 鍵' 24 348 194 33
$fnDelete=FnButton '刪除選取' 230 348 120 33
$fnReset=FnButton '清除辨識欄' 362 348 132 33
$fnEnabled=New-Object Windows.Forms.CheckBox
$fnEnabled.Text='啟用功能列反轉（全域；包含其他鍵盤）';$fnEnabled.Location=New-Object Drawing.Point(24,390);$fnEnabled.Size=New-Object Drawing.Size(682,26);$fnForm.Controls.Add($fnEnabled)
$fnOnly=New-Object Windows.Forms.CheckBox
$fnOnly.Text='只在指定 USB／藍牙鍵盤連線時啟用（與快捷鍵共用）';$fnOnly.Location=New-Object Drawing.Point(24,419);$fnOnly.Size=New-Object Drawing.Size(682,26);$fnForm.Controls.Add($fnOnly)
$fnStatus=FnLabel '例如單按 F1 → 音量降低，Fn + F1 → 原 F1。兩欄必須有不同可辨識訊號；若不支援，可保留停用。' 24 450 682 48
$fnApply=FnButton '儲存並套用' 24 509 165 33
Style-Button $fnApply $true
$fnCancel=FnButton '取消／關閉' 541 509 165 33
Name-Control $fnPlain '單按 F 鍵辨識，Tab 離開' 'Plain F-key capture; Tab to leave'
Name-Control $fnReturn 'Fn 組合鍵辨識，Tab 離開' 'Fn combination capture; Tab to leave'
Name-Control $fnAction '功能列動作' 'Function-row action'
Name-Control $fnStatus '功能列狀態' 'Function-row status'
$fnForm.CancelButton=$fnCancel
$script:editFn=@()
function Clean-AppLabel($name){
  if($name -isnot [string]){return ''}
  return (($name -replace '[\p{C}]',' ').Trim().Substring(0,[Math]::Min(100,($name -replace '[\p{C}]',' ').Trim().Length)))
}
function Get-FunctionRows($source){
  $result=New-Object 'System.Collections.Generic.List[KeySwitch21.FunctionRowRule]'
  foreach($entry in @($source)){
    if($null -eq $entry){continue}
    $r=New-Object KeySwitch21.FunctionRowRule
    $r.Key=[uint32]$entry.Key;$r.ReturnKey=[uint32]$entry.ReturnKey;$r.Action=[string]$entry.Action
    if($entry.PSObject.Properties['MediaFirst'] -and $entry.MediaFirst -isnot [bool]){throw '功能列方向不合法。'}
    $r.MediaFirst=($entry.MediaFirst -is [bool] -and $entry.MediaFirst)
    if($entry.PSObject.Properties['Payload'] -and $null -ne $entry.Payload -and $entry.Payload -isnot [string]){throw '無效的功能列應用程式。'}
    $r.Payload=[string]$entry.Payload;$r.AppName=Clean-AppLabel $entry.AppName
    $result.Add($r)
  }
  return $result.ToArray()
}
function Render-FunctionRows{
  $fnList.Items.Clear()
  foreach($r in $script:editFn){
    $item=New-Object Windows.Forms.ListViewItem([KeySwitch21.HotkeyWindow]::Describe([KeySwitch21.HotkeyWindow]::FunctionActionKey($r),0))
    [void]$item.SubItems.Add((Action-Name $r.Action))
    [void]$item.SubItems.Add($(if($r.MediaFirst){[KeySwitch21.HotkeyWindow]::Describe($r.Key,0)+' (原樣保留)'}else{('{0} → {1}' -f [KeySwitch21.HotkeyWindow]::Describe($r.ReturnKey,0),[KeySwitch21.HotkeyWindow]::Describe($r.Key,0))}))
    $item.Tag=$r;[void]$fnList.Items.Add($item)
  }
}
function Active-OrdinaryRules{
  if($script:cfg.ShortcutsEnabled){Get-ShortcutRules $script:cfg.ShortcutRules}
}
function Open-FunctionRows{
  if(!$script:shotHelper){State '功能列模組無法載入，請重新安裝。';return}
  $script:shortcutEditing=$true
  $script:shotHelper.Stop()
  try{
    $script:editFn=@(Get-FunctionRows $script:cfg.FunctionRows)
    Render-FunctionRows
    $fnPlain.SetCapture(0,0);$fnReturn.SetCapture(0,0)
    $fnEnabled.Checked=[bool]$script:cfg.FunctionRowsEnabled
    $fnOnly.Checked=[bool]$script:cfg.ShotOnlyUSB
    $fnStatus.Text='先按單鍵，再按 Fn＋同一鍵；兩種方向都支援。若單按已是多媒體鍵，Fn 送出的原 F 鍵會保持不變。'
    if(!$script:shotHelper.StartFunctionProbe($fnPlain,$fnReturn)){$fnStatus.Text='Windows 按鍵辨識元件無法啟用；無法新增規則。'}
    $fnForm.DialogResult=[Windows.Forms.DialogResult]::None
    [void]$fnForm.ShowDialog($(if($deviceOptions.Visible){$deviceOptions}elseif($studio -and $studio.Visible){$studio}else{$f}))
  }finally{
    $script:shotHelper.StopFunctionProbe()
    $script:shortcutEditing=($studio -and $studio.Visible)
    Update-Shot -Force
    Refresh-ShieldUi;Log ("Shortcut status: "+$shotStatus.Text)
  }
}
$fnList.Add_SelectedIndexChanged({
  if($fnList.SelectedItems.Count -ne 1){return}
  $r=$fnList.SelectedItems[0].Tag
  $fnAction.SelectedItem=Action-Name $r.Action
  # Recalibrate actual key output before editing a saved row.
  $fnPlain.SetCapture(0,0);$fnReturn.SetCapture(0,0)
  $fnStatus.Text='請重新辨識選取的 F 鍵及 Fn 組合，再加入／更新。'
})
$fnReset.Add_Click({$fnPlain.SetCapture(0,0);$fnReturn.SetCapture(0,0);$fnStatus.Text='已清除辨識欄，原有規則未變。'})
$fnAdd.Add_Click({
  try{
    if($fnPlain.CapturedModifiers -ne 0 -or $fnReturn.CapturedModifiers -ne 0 -or $fnPlain.MediaCommand -or $fnReturn.MediaCommand){throw 'Windows 沒有收到可攔截的獨立按鍵訊號，不能反轉。'}
    $r=[KeySwitch21.HotkeyWindow]::CalibrateFunctionRow($fnPlain.CapturedKey,$fnReturn.CapturedKey,$script:shortcutActions[[string]$fnAction.SelectedItem])
    if(!$r){throw '需要一個 F1–F12 與一個不同的多媒體／F13–F24 訊號。兩欄相同或無訊號時，無法用軟體反轉。'}
    $next=@($script:editFn | Where-Object {$_.Key -ne $r.Key});$next+= $r
    [KeySwitch21.FunctionRowRule[]]$typed=@($next)
    $issue=[KeySwitch21.HotkeyWindow]::ValidateFunctionRows($typed,[KeySwitch21.ShortcutRule[]]@(Active-OrdinaryRules))
    if($issue){throw $issue}
    $script:editFn=@($next | Sort-Object Key);Render-FunctionRows;$fnEnabled.Checked=$true
    $fnStatus.Text=('已辨識 {0} / {1}（VK {2:X2} / {3:X2}）。儲存才生效。' -f [KeySwitch21.HotkeyWindow]::Describe($r.Key,0),[KeySwitch21.HotkeyWindow]::Describe($r.ReturnKey,0),$r.Key,$r.ReturnKey)
    $fnPlain.SetCapture(0,0);$fnReturn.SetCapture(0,0)
  }catch{$fnStatus.Text=$_.Exception.Message}
})
$fnDelete.Add_Click({
  if($fnList.SelectedItems.Count -ne 1){return}
  $key=$fnList.SelectedItems[0].Tag.Key
  $script:editFn=@($script:editFn | Where-Object {$_.Key -ne $key});Render-FunctionRows
  $fnStatus.Text='已移除選取的規則，儲存才生效。'
})
$fnApply.Add_Click({
  try{
    [KeySwitch21.FunctionRowRule[]]$rows=@($script:editFn)
    $issue=[KeySwitch21.HotkeyWindow]::ValidateFunctionRows($rows,[KeySwitch21.ShortcutRule[]]@(Active-OrdinaryRules))
    if($issue){throw $issue}
    if($script:cfg.AdvancedEnabled -and $fnEnabled.Checked){
      $issue=[KeySwitch21.HotkeyWindow]::ValidateAdvanced([KeySwitch21.AdvancedRule[]]@(Get-AdvancedRules $script:cfg.AdvancedRules),[KeySwitch21.ShortcutRule[]]@(Active-OrdinaryRules),$rows)
      if($issue){throw $issue}
    }
    if($fnEnabled.Checked -and $rows.Count -eq 0){throw '請先辨識至少一組不同的 F 鍵與 Fn 組合。'}
    $id=[string]$script:cfg.ShotReceiver
    if($fnOnly.Checked -and ($fnEnabled.Checked -or ($script:cfg.ShortcutsEnabled -and @($script:cfg.ShortcutRules).Count -gt 0))){
      if($ex.SelectedItem -and (Safe-Id $ex.SelectedItem.Id)){$id=$ex.SelectedItem.Id}
      elseif(Safe-Id $script:cfg.External){$id=$script:cfg.External}
      if(!(Safe-Id $id)){throw '請至主畫面選擇外接 USB／藍牙鍵盤，或取消連線限定。'}
    }
    if($fnEnabled.Checked -and (Test-Path -LiteralPath $fnPause)){Remove-Item -LiteralPath $fnPause -Force}
    $script:cfg.FunctionRows=@($rows);$script:cfg.FunctionRowsEnabled=$fnEnabled.Checked
    $script:cfg.ShotOnlyUSB=$fnOnly.Checked;$script:cfg.ShotReceiver=$id
    Save-Config
    $fnForm.DialogResult=[Windows.Forms.DialogResult]::OK
  }catch{$fnStatus.Text=$_.Exception.Message}
})
$fnCancel.Add_Click({$fnForm.DialogResult=[Windows.Forms.DialogResult]::Cancel})
$bFn.Add_Click({Open-QuickEditor 'Fn' $null})
$mFn.Add_Click({Open-QuickEditor 'Fn' $null})
$mFnOff.Add_Click({
  try{$script:cfg.FunctionRowsEnabled=$false;Update-Shot -Force;Save-Config;State '功能列反轉已暫停，原按鍵恢復。'}catch{State "無法儲存功能列設定：$_"}
})

# Keyboard Studio: profile state, visual bindings, advanced shortcuts, preferences and diagnostics.
function L([string]$zh,[string]$en){if($script:cfg.Language -eq 'en-US'){$en}else{$zh}}
function Get-AdvancedRules($source){
  $result=New-Object 'System.Collections.Generic.List[KeySwitch21.AdvancedRule]'
  foreach($entry in @($source)){
    if($null -eq $entry){continue}
    $r=New-Object KeySwitch21.AdvancedRule
    $r.Key=[uint32]$entry.Key;$r.Modifiers=[uint32]$entry.Modifiers
    $r.Gesture=[string]$entry.Gesture;$r.Action=[string]$entry.Action;$r.Payload=[string]$entry.Payload;$r.Scope=[string]$entry.Scope;$r.AppName=Clean-AppLabel $entry.AppName
    $result.Add($r)
  }
  return $result.ToArray()
}
function Copy-Rules($source){
  # Clone data rather than retaining references to editable UI objects.
  return @($source | ForEach-Object {if($null -ne $_){($_ | ConvertTo-Json -Depth 6 -Compress | ConvertFrom-Json)}})
}
function New-Profile([string]$name,[bool]$clone){
  $p=[pscustomobject]@{Id=[Guid]::NewGuid().ToString('N');Name=$name;DeviceId='';ShortcutRules=@();FunctionRows=@();AdvancedRules=@();ShortcutsEnabled=$false;FunctionRowsEnabled=$false;AdvancedEnabled=$false;ShotOnlyUSB=$false;ShotReceiver=''}
  if($clone){
    foreach($key in @('ShortcutRules','FunctionRows','AdvancedRules')){$p.$key=@(Copy-Rules $script:cfg.$key)}
    foreach($key in @('ShortcutsEnabled','FunctionRowsEnabled','AdvancedEnabled','ShotOnlyUSB','ShotReceiver')){$p.$key=$script:cfg.$key}
  }
  return $p
}
function Find-Profile($id){@($script:cfg.Profiles | Where-Object {$_.Id -eq $id}) | Select-Object -First 1}
function Store-ActiveProfile{
  $p=Find-Profile $script:cfg.ActiveProfile
  if(!$p){return}
  foreach($key in @('ShortcutRules','FunctionRows','AdvancedRules')){$p.$key=@(Copy-Rules $script:cfg.$key)}
  foreach($key in @('ShortcutsEnabled','FunctionRowsEnabled','AdvancedEnabled','ShotOnlyUSB','ShotReceiver')){$p.$key=$script:cfg.$key}
}
function Profile-Name($id){$p=Find-Profile $id;if($p){$p.Name}else{'Default'}}
function Validate-ProfileName([string]$name){
  if([string]::IsNullOrWhiteSpace($name) -or $name.Length -gt 40 -or $name -match '[\r\n\x00-\x1f]'){throw 'Profile name: 1–40 characters.'}
  if(@($script:cfg.Profiles | Where-Object {$_.Name -eq $name}).Count){throw 'Profile name already exists.'}
  if(@($script:cfg.Profiles).Count -ge 20){throw 'Maximum 20 profiles.'}
}
function Switch-Profile([string]$id){
  $p=Find-Profile $id
  if(!$p -or $id -eq $script:cfg.ActiveProfile){return}
  Store-ActiveProfile
  foreach($key in @('ShortcutRules','FunctionRows','AdvancedRules')){$script:cfg.$key=@(Copy-Rules $p.$key)}
  foreach($key in @('ShortcutsEnabled','FunctionRowsEnabled','AdvancedEnabled','ShotOnlyUSB','ShotReceiver')){$script:cfg.$key=$p.$key}
  $script:cfg.ActiveProfile=$id
  Save-Config;Update-Shot -Force
  $bStudio.Text=('Keyboard Studio  ·  '+$p.Name)
}
if($script:shotHelper -and (!$script:cfg.Profiles -or !(Find-Profile $script:cfg.ActiveProfile))){
  $initialProfile=New-Profile 'Default' $true
  $script:cfg.Profiles=@($initialProfile);$script:cfg.ActiveProfile=$initialProfile.Id;$script:cfg.DefaultProfile=$initialProfile.Id
  Save-Config
}
if(!(Find-Profile $script:cfg.DefaultProfile)){$script:cfg.DefaultProfile=$script:cfg.ActiveProfile}
$bStudio.Text=('Keyboard Studio  ·  '+(Profile-Name $script:cfg.ActiveProfile))

# English preview for primary controls (legacy device error/driver strings remain Traditional Chinese).
if($script:cfg.Language -eq 'en-US'){
  $translations=@{'鍵盤與快捷鍵'='Keyboards and shortcuts';'裝置與偏好'='Devices and preferences';'快捷鍵與設定'='Shortcuts and settings';'內建鍵盤'='Internal keyboard';'緊急恢復'='Emergency restore';'暫停屏蔽'='Pause blocking';'功能列與 Fn'='Function keys and Fn';'重新自動辨識'='Detect again';'完成'='Done';'使用引導'='Getting started';'鍵盤切換・自訂快捷鍵'='Keyboard switching and shortcuts';'內建鍵盤（HPQ8001）'='Internal keyboard (HPQ8001)';'外接鍵盤'='External keyboard';'先斷開外接 USB／藍牙鍵盤，再掃描內建鍵盤。'='Disconnect the external keyboard, then scan.';'重新連接外接鍵盤並掃描；選擇指定外接鍵盤。'='Reconnect, scan and select the external keyboard.';'斷開後掃描'='Scan disconnected';'連接後掃描'='Scan connected';'登入 Windows 時啟動'='Launch at sign-in';'啟動 LAYR 時自動屏蔽'='Auto-block on launch';'選好兩把鍵盤後直接啟用；LAYR 會自動確認，不需要輸入測試文字。'='Select both keyboards and enable. LAYR verifies automatically; no typing test.';'啟用輸入屏蔽'='Enable blocking';'緊急恢復／暫停'='Emergency pause';'快捷鍵管理'='Shortcuts';'功能列設定'='Function row';'縮小至系統匣'='Minimize to tray';'主要支援 HP Victus 15（HPQ8001）｜其他型號尚未驗證'='Primary target: HP Victus 15 (HPQ8001); other models unverified';'開啟設定'='Open settings';'暫停功能列反轉'='Pause function row';'暫停所有自訂快捷鍵'='Pause all shortcuts';'恢復快捷鍵'='Restore shortcuts';'恢復並離開'='Restore and exit'}
  foreach($ctl in @($f.Controls)+@($homeCard.Controls)+@($deviceOptions.Controls)){if($ctl -and $translations.ContainsKey($ctl.Text)){$ctl.Text=$translations[$ctl.Text]}}
  foreach($ctl in $menu.Items){if($translations.ContainsKey($ctl.Text)){$ctl.Text=$translations[$ctl.Text]}}
}
$studio=New-Object Windows.Forms.Form
$studio.Text='LAYR | Keyboard Studio'
$studio.ClientSize=New-Object Drawing.Size(880,650);$studio.MinimumSize=New-Object Drawing.Size(896,688)
$studio.StartPosition='CenterScreen';$studio.Font=$f.Font;$studio.BackColor=$baseColor;$studio.ForeColor=$ink;$studio.AutoScaleMode='Dpi';$studio.FormBorderStyle='FixedDialog';$studio.MaximizeBox=$false;$studio.MinimizeBox=$false
Enable-WindowFit $studio
$tabs=New-Object Windows.Forms.TabControl;$tabs.Location=New-Object Drawing.Point(12,12);$tabs.Size=New-Object Drawing.Size(856,592);$studio.Controls.Add($tabs)
function Studio-Tab($txt){
  $p=New-Object Windows.Forms.TabPage;$p.Text=$txt;$p.BackColor=$baseColor;$p.ForeColor=$ink;[void]$tabs.TabPages.Add($p);$p
}
function Studio-Label($parent,$txt,$x,$y,$w,$h){
  $o=New-Object Windows.Forms.Label;$o.Text=$txt;$o.Location=New-Object Drawing.Point($x,$y);$o.Size=New-Object Drawing.Size($w,$h);$o.ForeColor=$ink;$parent.Controls.Add($o);$o
}
function Studio-Button($parent,$txt,$x,$y,$w,$h){
  $o=New-Object Windows.Forms.Button;$o.Text=$txt;$o.Location=New-Object Drawing.Point($x,$y);$o.Size=New-Object Drawing.Size($w,$h);Style-Button $o;$parent.Controls.Add($o);$o
}
function Studio-Text($parent,$x,$y,$w,$h,[bool]$multi=$false){
  $o=New-Object Windows.Forms.TextBox;$o.Multiline=$multi;$o.Location=New-Object Drawing.Point($x,$y);$o.Size=New-Object Drawing.Size($w,$h);$o.BackColor=$surface;$o.ForeColor=$ink;if($multi){$o.ScrollBars='Vertical'};$parent.Controls.Add($o);$o
}
function Studio-Combo($parent,$x,$y,$w,$items){
  $o=New-Object Windows.Forms.ComboBox;$o.DropDownStyle='DropDownList';$o.Location=New-Object Drawing.Point($x,$y);$o.Size=New-Object Drawing.Size($w,30);$o.BackColor=$surface;$o.ForeColor=$ink
  foreach($item in $items){[void]$o.Items.Add($item)}
  if($o.Items.Count){$o.SelectedIndex=0};$parent.Controls.Add($o);$o
}
function Studio-Check($parent,$txt,$x,$y,$w){
  $o=New-Object Windows.Forms.CheckBox;$o.Text=$txt;$o.Location=New-Object Drawing.Point($x,$y);$o.Size=New-Object Drawing.Size($w,28);$o.ForeColor=$ink;$parent.Controls.Add($o);$o
}
function Studio-List($parent,$x,$y,$w,$h){
  $o=New-Object Windows.Forms.ListBox;$o.Location=New-Object Drawing.Point($x,$y);$o.Size=New-Object Drawing.Size($w,$h);$o.BackColor=$surface;$o.ForeColor=$ink;$parent.Controls.Add($o);$o
}
function Studio-Capture($parent,$x,$y,$w){
  if($script:shotHelper){$o=New-Object KeySwitch21.CaptureBox}else{$o=New-Object Windows.Forms.TextBox;$o.Enabled=$false}
  $o.Location=New-Object Drawing.Point($x,$y);$o.Size=New-Object Drawing.Size($w,30);$o.BackColor=$surface;$o.ForeColor=$ink;$parent.Controls.Add($o);$o
}
$quickTab=Studio-Tab (L '快速設定' 'Quick setup')
$visualTab=Studio-Tab (L '鍵盤配置' 'Keyboard')
$profileTab=Studio-Tab (L '設定檔' 'Profiles')
$advancedTab=Studio-Tab (L '進階快捷鍵' 'Advanced')
$testTab=Studio-Tab (L '按鍵測試' 'Key test')
$overviewTab=Studio-Tab (L '總覽與截圖' 'Overview & capture')
$settingsTab=Studio-Tab (L '設定與診斷' 'Settings')
$studioStatus=Studio-Label $studio '' 18 612 694 32
$studioClose=Studio-Button $studio (L '完成' 'Done') 734 611 132 32
$studioClose.Add_Click({$studio.Close()})
$studio.CancelButton=$studioClose
Name-Control $tabs '鍵盤工作室分頁' 'Keyboard Studio tabs'
Name-Control $studioStatus '工作室狀態' 'Studio status'
$visualTitle=Studio-Label $visualTab (L '點選按鍵，設定你想執行的功能' 'Select a key and choose an action') 18 14 806 30
$visualTitle.Font=New-Object Drawing.Font('Microsoft JhengHei UI',15,[Drawing.FontStyle]::Bold)
$null=Studio-Label $visualTab (L '反白為已設定按鍵。方向鍵移動鍵盤焦點，Enter 選取；Tab 離開辨識欄。' 'Highlighted keys are configured. Arrows navigate, Enter selects, Tab leaves capture.') 18 48 808 23
$script:keyButtons=@{};$script:visualKeyGrid=@{}
function Set-VisualGridTabStop($button){
  foreach($key in $script:visualKeyGrid.Values){$key.TabStop=($key -eq $button)}
}
function Get-AdjacentVisualKey($button,[Windows.Forms.Keys]$direction){
  if(!($button.Name -match '^visualKey_(\d+)_(\d+)$')){return $button}
  $row=[int]$Matches[1];$col=[int]$Matches[2]
  switch($direction.ToString()){
    'Left' {$col--}
    'Right' {$col++}
    'Up' {$row--}
    'Down' {$row++}
    default {return $button}
  }
  # Rows can have different lengths, so clamp vertical moves to their last key.
  if($direction -in @([Windows.Forms.Keys]::Up,[Windows.Forms.Keys]::Down)){
    while($col -gt 0 -and !$script:visualKeyGrid.ContainsKey("$row,$col")){$col--}
  }
  if($script:visualKeyGrid.ContainsKey("$row,$col")){return $script:visualKeyGrid["$row,$col"]}
  return $button
}
$layout=@(
  @('Esc:27','F1:112','F2:113','F3:114','F4:115','F5:116','F6:117','F7:118','F8:119','F9:120','F10:121','F11:122','F12:123','PrtSc:44','Ins:45'),
  @('~:192','1:49','2:50','3:51','4:52','5:53','6:54','7:55','8:56','9:57','0:48','-:189','=:187','Bksp:8','Del:46'),
  @('Tab:9','Q:81','W:87','E:69','R:82','T:84','Y:89','U:85','I:73','O:79','P:80','[:219',']:221','Home:36','PgUp:33'),
  @('Caps:20','A:65','S:83','D:68','F:70','G:71','H:72','J:74','K:75','L:76',';:186','Quote:222','Enter:13','End:35','PgDn:34'),
  @('Shift:16','Z:90','X:88','C:67','V:86','B:66','N:78','M:77',',:188','.:190','/:191','↑:38','←:37','↓:40','→:39'),
  @('Ctrl:17','Win:91','Alt:18','Space:32','Mute:173','Vol−:174','Vol+:175','Prev:177','Play:179','Next:176','Stop:178')
)
for($row=0;$row -lt $layout.Count;$row++){
  for($col=0;$col -lt $layout[$row].Count;$col++){
    $part=$layout[$row][$col].Split(':');$key=[uint32]$part[1]
    $btn=Studio-Button $visualTab $part[0] (18+$col*54) (78+$row*38) 50 34
    $btn.Tag=$key;$script:keyButtons[[int]$key]=$btn
    $btn.Name="visualKey_${row}_${col}";$script:visualKeyGrid["$row,$col"]=$btn
    $btn.TabStop=($row -eq 0 -and $col -eq 0)
    Name-Control $btn ('按鍵 '+$part[0]) ('Key '+$part[0])
    $btn.AccessibleDescription=(L '方向鍵移動，Enter 或空白鍵選取，Tab 離開。' 'Arrows move; Enter or Space selects; Tab leaves.')
    $btn.Add_Enter({param($sender,$e) Set-VisualGridTabStop $sender})
    $btn.Add_PreviewKeyDown({param($sender,$e) if($e.KeyCode.ToString() -in @('Left','Right','Up','Down')){$e.IsInputKey=$true}})
    $btn.Add_KeyDown({
      param($sender,$e)
      if($e.KeyCode.ToString() -in @('Left','Right','Up','Down')){
        $next=Get-AdjacentVisualKey $sender $e.KeyCode
        Set-VisualGridTabStop $next;[void]$next.Focus();$e.Handled=$true;$e.SuppressKeyPress=$true
      }
    })
    $btn.Add_Click({
      param($sender,$eventArgs)
      $key=[uint32]$sender.Tag
      if($key -in @(16,17,18,91)){
        switch($key){16{$vShift.Checked=!$vShift.Checked}17{$vCtrl.Checked=!$vCtrl.Checked}18{$vAlt.Checked=!$vAlt.Checked}91{$vWin.Checked=!$vWin.Checked}};return
      }
      $mods=0;if($vCtrl.Checked){$mods+=2};if($vAlt.Checked){$mods+=1};if($vShift.Checked){$mods+=4};if($vWin.Checked){$mods+=8}
      if($script:shotHelper){$vCapture.SetCapture($key,$mods)}
      $studioStatus.Text=(L '已選擇：' 'Selected: ')+[KeySwitch21.HotkeyWindow]::Describe($key,$mods)
    })
  }
}
$vCtrl=Studio-Check $visualTab 'Ctrl' 18 310 70
$vAlt=Studio-Check $visualTab 'Alt' 94 310 70
$vShift=Studio-Check $visualTab 'Shift' 170 310 78
$vWin=Studio-Check $visualTab 'Win' 254 310 70
$vCapture=Studio-Capture $visualTab 18 343 336
$vActions=Studio-Combo $visualTab 366 343 270 @($script:shortcutActions.Keys)
$vSave=Studio-Button $visualTab (L '套用規則' 'Apply') 646 342 180 34
Style-Button $vSave $true
$null=Studio-Label $visualTab (L '搜尋規則' 'Find rules') 18 388 98 25
$vSearch=Studio-Text $visualTab 120 383 540 30
$vCount=Studio-Label $visualTab '' 674 388 152 25
$vList=Studio-List $visualTab 18 420 808 82
$vRemove=Studio-Button $visualTab (L '移除選取' 'Remove selected') 18 512 148 32
$vDuplicate=Studio-Button $visualTab (L '複製動作' 'Copy action') 174 512 146 32
$vUndo=Studio-Button $visualTab (L '復原修改' 'Undo change') 328 512 146 32
$vEnabled=Studio-Check $visualTab (L '啟用一般快捷鍵' 'Enable ordinary shortcuts') 350 310 300
$vPair=Studio-Button $visualTab (L 'Ins 截圖組合' 'Ins capture pair') 482 512 164 32
$vFn=Studio-Button $visualTab (L 'Fn 反轉設定' 'Fn calibration') 654 512 172 32
Name-Control $vSearch '搜尋一般快捷鍵' 'Search ordinary shortcuts'
$script:visualUndo=$null;$script:visibleVisualRules=@()
function Test-RuleSearch([string]$summary,[string]$query){
  # Literal words, case insensitive; never interpret user input as a wildcard/regex.
  foreach($word in ($query.Trim() -split '\s+')){
    if($word -and $summary.IndexOf($word,[StringComparison]::OrdinalIgnoreCase) -lt 0){return $false}
  }
  return $true
}
function Normal-RuleSignature($source){
  return (ConvertTo-Json -InputObject @(Get-ShortcutRules $source) -Depth 4 -Compress)
}
function Test-VisualUndo{
  return ($null -ne $script:visualUndo -and $script:visualUndo.Profile -eq $script:cfg.ActiveProfile -and $script:visualUndo.Expected -ceq (Normal-RuleSignature $script:cfg.ShortcutRules))
}
function Refresh-VisualList{
  $vList.Items.Clear();$script:visibleVisualRules=@()
  $rules=@(Get-ShortcutRules $script:cfg.ShortcutRules)
  foreach($r in $rules){
    $label=[KeySwitch21.HotkeyWindow]::Describe($r.Key,$r.Modifiers)+' → '+(Action-Name $r.Action)
    if(Test-RuleSearch ($label+' '+$r.Action) $vSearch.Text){[void]$vList.Items.Add($label);$script:visibleVisualRules+= $r}
  }
  $vCount.Text=('{0} / {1}' -f $vList.Items.Count,$rules.Count)
  $vRemove.Enabled=$false;$vDuplicate.Enabled=$false;$vUndo.Enabled=Test-VisualUndo
}
function Get-SelectedVisualRule{
  $i=$vList.SelectedIndex
  if($i -lt 0 -or $i -ge $script:visibleVisualRules.Count){return}
  $selected=$script:visibleVisualRules[$i]
  # Confirm the row still represents the exact current rule.
  $current=@(Get-ShortcutRules $script:cfg.ShortcutRules | Where-Object {$_.Key -eq $selected.Key -and $_.Modifiers -eq $selected.Modifiers -and $_.Action -ceq $selected.Action})
  if($current.Count -eq 1){return $current[0]}
}
$vSearch.Add_TextChanged({Refresh-VisualList})
Name-Control $vCapture '快捷鍵辨識，Tab 離開' 'Shortcut capture; Tab to leave'
Name-Control $vActions '要執行的動作' 'Action to perform'
Name-Control $vList '一般快捷鍵列表' 'Ordinary shortcut list' 
function Refresh-Visual{
  Refresh-VisualList
  $rules=@(Get-ShortcutRules $script:cfg.ShortcutRules)
  foreach($key in @($script:keyButtons.Keys)){
    $button=$script:keyButtons[$key];$configured=@($rules | Where-Object {$_.Key -eq $key}).Count -gt 0
    Style-Button $button $configured
    $button.AccessibleDescription=if($configured){(L '已設定快捷鍵；方向鍵移動，Enter 選取。' 'Configured shortcut; arrows move, Enter selects.')}else{(L '尚未設定；方向鍵移動，Enter 選取。' 'Not configured; arrows move, Enter selects.')}
  }
  $vEnabled.Checked=[bool]$script:cfg.ShortcutsEnabled
}
$vCapture.Add_TextChanged({
  if(!$script:shotHelper){return}
  $k=[int]$vCapture.CapturedKey
  if($k -gt 0){$studioStatus.Text=(L '目前按鍵：' 'Detected: ')+$vCapture.Text}
  if($script:keyButtons.ContainsKey($k)){
    $script:keyButtons[$k].BackColor=if($highContrast){[Drawing.SystemColors]::Highlight}else{[Drawing.Color]::FromArgb(91,141,121)}
    $script:keyButtons[$k].ForeColor=if($highContrast){[Drawing.SystemColors]::HighlightText}else{[Drawing.Color]::White}
  }
})
function Validate-ProfileRules($normal,$fnrows,$advanced){
  $issue=[KeySwitch21.HotkeyWindow]::ValidateRules([KeySwitch21.ShortcutRule[]]@($normal));if($issue){throw $issue}
  $issue=[KeySwitch21.HotkeyWindow]::ValidateFunctionRows([KeySwitch21.FunctionRowRule[]]@($fnrows),[KeySwitch21.ShortcutRule[]]@($normal));if($issue){throw $issue}
  $issue=[KeySwitch21.HotkeyWindow]::ValidateAdvanced([KeySwitch21.AdvancedRule[]]@($advanced),[KeySwitch21.ShortcutRule[]]@($normal),[KeySwitch21.FunctionRowRule[]]@($fnrows));if($issue){throw $issue}
}
# One-step undo for saved ordinary rules, in memory only. It cannot turn on any engine.
function Save-VisualRules($next,[bool]$enabled,[bool]$remember=$true){
  $next=@(Get-ShortcutRules $next)
  Validate-ProfileRules $next @(Get-FunctionRows $script:cfg.FunctionRows) @(Get-AdvancedRules $script:cfg.AdvancedRules)
  $before=@(Get-ShortcutRules $script:cfg.ShortcutRules);$oldEnabled=[bool]$script:cfg.ShortcutsEnabled
  $beforeSig=Normal-RuleSignature $before;$afterSig=Normal-RuleSignature $next
  try{$script:cfg.ShortcutRules=$next;$script:cfg.ShortcutsEnabled=$enabled;Save-Config}
  catch{$script:cfg.ShortcutRules=$before;$script:cfg.ShortcutsEnabled=$oldEnabled;Store-ActiveProfile;throw}
  if($remember -and $beforeSig -cne $afterSig){$script:visualUndo=[pscustomobject]@{Profile=$script:cfg.ActiveProfile;Before=$before;Expected=$afterSig}}
  elseif(!$remember){$script:visualUndo=$null}
  Refresh-Visual
}
function Undo-VisualRules{
  if(!(Test-VisualUndo)){throw (L '沒有可復原的修改，或設定檔已變更。' 'No available undo, or profile changed.')}
  Save-VisualRules $script:visualUndo.Before ([bool]$script:cfg.ShortcutsEnabled) $false
  $studioStatus.Text=(L '已復原規則；原啟用／暫停狀態不變。' 'Rules restored; enable and pause states unchanged.')
}
function Remove-VisualRule{
  $r=Get-SelectedVisualRule;if(!$r){return}
  $next=@(Get-ShortcutRules $script:cfg.ShortcutRules | Where-Object {!($_.Key -eq $r.Key -and $_.Modifiers -eq $r.Modifiers)})
  Save-VisualRules $next ([bool]$script:cfg.ShortcutsEnabled)
  $studioStatus.Text=(L '已移除規則，可復原。' 'Rule removed. Undo is available.')
}
function Copy-VisualDraft{
  $r=Get-SelectedVisualRule;if(!$r){return}
  $vList.ClearSelected();$vCapture.SetCapture(0,0);$vActions.SelectedItem=Action-Name $r.Action
  foreach($c in @($vCtrl,$vAlt,$vShift,$vWin)){$c.Checked=$false}
  [void]$vCapture.Focus();$studioStatus.Text=(L '動作已帶入，請指定新按鍵後套用。' 'Action copied. Choose a new shortcut and apply.')
}
# Restore only known fields. A backup is data, never executable code or authority to arm filters.
function Read-RestoreRules($record){
  foreach($entry in @(@{Name='ShortcutRules';Max=16;Keys=@('Key','Modifiers','Action')},@{Name='FunctionRows';Max=12;Keys=@('Key','ReturnKey','Action')},@{Name='AdvancedRules';Max=24;Keys=@('Key','Modifiers','Gesture','Action','Payload','Scope')})){
    $value=$record.($entry.Name)
    if(!$record.PSObject.Properties[$entry.Name] -or $value -isnot [array] -or $value.Count -gt $entry.Max){throw "Invalid backup rule list: $($entry.Name)"}
    foreach($r in $value){
      if($r -isnot [pscustomobject]){throw 'Invalid rule object.'}
      foreach($key in $entry.Keys){
        if(!$r.PSObject.Properties[$key]){throw "Missing rule field: $key"}
        if($key -in @('Key','Modifiers','ReturnKey')){
          if(($r.$key -isnot [int] -and $r.$key -isnot [long] -and $r.$key -isnot [uint32]) -or $r.$key -lt 0 -or $r.$key -gt 255){throw "Invalid numeric rule field: $key"}
        }elseif($r.$key -isnot [string]){throw "Invalid text rule field: $key"}
      }
    }
  }
  $normal=@(Get-ShortcutRules $record.ShortcutRules);$rows=@(Get-FunctionRows $record.FunctionRows);$advanced=@(Get-AdvancedRules $record.AdvancedRules)
  Validate-ProfileRules $normal $rows $advanced
  [pscustomobject]@{ShortcutRules=$normal;FunctionRows=$rows;AdvancedRules=$advanced}
}
function Convert-RestoreSettings($data,$current){
  if($data -isnot [pscustomobject] -or $data.Profiles -isnot [array] -or $data.Profiles.Count -lt 1 -or $data.Profiles.Count -gt 20){throw 'Choose a complete LAYR 3.5+ settings backup (1–20 profiles), not a portable profile.'}
  $ids=@{};$names=@{};$bindings=@{};$profiles=@()
  foreach($p in $data.Profiles){
    if($p -isnot [pscustomobject] -or $p.Id -isnot [string] -or $p.Id -notmatch '^[0-9a-fA-F]{32}$' -or $ids.ContainsKey($p.Id)){throw 'Invalid or duplicate profile ID.'}
    if($p.Name -isnot [string] -or [string]::IsNullOrWhiteSpace($p.Name) -or $p.Name.Length -gt 40 -or $p.Name -match '[\r\n\x00-\x1f]' -or $names.ContainsKey($p.Name)){throw 'Invalid or duplicate profile name.'}
    $ids[$p.Id]=$true;$names[$p.Name]=$true
    $device=if($p.DeviceId){if(!(Safe-Id $p.DeviceId)){throw 'Invalid profile device ID.'};[string]$p.DeviceId}else{''}
    $receiver=if($p.ShotReceiver){if(!(Safe-Id $p.ShotReceiver)){throw 'Invalid shortcut device ID.'};[string]$p.ShotReceiver}else{''}
    if($device){if($bindings.ContainsKey($device)){throw 'Duplicate bound device.'};$bindings[$device]=$true}
    $typed=Read-RestoreRules $p
    $profiles+= [pscustomobject]@{Id=$p.Id;Name=$p.Name;DeviceId=$device;ShortcutRules=@($typed.ShortcutRules);FunctionRows=@($typed.FunctionRows);AdvancedRules=@($typed.AdvancedRules);ShortcutsEnabled=$false;FunctionRowsEnabled=$false;AdvancedEnabled=$false;ShotOnlyUSB=(($p.ShotOnlyUSB -is [bool] -and $p.ShotOnlyUSB) -or [bool]$device);ShotReceiver=$receiver}
  }
  if($data.ActiveProfile -isnot [string] -or !$ids.ContainsKey($data.ActiveProfile) -or $data.DefaultProfile -isnot [string] -or !$ids.ContainsKey($data.DefaultProfile)){throw 'Invalid active/default profile reference.'}
  if(@($profiles | Where-Object {$_.Id -eq $data.DefaultProfile -and $_.DeviceId}).Count){throw 'Default profile cannot be bound to a device.'}
  $active=@($profiles | Where-Object {$_.Id -eq $data.ActiveProfile})[0]
  if($active.DeviceId){$active.ShotReceiver=$active.DeviceId}
  # Keep this PC's current hardware selection, login scheduling and safety state.
  $result=[pscustomobject]@{Internal=[string]$current.Internal;External=[string]$current.External;ExternalKind=[string]$current.ExternalKind;Startup=[bool]$current.Startup;Armed=$false;AutoShield=$false;AutoShieldInternal='';AutoShieldExternal='';AutoShieldKind='';AutoProfile=$false;ShotKey=0;Profiles=$profiles;ActiveProfile=$active.Id;DefaultProfile=$data.DefaultProfile;ShortcutsEnabled=$false;FunctionRowsEnabled=$false;AdvancedEnabled=$false;ShortcutRules=@($active.ShortcutRules);FunctionRows=@($active.FunctionRows);AdvancedRules=@($active.AdvancedRules);ShotOnlyUSB=$active.ShotOnlyUSB;ShotReceiver=$active.ShotReceiver;Theme='System';Language='zh-TW';AutoUpdate=$true;CaptureNotices=$true;ConnectionNotices=$true;CaptureFolder='';BrightnessGlass=$null;OnboardingSeen=$true}
  # Destination is machine-specific and must never be redirected by an imported backup.
  if($current.CaptureFolder -is [string]){$result.CaptureFolder=$current.CaptureFolder}
  $result.BrightnessGlass=Glass-SettingsRecord (Get-GlassOptions $current.BrightnessGlass)
  if($data.Theme -in @('System','Light','Dark')){$result.Theme=[string]$data.Theme}
  if($data.Language -in @('zh-TW','en-US')){$result.Language=[string]$data.Language}
  foreach($key in @('AutoUpdate','CaptureNotices','ConnectionNotices')){if($data.$key -is [bool]){$result.$key=$data.$key}}
  return $result
}
function Backup-BeforeRestore([string]$directory){
  $source=Join-Path $directory 'settings.json'
  if(!(Test-Path -LiteralPath $source)){throw 'Current settings file unavailable.'}
  if((Get-Item -LiteralPath $source -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Current settings is a link.'}
  $folder=Join-Path $directory 'settings-backups'
  if(!(Test-Path -LiteralPath $folder)){[void](New-Item -ItemType Directory -Path $folder)}
  if((Get-Item -LiteralPath $folder -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Backup directory is a link.'}
  $target=Join-Path $folder ('before-restore-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+[Guid]::NewGuid().ToString('N')+'.json')
  [IO.File]::Copy($source,$target,$false)
  if((Get-FileHash -LiteralPath $source).Hash -ne (Get-FileHash -LiteralPath $target).Hash){throw 'Pre-restore backup verification failed.'}
  return $target
}
function Get-KeyTestSummary([uint32]$key,[uint32]$mods,$settings){
  if(!$key){return '點選按鍵欄後，按下想測試的組合鍵。'}
  $matches=@()
  $matches+=('Windows: '+[KeySwitch21.HotkeyWindow]::Describe($key,$mods)+'  (VK '+$key+')')
  if(![KeySwitch21.HotkeyWindow]::AllowedKey($key,$mods)){$matches+='此組合不適合一般全域快捷鍵。'}
  foreach($r in @(Get-ShortcutRules $settings.ShortcutRules)){
    if($r.Key -eq $key -and $r.Modifiers -eq $mods){$matches+=('一般：'+(Action-Name $r.Action)+$(if(!$settings.ShortcutsEnabled){'（已停用）'}))}
  }
  if($mods -eq 0){foreach($r in @(Get-FunctionRows $settings.FunctionRows)){
    if([KeySwitch21.HotkeyWindow]::FunctionActionKey($r) -eq $key){$matches+=('功能列：'+(Action-Name $r.Action)+$(if(!$settings.FunctionRowsEnabled){'（已停用）'}))}
    if(!$r.MediaFirst -and $r.ReturnKey -eq $key){$matches+=('Fn 返回原始 '+[KeySwitch21.HotkeyWindow]::Describe($r.Key,0)+$(if(!$settings.FunctionRowsEnabled){'（已停用）'}))}
  }}
  foreach($r in @(Get-AdvancedRules $settings.AdvancedRules)){
    if($r.Key -eq $key -and $r.Modifiers -eq $mods){$matches+=('進階：'+$r.Gesture+' / '+$r.Action+$(if($r.Scope){' / '+$r.Scope})+$(if(!$settings.AdvancedEnabled){'（已停用）'}))}
  }
  if($matches.Count -eq 1 -or ($matches.Count -eq 2 -and ![KeySwitch21.HotkeyWindow]::AllowedKey($key,$mods))){$matches+='目前設定檔未配置此組合。'}
  return ($matches -join [Environment]::NewLine)
}
function New-CapturePair($source,[string]$mode='Clipboard'){
  if($mode -notin @('Clipboard','Snip')){throw 'Unsupported capture preset.'}
  $rest=@(Get-ShortcutRules $source | Where-Object {!($_.Key -eq 45 -and $_.Modifiers -in @(0,8))})
  $copy=New-Object KeySwitch21.ShortcutRule;$copy.Key=45;$copy.Modifiers=0;$copy.Action=$mode
  $save=New-Object KeySwitch21.ShortcutRule;$save.Key=45;$save.Modifiers=8;$save.Action='Save'
  @($rest)+@($copy,$save)
}
function Apply-CapturePair([string]$mode){
  try{
    $normal=@(Get-ShortcutRules $script:cfg.ShortcutRules)
    $conflicts=@($normal | Where-Object {$_.Key -eq 45 -and (($_.Modifiers -eq 0 -and $_.Action -ne $mode) -or ($_.Modifiers -eq 8 -and $_.Action -ne 'Save'))})
    if($conflicts.Count -gt 0 -and [Windows.Forms.MessageBox]::Show('要替換既有 Ins 或 Win + Ins 規則嗎？其餘規則會保留。','LAYR','YesNo','Question') -ne 'Yes'){return}
    $next=@(New-CapturePair $normal $mode)
    Validate-ProfileRules $next @(Get-FunctionRows $script:cfg.FunctionRows) @(Get-AdvancedRules $script:cfg.AdvancedRules)
    Save-VisualRules $next $true
    if(Test-Path -LiteralPath $fnPause){Remove-Item -LiteralPath $fnPause -Force}
    $studioStatus.Text=if($mode -eq 'Snip'){L 'Ins 開啟剪取工具／Win + Ins 儲存全螢幕；完成後生效。' 'Ins opens Snipping Tool; Win + Ins saves full screen.'}else{L '已設定 Ins 複製／Win + Ins 儲存；完成後生效。' 'Ins copies; Win + Ins saves. Close Studio to apply.'}
  }catch{$studioStatus.Text=$_.Exception.Message}
}
$pairMenu=New-Object Windows.Forms.ContextMenuStrip
$nativePair=$pairMenu.Items.Add((L 'Ins 剪取工具／Win + Ins 直接存檔' 'Ins Snipping Tool / Win + Ins save'))
$directPair=$pairMenu.Items.Add((L 'Ins 全螢幕複製／Win + Ins 直接存檔' 'Ins copy full screen / Win + Ins save'))
$nativePair.Add_Click({Apply-CapturePair 'Snip';Refresh-Quick})
$directPair.Add_Click({Apply-CapturePair 'Clipboard';Refresh-Quick})
$vPair.Add_Click({$pairMenu.Show($vPair,(New-Object Drawing.Point(0,$vPair.Height)))})
$vSave.Add_Click({
  try{
    if(!$vCapture.CapturedKey){throw 'Select or capture a key first.'}
    if($vCapture.MediaCommand){throw (L '僅收到應用程式指令，無法確認可攔截。' 'Application command only; interceptable key not confirmed.')}
    $r=New-Object KeySwitch21.ShortcutRule;$r.Key=$vCapture.CapturedKey;$r.Modifiers=$vCapture.CapturedModifiers;$r.Action=$script:shortcutActions[[string]$vActions.SelectedItem]
    $old=@(Get-ShortcutRules $script:cfg.ShortcutRules | Where-Object {$_.Key -eq $r.Key -and $_.Modifiers -eq $r.Modifiers})
    if($old.Count -gt 0 -and $old[0].Action -ne $r.Action -and [Windows.Forms.MessageBox]::Show((L '此組合已配對其他功能，確定替換？' 'This combination already has an action. Replace it?'),'LAYR','YesNo','Question') -ne 'Yes'){return}
    $next=@(Get-ShortcutRules $script:cfg.ShortcutRules | Where-Object {!($_.Key -eq $r.Key -and $_.Modifiers -eq $r.Modifiers)});$next+=$r
    Validate-ProfileRules $next @(Get-FunctionRows $script:cfg.FunctionRows) @(Get-AdvancedRules $script:cfg.AdvancedRules)
    Save-VisualRules $next $vEnabled.Checked
    if($vEnabled.Checked -and (Test-Path -LiteralPath $fnPause)){Remove-Item -LiteralPath $fnPause -Force}
    $studioStatus.Text=(L '已儲存，關閉工作室後生效。' 'Saved. Applies when Studio closes.')
  }catch{$studioStatus.Text=$_.Exception.Message}
})
$vList.Add_SelectedIndexChanged({
  $r=Get-SelectedVisualRule;$vRemove.Enabled=[bool]$r;$vDuplicate.Enabled=[bool]$r
  if(!$r){return}
  $vCapture.SetCapture($r.Key,$r.Modifiers);$vActions.SelectedItem=Action-Name $r.Action
})
$vRemove.Add_Click({try{Remove-VisualRule}catch{$studioStatus.Text=$_.Exception.Message}})
$vDuplicate.Add_Click({Copy-VisualDraft})
$vUndo.Add_Click({try{Undo-VisualRules}catch{$studioStatus.Text=$_.Exception.Message}})
$vEnabled.Add_Click({
  try{if($vEnabled.Checked -and (Test-Path -LiteralPath $fnPause)){Remove-Item -LiteralPath $fnPause -Force};$script:cfg.ShortcutsEnabled=$vEnabled.Checked;Save-Config}catch{$studioStatus.Text=$_.Exception.Message}
})
$vFn.Add_Click({
  # Keep Studio's editing boundary across the nested modal.
  try{Open-QuickEditor 'Fn' $null}finally{$script:shortcutEditing=$true;if($script:shotHelper){$script:shotHelper.Stop()};Refresh-Visual}
})
# Profiles
$null=Studio-Label $profileTab (L '鍵盤設定檔' 'Keyboard profiles') 18 18 790 34
$pList=Studio-List $profileTab 18 62 808 153
$pDevice=Studio-Combo $profileTab 18 226 576 @()
$pDevice.DisplayMember='Display';$pDevice.DropDownWidth=1000
$pScan=Studio-Button $profileTab (L '掃描已連線鍵盤' 'Scan connected keyboards') 606 225 220 32
$pDeviceStatus=Studio-Label $profileTab (L '選擇已連線 USB／藍牙裝置，再綁定至設定檔。' 'Select a connected USB/Bluetooth device to bind.') 18 263 808 24
$null=Studio-Label $profileTab (L '新設定檔名稱' 'New profile name') 18 290 800 23
$pName=Studio-Text $profileTab 18 318 405 30
Name-Control $pList '鍵盤設定檔列表' 'Keyboard profile list'
Name-Control $pDevice '要綁定的外接鍵盤' 'External keyboard to bind'
Name-Control $pName '新設定檔名稱' 'New profile name'
$pNew=Studio-Button $profileTab (L '新增空白' 'New blank') 435 316 185 34
$pClone=Studio-Button $profileTab (L '複製目前' 'Clone active') 632 316 194 34
$pUse=Studio-Button $profileTab (L '切換選取' 'Activate') 18 364 185 34
$pBind=Studio-Button $profileTab (L '綁定選取的鍵盤' 'Bind selected device') 215 364 239 34
$pUnbind=Studio-Button $profileTab (L '解除綁定' 'Unbind') 466 364 168 34
$pDelete=Studio-Button $profileTab (L '刪除設定檔' 'Delete profile') 646 364 180 34
$pImport=Studio-Button $profileTab (L '匯入 JSON' 'Import JSON') 18 411 185 34
$pExport=Studio-Button $profileTab (L '匯出目前 JSON' 'Export active JSON') 215 411 239 34
$pTemplate=Studio-Button $profileTab (L '從範本建立…' 'Create from template…') 466 411 360 34
$pAuto=Studio-Check $profileTab (L '依鍵盤自動切換（無匹配回 Default，多把匹配時暫停）' 'Auto-switch: one match; fallback Default; multiple matches pause') 18 461 808
$null=Studio-Label $profileTab (L '設定檔只變更全域快捷鍵，不區分哪把鍵盤的按鍵；不會啟用 HP 屏蔽。多把已綁定鍵盤同時連線時暫停，自行切換可退出自動模式。' 'Profiles change global shortcuts, not per-device input; never arm HP blocking. Multiple matches pause; manual selection exits auto mode.') 18 501 808 48
# Resolve all relevant endpoints by exact instance ID, never by friendly name.
function Resolve-ProfileRoute($profiles,$devices,[string]$defaultId,[bool]$bluetoothFresh){
  $bound=@($profiles | Where-Object {$_.DeviceId})
  if(@($profiles | Where-Object {$_.Id -eq $defaultId -and !$_.DeviceId}).Count -ne 1){return [pscustomobject]@{State='Unknown';Id='';Bluetooth=$false}}
  $matches=@()
  foreach($p in $bound){
    if(!(Safe-Id $p.DeviceId)){return [pscustomobject]@{State='Unknown';Id='';Bluetooth=$false}}
    $exact=@($devices | Where-Object {$_.InstanceId -eq $p.DeviceId -and $_.Kind -in @('USB','Bluetooth')})
    if($exact.Count -gt 1){return [pscustomobject]@{State='Ambiguous';Id='';Bluetooth=$false}}
    if($exact.Count -eq 1){
      if($exact[0].Kind -eq 'Bluetooth' -and !$bluetoothFresh){return [pscustomobject]@{State='Unknown';Id='';Bluetooth=$true}}
      if($exact[0].Connected){$matches+= [pscustomobject]@{Id=$p.Id;Bluetooth=($exact[0].Kind -eq 'Bluetooth')}}
    }
  }
  if($matches.Count -gt 1){return [pscustomobject]@{State='Ambiguous';Id='';Bluetooth=$false}}
  if($matches.Count -eq 1){return [pscustomobject]@{State='Bound';Id=$matches[0].Id;Bluetooth=$matches[0].Bluetooth}}
  return [pscustomobject]@{State='Default';Id=$defaultId;Bluetooth=$false}
}
function Test-ProfileGate{
  if(!$script:cfg.AutoProfile){return $true}
  $age=Observation-AgeMs $script:profileProofAt ([Diagnostics.Stopwatch]::GetTimestamp())
  $wasConfirmed=$script:profileGate
  if(!$script:profileGate -or $script:profileConfirmedId -ne $script:cfg.ActiveProfile -or $age -lt 0 -or $age -gt 3000 -or ($script:profileBluetooth -and ![KeySwitch22.DeviceProbe]::BluetoothStatusFresh())){
    $script:profileGate=$false
    if($wasConfirmed){$script:profileCandidate='';$script:profileCandidateAt=0L}
    return $false
  }
  return $true
}
function Invalidate-ProfileRoute{
  $script:profileRevision++;$script:profileGate=$false;$script:profileCandidate='';$script:profileProofAt=0L;$script:profileCandidateAt=0L
  $script:profileLast=0L
}
function Refresh-Profiles{
  $pList.Items.Clear()
  foreach($p in @($script:cfg.Profiles)){
    $mark=if($p.Id -eq $script:cfg.ActiveProfile){'● '}else{'○ '}
    $bound=if($p.DeviceId){
      $live=@($pDevice.Items | Where-Object {$_.Id -eq $p.DeviceId})
      if($live.Count -eq 1){'  ·  '+$live[0].Display}else{'  ·  '+(L '已綁定（尚未確認連線）' 'Bound (not verified connected)')}
    }else{''}
    [void]$pList.Items.Add($mark+$p.Name+$bound)
    if($p.Id -eq $script:cfg.ActiveProfile){$pList.SelectedIndex=$pList.Items.Count-1}
  }
  $pAuto.Checked=[bool]$script:cfg.AutoProfile
}
function Selected-Profile{if($pList.SelectedIndex -lt 0){throw 'Select a profile.'};@($script:cfg.Profiles)[$pList.SelectedIndex]}
function New-TemplateProfile([string]$name,[string]$template){
  Validate-ProfileName $name
  $data=switch($template){
    'Capture' {@(@{Key=45;Modifiers=0;Action='Clipboard'},@{Key=45;Modifiers=8;Action='Save'});break}
    'Snip' {@(@{Key=45;Modifiers=0;Action='Snip'},@{Key=45;Modifiers=8;Action='Save'});break}
    'Media' {@(@{Key=118;Modifiers=3;Action='VolumeDown'},@{Key=119;Modifiers=3;Action='VolumeUp'},@{Key=120;Modifiers=3;Action='Mute'},@{Key=121;Modifiers=3;Action='PlayPause'});break}
    'Work' {@(@{Key=116;Modifiers=3;Action='Calculator'},@{Key=117;Modifiers=3;Action='Explorer'},@{Key=118;Modifiers=3;Action='Settings'});break}
    default {throw 'Unknown template.'}
  }
  $p=New-Profile $name $false
  $p.ShortcutRules=@(Get-ShortcutRules $data)
  Validate-ProfileRules $p.ShortcutRules @() @()
  return $p
}
function Add-TemplateProfile([string]$template,[string]$suggested){
  $name=$pName.Text.Trim()
  if(!$name){
    $name=$suggested;$n=2
    while(@($script:cfg.Profiles | Where-Object {$_.Name -eq $name}).Count){$name=$suggested+' '+$n;$n++}
  }
  $p=New-TemplateProfile $name $template
  $before=@($script:cfg.Profiles)
  try{$script:cfg.Profiles=@($before)+@($p);Save-Config}
  catch{$script:cfg.Profiles=$before;throw}
  Refresh-Profiles
  for($i=0;$i -lt $script:cfg.Profiles.Count;$i++){if($script:cfg.Profiles[$i].Id -eq $p.Id){$pList.SelectedIndex=$i;break}}
  $pName.Clear()
  $studioStatus.Text=(L '已建立停用的範本設定檔；檢查後切換並手動啟用。' 'Template created disabled; review, activate profile, then enable manually.')
}
$templateMenu=New-Object Windows.Forms.ContextMenuStrip
foreach($spec in @(
  [pscustomobject]@{Id='Capture';Name=(L '全螢幕截圖' 'Full-screen capture');Label=(L '全螢幕截圖：Ins / Win+Ins' 'Full-screen capture: Ins / Win+Ins')},
  [pscustomobject]@{Id='Snip';Name=(L '原生剪取' 'Snipping Tool');Label=(L '原生剪取：Ins / Win+Ins' 'Snipping Tool: Ins / Win+Ins')},
  [pscustomobject]@{Id='Media';Name=(L '媒體控制' 'Media control');Label=(L '媒體控制：Ctrl+Alt+F7–F10' 'Media control: Ctrl+Alt+F7–F10')},
  [pscustomobject]@{Id='Work';Name=(L '日常工作' 'Everyday work');Label=(L '日常工作：Ctrl+Alt+F5–F7' 'Everyday work: Ctrl+Alt+F5–F7')}
)){
  $item=$templateMenu.Items.Add($spec.Label);$item.Tag=$spec
  $item.Add_Click({param($sender,$e) try{Add-TemplateProfile $sender.Tag.Id $sender.Tag.Name}catch{$studioStatus.Text=$_.Exception.Message}})
}
$pTemplate.Add_Click({$templateMenu.Show($pTemplate,(New-Object Drawing.Point(0,$pTemplate.Height)))})
function Add-NewProfile([bool]$clone){
  try{$name=$pName.Text.Trim();Validate-ProfileName $name;Store-ActiveProfile;$p=New-Profile $name $clone;$script:cfg.Profiles=@($script:cfg.Profiles)+@($p);$script:cfg.AutoProfile=$false;Switch-Profile $p.Id;Refresh-Studio;$pName.Clear()}catch{$studioStatus.Text=$_.Exception.Message}
}
$pNew.Add_Click({Add-NewProfile $false});$pClone.Add_Click({Add-NewProfile $true})
$pUse.Add_Click({try{$p=Selected-Profile;$script:cfg.AutoProfile=$false;Switch-Profile $p.Id;Save-Config;Refresh-Studio}catch{$studioStatus.Text=$_.Exception.Message}})
$pBind.Add_Click({
  try{
    $p=Selected-Profile
    if($p.Id -eq $script:cfg.DefaultProfile){throw 'Default is the unbound fallback. Create another profile first.'}
    $choice=$pDevice.SelectedItem
    if(!$choice -or $choice.Kind -notin @('USB','Bluetooth') -or !(Safe-Id $choice.Id) -or ((Get-Date)-$script:profileDeviceChecked).TotalSeconds -gt 15 -or ((Get-Date)-$script:profileDeviceChecked).TotalSeconds -lt 0){throw '請重新掃描並選擇已連線的 USB／藍牙鍵盤。'}
    if($choice.Kind -eq 'Bluetooth' -and ![KeySwitch22.DeviceProbe]::BluetoothConnected($choice.ContainerId)){throw '藍牙連線已無法確認，請重新掃描。'}
    $id=$choice.Id
    if(@($script:cfg.Profiles | Where-Object {$_.Id -ne $p.Id -and $_.DeviceId -eq $id}).Count){throw 'This device is already assigned.'}
    $p.DeviceId=$id;$p.ShotReceiver=$id;$p.ShotOnlyUSB=$true
    if($p.Id -eq $script:cfg.ActiveProfile){$script:cfg.ShotReceiver=$id;$script:cfg.ShotOnlyUSB=$true}
    Invalidate-ProfileRoute;Save-Config;Refresh-Profiles
  }catch{$studioStatus.Text=$_.Exception.Message}
})
$pUnbind.Add_Click({
  try{Invalidate-ProfileRoute;$p=Selected-Profile;$p.DeviceId='';$p.ShotReceiver='';$p.ShotOnlyUSB=$false;if($p.Id -eq $script:cfg.ActiveProfile){$script:cfg.ShotReceiver='';$script:cfg.ShotOnlyUSB=$false};Save-Config;Refresh-Profiles}catch{$studioStatus.Text=$_.Exception.Message}
})
$pDelete.Add_Click({
  try{
    $p=Selected-Profile;if($p.Id -eq $script:cfg.DefaultProfile){throw 'Default profile cannot be deleted.'}
    if([Windows.Forms.MessageBox]::Show((L '刪除此設定檔？' 'Delete this profile?'),'LAYR','YesNo','Question') -ne 'Yes'){return}
    if($p.Id -eq $script:cfg.ActiveProfile){Switch-Profile $script:cfg.DefaultProfile}
    $script:cfg.Profiles=@($script:cfg.Profiles | Where-Object {$_.Id -ne $p.Id});Invalidate-ProfileRoute;Save-Config;Refresh-Studio
  }catch{$studioStatus.Text=$_.Exception.Message}
})
$pAuto.Add_Click({
  Invalidate-ProfileRoute
  try{if($pAuto.Checked -and @($script:cfg.Profiles | Where-Object {$_.DeviceId}).Count -eq 0){$pAuto.Checked=$false;throw 'Bind at least one non-default profile first.'};if($pAuto.Checked -and (Test-Path -LiteralPath $fnPause)){Remove-Item -LiteralPath $fnPause -Force};$script:cfg.AutoProfile=$pAuto.Checked;Save-Config}catch{$studioStatus.Text=$_.Exception.Message}
})
$script:profileDeviceTask=$null;$script:profileDeviceStarted=[DateTime]::MinValue;$script:profileDeviceChecked=[DateTime]::MinValue
$pDeviceTimer=New-Object Windows.Forms.Timer;$pDeviceTimer.Interval=200
$pScan.Add_Click({
  if(!$script:probeReady -or $script:profileDeviceTask){return}
  $pDevice.Items.Clear();$pDeviceStatus.Text='正在掃描已連線鍵盤…';$pScan.Enabled=$false
  $script:profileDeviceStarted=Get-Date;$script:profileDeviceRevision=$script:profileRevision
  try{$script:profileDeviceTask=[KeySwitch22.DeviceProbe]::SnapshotAsync()}catch{$pScan.Enabled=$true;$pDeviceStatus.Text=$_.Exception.Message}
})
$pDeviceTimer.Add_Tick({
  if(!$script:profileDeviceTask){return}
  $age=((Get-Date)-$script:profileDeviceStarted).TotalMilliseconds
  if(!$script:profileDeviceTask.IsCompleted){
    if($age -gt 3000){$pDeviceStatus.Text='掃描逾時；等待背景掃描結束後可重試。'}
    return
  }
  $task=$script:profileDeviceTask;$script:profileDeviceTask=$null;$pScan.Enabled=$true
  try{
    $pDevice.Items.Clear()
    if($age -lt 0 -or $age -gt 3000 -or $script:profileDeviceRevision -ne $script:profileRevision){throw '掃描過期或裝置已變更，請重試。'}
    foreach($d in @($task.Result | Where-Object {$_.Kind -in @('USB','Bluetooth') -and $_.Connected -and (Safe-Id $_.InstanceId)})){
      [void]$pDevice.Items.Add([pscustomobject]@{Id=$d.InstanceId;Kind=$d.Kind;ContainerId=$d.ContainerId;Display=("[$($d.Kind)] $($d.FriendlyName) · $($d.InstanceId)")})
    }
    $script:profileDeviceChecked=Get-Date
    if($pDevice.Items.Count -eq 1){$pDevice.SelectedIndex=0}
    $pDeviceStatus.Text="已找到 $($pDevice.Items.Count) 個鍵盤介面；選擇後綁定。"
    Refresh-Profiles
  }catch{$pDeviceStatus.Text=$_.Exception.Message}
})
$pDeviceTimer.Start()
$pExport.Add_Click({
  $dlg=New-Object Windows.Forms.SaveFileDialog;$dlg.Filter='JSON (*.json)|*.json';$dlg.FileName='LAYR-profile.json'
  try{
    if($dlg.ShowDialog($studio) -eq 'OK'){
      Store-ActiveProfile;$p=Find-Profile $script:cfg.ActiveProfile
      # Exclude attached device identities, enable flags and local paths/quick text from portable files by default.
      $portable=@($p.AdvancedRules | Where-Object {$_.Action -notin @('Launch','LaunchApp','Text')})
      $out=[pscustomobject]@{Schema='KeyRelay.Profile.1';Name=$p.Name;ShortcutRules=@($p.ShortcutRules);FunctionRows=@($p.FunctionRows | Where-Object {$_.Action -ne 'LaunchApp'});AdvancedRules=$portable}
      $out | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $dlg.FileName -Encoding UTF8
      $studioStatus.Text=(L '已匯出（排除啟動路徑與快捷文字）。' 'Exported (launch paths and quick text excluded).')
    }
  }catch{$studioStatus.Text=$_.Exception.Message}finally{$dlg.Dispose()}
})
$pImport.Add_Click({
  $dlg=New-Object Windows.Forms.OpenFileDialog;$dlg.Filter='JSON (*.json)|*.json'
  try{
    if($dlg.ShowDialog($studio) -ne 'OK'){return}
    if((Get-Item -LiteralPath $dlg.FileName).Length -gt 262144){throw 'Profile file too large.'}
    $data=Get-Content -LiteralPath $dlg.FileName -Raw -Encoding UTF8 | ConvertFrom-Json
    if($data.Schema -ne 'KeyRelay.Profile.1'){throw 'Unsupported profile schema.'}
    $name=([string]$data.Name).Trim();if(@($script:cfg.Profiles | Where-Object {$_.Name -eq $name}).Count){$name=($name.Substring(0,[Math]::Min(25,$name.Length))+' imported '+(Get-Date -Format 'HHmmss'))}
    Validate-ProfileName $name
    $normal=@(Get-ShortcutRules $data.ShortcutRules);$fnrows=@(Get-FunctionRows @($data.FunctionRows | Where-Object {$_.Action -ne 'LaunchApp'}))
    $adv=@(Get-AdvancedRules @($data.AdvancedRules | Where-Object {$_.Action -notin @('Launch','LaunchApp','Text')}))
    Validate-ProfileRules $normal $fnrows $adv
    $p=New-Profile $name $false;$p.ShortcutRules=$normal;$p.FunctionRows=$fnrows;$p.AdvancedRules=$adv
    $script:cfg.Profiles=@($script:cfg.Profiles)+@($p);Save-Config;Refresh-Profiles;$studioStatus.Text=(L '匯入完成；所有規則停用，請檢查後手動啟用。' 'Imported disabled. Review before enabling.')
  }catch{$studioStatus.Text=$_.Exception.Message}finally{$dlg.Dispose()}
})
# Advanced hotkeys editor
$null=Studio-Label $advancedTab (L '雙擊、長按及依應用程式啟用的快捷鍵' 'Double press, long press and application-scoped shortcuts') 18 12 808 32
$null=Studio-Label $advancedTab (L '搜尋規則' 'Find rules') 18 54 98 25
$aSearch=Studio-Text $advancedTab 120 50 540 30
$aCount=Studio-Label $advancedTab '' 674 54 152 25
$aList=Studio-List $advancedTab 18 86 808 96
Name-Control $aSearch '搜尋進階快捷鍵' 'Search advanced shortcuts'
$null=Studio-Label $advancedTab (L '按鍵／組合鍵' 'Key / chord') 18 193 250 22
$null=Studio-Label $advancedTab (L '觸發方式' 'Trigger') 292 193 165 22
$null=Studio-Label $advancedTab (L '動作' 'Action') 478 193 348 22
$aCapture=Studio-Capture $advancedTab 18 217 260
$aGesture=Studio-Combo $advancedTab 292 217 172 @('Press','Double','Hold')
$script:advActions=[ordered]@{}
foreach($name in $script:shortcutActions.Keys){$script:advActions[$name]=$script:shortcutActions[$name]}
$script:advActions[(L '啟動已安裝的應用程式' 'Launch installed app')]='LaunchApp'
$script:advActions[(L '啟動應用程式（選擇 EXE）' 'Launch app (EXE)')]='Launch'
$script:advActions[(L '輸入快捷文字' 'Insert text')]='Text'
$script:advActions[(L '執行動作序列' 'Action sequence')]='Macro'
$aAction=Studio-Combo $advancedTab 478 217 348 @($script:advActions.Keys)
$null=Studio-Label $advancedTab (L '限定前景應用程式（例如 notepad.exe；留白為全域）' 'Foreground app (e.g. notepad.exe; blank = global)') 18 260 808 23
$aScope=Studio-Text $advancedTab 18 285 808 30
$null=Studio-Label $advancedTab (L '動作參數：點「選擇應用程式」，或設定 EXE／文字／巨集（最多 5 步）' 'Payload: pick an app, or set an EXE / text / macro (max 5 steps)') 18 325 808 25
$aPayload=Studio-Text $advancedTab 18 351 650 75 $true
$aPick=Studio-Button $advancedTab (L '選擇應用程式' 'Choose app') 680 351 146 25
$aBrowse=Studio-Button $advancedTab (L '選擇 EXE' 'Browse EXE') 680 377 146 25
$aMacro=Studio-Button $advancedTab (L '巨集範例' 'Macro sample') 680 403 146 25
$null=Studio-Label $advancedTab (L 'Double：420ms 內按兩次；Hold：650ms。未達條件時快捷鍵仍被保留，不傳出原按鍵。' 'Double: 420ms; Hold: 650ms. A reserved advanced shortcut does not pass through if the gesture fails.') 18 432 808 38
$aAdd=Studio-Button $advancedTab (L '新增規則' 'Add rule') 18 472 150 32
$aEdit=Studio-Button $advancedTab (L '更新選取' 'Update selected') 176 472 150 32
$aDel=Studio-Button $advancedTab (L '移除選取' 'Remove selected') 334 472 150 32
$aDuplicate=Studio-Button $advancedTab (L '複製草稿' 'Copy draft') 492 472 158 32
$aUndo=Studio-Button $advancedTab (L '復原草稿' 'Undo draft') 658 472 168 32
$aEnabled=Studio-Check $advancedTab (L '啟用進階快捷鍵' 'Enable advanced shortcuts') 18 515 300
$aApply=Studio-Button $advancedTab (L '儲存並套用' 'Save and apply') 646 510 180 34
Name-Control $aList '進階快捷鍵列表' 'Advanced shortcut list'
Name-Control $aCapture '進階組合鍵辨識，Tab 離開' 'Advanced shortcut capture; Tab to leave'
Name-Control $aGesture '進階觸發方式' 'Gesture'
Name-Control $aAction '進階動作' 'Advanced action'
Name-Control $aScope '限定前景應用程式' 'Foreground application scope'
Name-Control $aPayload '進階動作參數' 'Action parameters' 
Style-Button $aApply $true
$script:editAdv=@();$script:visibleAdvancedIndexes=@();$script:advancedUndo=$null
function Advanced-Name($id){foreach($name in $script:advActions.Keys){if($script:advActions[$name] -eq $id){return $name}};return $id}
function Render-Advanced{
  $aList.Items.Clear();$script:visibleAdvancedIndexes=@()
  for($i=0;$i -lt $script:editAdv.Count;$i++){
    $r=$script:editAdv[$i]
    $scope=if($r.Scope){$r.Scope}else{'Global'}
    $label=('{0} · {1} → {2}  [{3}]' -f [KeySwitch21.HotkeyWindow]::Describe($r.Key,$r.Modifiers),$r.Gesture,(Advanced-Name $r.Action),$scope)
    # Do not include private payloads (quick text, paths or macros) in the search.
    if(Test-RuleSearch ($label+' '+$r.Action) $aSearch.Text){[void]$aList.Items.Add($label);$script:visibleAdvancedIndexes+=$i}
  }
  $aCount.Text=('{0} / {1}' -f $aList.Items.Count,$script:editAdv.Count)
  $aEdit.Enabled=$false;$aDel.Enabled=$false;$aDuplicate.Enabled=$false;$aUndo.Enabled=($null -ne $script:advancedUndo)
}
function Get-SelectedAdvancedIndex{
  $idx=$aList.SelectedIndex
  if($idx -lt 0 -or $idx -ge $script:visibleAdvancedIndexes.Count){return -1}
  return [int]$script:visibleAdvancedIndexes[$idx]
}
function Set-AdvancedDraft($next){
  $script:advancedUndo=[pscustomobject]@{Profile=$script:cfg.ActiveProfile;Before=@(Get-AdvancedRules $script:editAdv)}
  $script:editAdv=@(Get-AdvancedRules $next);Render-Advanced
}
function Undo-AdvancedDraft{
  if($null -eq $script:advancedUndo -or $script:advancedUndo.Profile -ne $script:cfg.ActiveProfile){return}
  $script:editAdv=@(Get-AdvancedRules $script:advancedUndo.Before);$script:advancedUndo=$null;Render-Advanced
  $studioStatus.Text=(L '草稿已復原；尚未儲存。' 'Draft restored; not saved.')
}
function Copy-AdvancedDraft{
  $idx=Get-SelectedAdvancedIndex;if($idx -lt 0){return}
  $r=$script:editAdv[$idx];$aList.ClearSelected();$aCapture.SetCapture(0,0);$aGesture.SelectedItem=$r.Gesture;$aAction.SelectedItem=Advanced-Name $r.Action;$aScope.Text=$r.Scope;$aPayload.Text=$r.Payload
  [void]$aCapture.Focus();$studioStatus.Text=(L '草稿已帶入；指定新按鍵、按新增規則，再儲存套用。' 'Draft copied. Choose a new key, add, then save.')
}
function Remove-AdvancedDraft{
  $idx=Get-SelectedAdvancedIndex;if($idx -lt 0){return}
  Set-AdvancedDraft @(for($i=0;$i -lt $script:editAdv.Count;$i++){if($i -ne $idx){$script:editAdv[$i]}})
}
$aSearch.Add_TextChanged({Render-Advanced})
function Load-Advanced{
  $script:advancedUndo=$null;$script:editAdv=@(Get-AdvancedRules $script:cfg.AdvancedRules);Render-Advanced;$aEnabled.Checked=[bool]$script:cfg.AdvancedEnabled
  $aCapture.SetCapture(0,0);$aScope.Clear();$aPayload.Clear()
}
function Edit-Advanced([bool]$replace){
  try{
    if(!$aCapture.CapturedKey){throw 'Capture a shortcut first.'}
    if($aCapture.MediaCommand){throw (L '僅收到應用程式指令，無法確認可攔截。' 'Application command only; interceptable key not confirmed.')}
    $r=New-Object KeySwitch21.AdvancedRule
    $r.Key=$aCapture.CapturedKey;$r.Modifiers=$aCapture.CapturedModifiers;$r.Gesture=[string]$aGesture.SelectedItem;$r.Action=$script:advActions[[string]$aAction.SelectedItem];$r.Scope=$aScope.Text.Trim()
    $r.Payload=if($r.Action -in @('Launch','LaunchApp','Macro')){$aPayload.Text.Trim()}elseif($r.Action -eq 'Text'){$aPayload.Text}else{''}
    $next=@(Get-AdvancedRules $script:editAdv)
    if($replace){$idx=Get-SelectedAdvancedIndex;if($idx -lt 0){throw 'Select a rule to update.'};$next[$idx]=$r}else{$next+=$r}
    Validate-ProfileRules @(Get-ShortcutRules $script:cfg.ShortcutRules) @(Get-FunctionRows $script:cfg.FunctionRows) $next
    if($r.Action -eq 'Launch' -and !(Test-Path -LiteralPath $r.Payload -PathType Leaf)){throw 'Application file does not exist.'}
    Set-AdvancedDraft $next;$studioStatus.Text=(L '規則已加入；請按儲存並套用。' 'Rule edited. Save to apply.')
  }catch{$studioStatus.Text=$_.Exception.Message}
}
$aAdd.Add_Click({Edit-Advanced $false});$aEdit.Add_Click({Edit-Advanced $true})
$aDel.Add_Click({Remove-AdvancedDraft})
$aDuplicate.Add_Click({Copy-AdvancedDraft})
$aUndo.Add_Click({Undo-AdvancedDraft})
$aList.Add_SelectedIndexChanged({
  $idx=Get-SelectedAdvancedIndex;$aEdit.Enabled=($idx -ge 0);$aDel.Enabled=($idx -ge 0);$aDuplicate.Enabled=($idx -ge 0)
  if($idx -ge 0){$r=$script:editAdv[$idx];$aCapture.SetCapture($r.Key,$r.Modifiers);$aGesture.SelectedItem=$r.Gesture;$aAction.SelectedItem=Advanced-Name $r.Action;$aScope.Text=$r.Scope;$aPayload.Text=$r.Payload}
})
$script:appScanTask=$null
function Open-InstalledAppPicker($owner=$studio){
  $dlg=New-Object Windows.Forms.Form
  $dlg.Text=(L 'LAYR｜選擇已安裝的應用程式' 'LAYR | Choose installed app')
  $dlg.ClientSize=New-Object Drawing.Size(540,440);$dlg.StartPosition='CenterParent'
  $dlg.Font=$f.Font;$dlg.BackColor=$baseColor;$dlg.ForeColor=$ink;$dlg.AutoScaleMode='Dpi';$dlg.MinimizeBox=$false
  Enable-WindowFit $dlg
  $null=Studio-Label $dlg (L '搜尋名稱，例如 Spotify、Chrome、Discord' 'Search by name, e.g. Spotify, Chrome, Discord') 18 14 504 26
  $find=Studio-Text $dlg 18 43 504 30
  $list=Studio-List $dlg 18 85 504 285
  $info=Studio-Label $dlg (L '正在讀取 Windows 應用程式清單…' 'Loading Windows apps…') 18 373 504 23
  $ok=Studio-Button $dlg (L '選擇' 'Choose') 18 400 118 30
  $cancel=Studio-Button $dlg (L '取消' 'Cancel') 404 400 118 30
  $ok.Enabled=$false;$ok.DialogResult='OK';$cancel.DialogResult='Cancel';$dlg.AcceptButton=$ok;$dlg.CancelButton=$cancel
  Name-Control $find '搜尋應用程式' 'Search installed apps'
  Name-Control $list '已安裝的應用程式' 'Installed applications'
  $model=[pscustomobject]@{Apps=@();Started=[DateTime]::UtcNow}
  $refresh={
    $list.BeginUpdate()
    try{
      $list.Items.Clear()
      foreach($app in [KeySwitch21.HotkeyWindow]::FilterInstalledApps([KeySwitch21.InstalledAppInfo[]]$model.Apps,$find.Text)){[void]$list.Items.Add($app)}
      $ok.Enabled=$false
      $info.Text=("{0} / {1}" -f $list.Items.Count,$model.Apps.Count)
    }finally{$list.EndUpdate()}
  }.GetNewClosure()
  $find.Add_TextChanged($refresh)
  $list.Add_SelectedIndexChanged({$ok.Enabled=($null -ne $list.SelectedItem)}.GetNewClosure())
  $list.Add_DoubleClick({if($list.SelectedItem){$dlg.DialogResult='OK';$dlg.Close()}}.GetNewClosure())
  $clock=New-Object Windows.Forms.Timer;$clock.Interval=120
  try{
    # Reuse unfinished scans after cancellation; no unbounded background retries.
    if(!$script:appScanTask -or $script:appScanTask.IsCompleted){$script:appScanTask=[KeySwitch21.HotkeyWindow]::ScanInstalledAppsAsync()}
    $task=$script:appScanTask
    $clock.Add_Tick({
      if($task.IsCompleted){
        $clock.Stop()
        try{$model.Apps=@($task.GetAwaiter().GetResult());& $refresh}
        catch{$info.Text='Windows app list unavailable / 無法讀取應用程式清單';$ok.Enabled=$false}
      }elseif(([DateTime]::UtcNow-$model.Started).TotalSeconds -ge 12){
        $clock.Stop();$info.Text='讀取逾時，可取消並使用 EXE / Scan timed out';$ok.Enabled=$false
      }
    }.GetNewClosure())
    $clock.Start()
    if($dlg.ShowDialog($owner) -eq 'OK' -and $list.SelectedItem){return $list.SelectedItem}
  }finally{$clock.Stop();$clock.Dispose();$dlg.Dispose()}
}
$aAction.Add_SelectedIndexChanged({
  $installed=($script:advActions[[string]$aAction.SelectedItem] -eq 'LaunchApp')
  $aPayload.ReadOnly=$installed
  if($installed){$aPayload.Clear();$studioStatus.Text=(L '請點「選擇應用程式」從 Windows 清單挑選。' 'Click Choose app to select from the Windows list.')}
})
$aPick.Add_Click({
  try{
    $app=Open-InstalledAppPicker
    if($app){$aAction.SelectedItem=Advanced-Name 'LaunchApp';$aPayload.Text=$app.Id;$studioStatus.Text=((L '已選取：' 'Selected: ')+$app.Name+(L '；新增規則後再儲存並套用。' '; add the rule and save.'))}
  }catch{$studioStatus.Text=$_.Exception.Message}
})
$aBrowse.Add_Click({
  $dlg=New-Object Windows.Forms.OpenFileDialog;$dlg.Filter='Windows application (*.exe)|*.exe'
  try{if($dlg.ShowDialog($studio) -eq 'OK'){$aPayload.Text=$dlg.FileName;$aAction.SelectedItem=Advanced-Name 'Launch'}}finally{$dlg.Dispose()}
})
$aMacro.Add_Click({$aAction.SelectedItem=Advanced-Name 'Macro';$aPayload.Text='VolumeDown;Save';$studioStatus.Text='Built-in codes: Clipboard, Save, VolumeUp, VolumeDown, Mute, PlayPause, Previous, Next, Calculator, Explorer, BrightnessUp, BrightnessDown'})
$aApply.Add_Click({
  try{
    Validate-ProfileRules @(Get-ShortcutRules $script:cfg.ShortcutRules) @(Get-FunctionRows $script:cfg.FunctionRows) $script:editAdv
    if($aEnabled.Checked -and @($script:editAdv | Where-Object {$_.Action -in @('Launch','LaunchApp','Text','Macro')}).Count -gt 0){
      if([Windows.Forms.MessageBox]::Show((L '進階動作可能啟動程式、輸入文字或截圖。請確認所有規則皆由你設定；快捷文字以本機明文儲存，請勿存放密碼。' 'Advanced actions may launch apps, type text or capture screens. Review every rule. Text is stored locally in plain text; do not store passwords.'),'LAYR','YesNo','Warning') -ne 'Yes'){return}
    }
    if($aEnabled.Checked -and (Test-Path -LiteralPath $fnPause)){Remove-Item -LiteralPath $fnPause -Force}
    $script:cfg.AdvancedRules=@($script:editAdv);$script:cfg.AdvancedEnabled=$aEnabled.Checked;Save-Config;$script:advancedUndo=$null;$aUndo.Enabled=$false
    $studioStatus.Text=(L '已儲存，關閉工作室後生效。' 'Saved. Applies when Studio closes.')
  }catch{$studioStatus.Text=$_.Exception.Message}
})
# Everyday setup: one editor, one save, no manual VK codes or redundant enable button.
$quickHeading=Studio-Label $quickTab (L '讓鍵盤照你的方式運作' 'Make your keyboard work your way') 18 16 808 36
$quickHeading.Font=New-Object Drawing.Font('Microsoft JhengHei UI',16,[Drawing.FontStyle]::Bold)
$null=Studio-Label $quickTab (L '選擇想做的事，設定一次即可。' 'Choose what you want to do. Set it up once.') 18 57 808 27
$qAdd=Studio-Button $quickTab (L '＋ 新增快捷鍵' '+ Add shortcut') 18 94 190 52
$qFn=Studio-Button $quickTab (L '功能鍵／Fn' 'Function keys / Fn') 220 94 190 52
$qPair=Studio-Button $quickTab (L '設定截圖鍵' 'Screenshot keys') 422 94 190 52
$qHJ=Studio-Button $quickTab (L '宏晉 HJ-821' 'HONGJIN HJ-821') 624 94 202 52
Name-Control $qHJ '宏晉 HJ-821 預填快捷鍵' 'HONGJIN HJ-821 shortcut presets'
# These are suggested Windows VK values based on the published key legends, not device detection.
# F11/F12 are deliberately left to physical capture; different firmware can emit other signals.
function Get-HJ821Presets{
  @(
    [pscustomobject]@{F=1;VK=181;Label=(L '音樂播放器' 'Media player');Suggested='LaunchApp'},
    [pscustomobject]@{F=2;VK=174;Label=(L '音量減少' 'Volume down');Suggested=''},
    [pscustomobject]@{F=3;VK=175;Label=(L '音量增加' 'Volume up');Suggested=''},
    [pscustomobject]@{F=4;VK=173;Label=(L '靜音' 'Mute');Suggested=''},
    [pscustomobject]@{F=5;VK=178;Label=(L '停止播放' 'Stop media');Suggested=''},
    [pscustomobject]@{F=6;VK=177;Label=(L '上一首' 'Previous track');Suggested=''},
    [pscustomobject]@{F=7;VK=179;Label=(L '播放／暫停' 'Play / pause');Suggested=''},
    [pscustomobject]@{F=8;VK=176;Label=(L '下一首' 'Next track');Suggested=''},
    [pscustomobject]@{F=9;VK=180;Label=(L '電子郵件' 'Email');Suggested=''},
    [pscustomobject]@{F=10;VK=172;Label=(L '瀏覽器首頁' 'Browser home');Suggested='BrightnessDown'}
  )
}
$hjMenu=New-Object Windows.Forms.ContextMenuStrip
foreach($spec in @(Get-HJ821Presets)){
  $parentItem=$hjMenu.Items.Add(('Fn + F'+$spec.F+' · '+$spec.Label))
  $directItem=$parentItem.DropDownItems.Add((L '只改 Fn 組合' 'Change Fn chord only'))
  $directItem.Tag=[pscustomobject]@{Kind='Shortcut';Preset=$spec}
  $directItem.Add_Click({param($sender,$e) Open-QuickEditor $sender.Tag.Kind $null $sender.Tag.Preset})
  $swapItem=$parentItem.DropDownItems.Add((L '反轉單按與 Fn' 'Swap plain / Fn'))
  $swapItem.Tag=[pscustomobject]@{Kind='Fn';Preset=$spec}
  $swapItem.Add_Click({param($sender,$e) Open-QuickEditor $sender.Tag.Kind $null $sender.Tag.Preset})
}
$hjManual=$hjMenu.Items.Add((L 'F11／F12 或其他鍵：手動辨識' 'F11 / F12 or other keys: manual capture'))
$hjManual.Add_Click({Open-QuickEditor 'Fn' $null})
Style-Button $qAdd $true
$null=Studio-Label $quickTab (L '已設定的快捷鍵' 'Your shortcuts') 18 168 808 26
$qList=New-Object Windows.Forms.ListView
$qList.View='Details';$qList.FullRowSelect=$true;$qList.MultiSelect=$false;$qList.HideSelection=$false
$qList.Location=New-Object Drawing.Point(18,200);$qList.Size=New-Object Drawing.Size(808,248);$qList.BackColor=$surface;$qList.ForeColor=$ink
[void]$qList.Columns.Add((L '按鍵' 'Key'),190);[void]$qList.Columns.Add((L '功能' 'Action'),372);[void]$qList.Columns.Add((L '狀態' 'Status'),220)
$quickTab.Controls.Add($qList);Name-Control $qList '已設定快捷鍵及功能鍵' 'Configured shortcuts and function keys'
$qEdit=Studio-Button $quickTab (L '修改選取的功能' 'Change selected action') 18 462 245 40
$qRemove=Studio-Button $quickTab (L '移除選取' 'Remove selected') 275 462 160 40
$qScope=Studio-Label $quickTab '' 18 514 808 38
function Quick-ActionName($r){
  if($r.Action -eq 'LaunchApp'){return ((L '開啟應用程式：' 'Open app: ')+$(if($r.AppName){$r.AppName}else{$r.Payload}))}
  return (Action-Name $r.Action)
}
function Refresh-Quick{
  if(!$qList){return}
  $qList.Items.Clear()
  $paused=Test-Path -LiteralPath $fnPause
  foreach($type in @('Shortcut','Fn','App')){
    $rules=switch($type){
      'Shortcut'{Get-ShortcutRules $script:cfg.ShortcutRules}
      'Fn'{Get-FunctionRows $script:cfg.FunctionRows}
      'App'{Get-AdvancedRules $script:cfg.AdvancedRules | Where-Object {$_.Gesture -eq 'Press' -and !$_.Scope -and $_.Action -eq 'LaunchApp'}}
    }
    $enabled=switch($type){'Shortcut'{$script:cfg.ShortcutsEnabled};'Fn'{$script:cfg.FunctionRowsEnabled};'App'{$script:cfg.AdvancedEnabled}}
    foreach($r in @($rules)){
      if(!$r){continue}
      $key=if($type -eq 'Fn'){[KeySwitch21.HotkeyWindow]::Describe($r.Key,0)}else{[KeySwitch21.HotkeyWindow]::Describe($r.Key,$r.Modifiers)}
      $item=New-Object Windows.Forms.ListViewItem($key)
      [void]$item.SubItems.Add((Quick-ActionName $r))
      $status=if($paused -or !$enabled){L '已暫停' 'Paused'}else{L '已儲存' 'Saved'}
      if($type -eq 'Fn'){$status+=' · Fn + '+$key}
      [void]$item.SubItems.Add($status)
      $item.Tag=[pscustomobject]@{Kind=$type;Rule=$r}
      [void]$qList.Items.Add($item)
    }
  }
  $qEdit.Enabled=$false;$qRemove.Enabled=$false
  $qScope.Text=if($script:cfg.ShotOnlyUSB){L '依既有設定，只在指定外接鍵盤連線時啟用。' 'Uses your existing external-keyboard connection restriction.'}else{L '設定適用於所有連線鍵盤。關閉工作室後生效。' 'Applies to all connected keyboards. Takes effect after closing Studio.'}
}
function Get-QuickSelection{
  if($qList.SelectedItems.Count -eq 1){return $qList.SelectedItems[0].Tag}
}
# Build a complete candidate configuration, without changing any saved preference.
# Only simple rows may be replaced; double/hold/scoped rules remain in Advanced.
function New-QuickPlan($settings,[string]$kind,[uint32]$key,[uint32]$mods,[uint32]$other,[string]$action,[string]$payload,[string]$appName=''){
  $normal=@(Get-ShortcutRules $settings.ShortcutRules)
  $fn=@(Get-FunctionRows $settings.FunctionRows)
  $adv=@(Get-AdvancedRules $settings.AdvancedRules)
  $normalOn=[bool]$settings.ShortcutsEnabled;$fnOn=[bool]$settings.FunctionRowsEnabled;$advOn=[bool]$settings.AdvancedEnabled
  $replace=$false
  if($kind -eq 'Fn'){
    if($mods){throw '功能鍵請不要另外按 Ctrl、Alt、Shift 或 Win。'}
    $r=[KeySwitch21.HotkeyWindow]::CalibrateFunctionRow($key,$other,$action,$payload)
    if(!$r){throw '沒有辨識到兩種不同訊號。請使用同一顆 F1–F12，分別單按及 Fn 加該鍵；若仍相同或沒反應，這把鍵盤不支援軟體反轉。'}
    $replace=@($fn | Where-Object {$_.Key -eq $r.Key}).Count -gt 0
    $r.AppName=if($action -eq 'LaunchApp'){Clean-AppLabel $appName}else{''}
    $fn=@($fn | Where-Object {$_.Key -ne $r.Key})+@($r);$fnOn=$true
  }elseif($kind -eq 'Shortcut'){
    if(![KeySwitch21.HotkeyWindow]::AllowedKey($key,$mods)){throw '這個按鍵不適合全域快捷鍵。請選功能鍵、Ins、瀏覽器／多媒體鍵，或搭配 Ctrl、Alt、Win 的組合。'}
    $matching=@($normal | Where-Object {$_.Key -eq $key -and $_.Modifiers -eq $mods})
    $apps=@($adv | Where-Object {$_.Key -eq $key -and $_.Modifiers -eq $mods -and $_.Gesture -eq 'Press' -and !$_.Scope -and $_.Action -eq 'LaunchApp'})
    $replace=($matching.Count+$apps.Count -gt 0)
    $normal=@($normal | Where-Object {!($_.Key -eq $key -and $_.Modifiers -eq $mods)})
    $adv=@($adv | Where-Object {!($_.Key -eq $key -and $_.Modifiers -eq $mods -and $_.Gesture -eq 'Press' -and !$_.Scope -and $_.Action -eq 'LaunchApp')})
    if($action -eq 'LaunchApp'){
      $r=New-Object KeySwitch21.AdvancedRule;$r.Key=$key;$r.Modifiers=$mods;$r.Gesture='Press';$r.Action='LaunchApp';$r.Payload=$payload;$r.Scope='';$r.AppName=Clean-AppLabel $appName
      $adv+= $r;$advOn=$true
    }else{
      if($payload){throw 'Unexpected shortcut payload.'}
      $r=New-Object KeySwitch21.ShortcutRule;$r.Key=$key;$r.Modifiers=$mods;$r.Action=$action
      $normal+= $r;$normalOn=$true
    }
  }else{throw 'Unknown shortcut type.'}
  Validate-ProfileRules $normal $fn $adv
  [pscustomobject]@{ShortcutRules=$normal;FunctionRows=$fn;AdvancedRules=$adv;ShortcutsEnabled=$normalOn;FunctionRowsEnabled=$fnOn;AdvancedEnabled=$advOn;Replace=$replace}
}
function Save-QuickPlan($plan){
  # Snapshot all edited properties for atomic in-memory rollback on persistence failure.
  $keys=@('ShortcutRules','FunctionRows','AdvancedRules','ShortcutsEnabled','FunctionRowsEnabled','AdvancedEnabled')
  $previous=@{};foreach($key in $keys){$previous[$key]=$script:cfg.$key}
  try{foreach($key in $keys){$script:cfg.$key=$plan.$key};Save-Config}
  catch{foreach($key in $keys){$script:cfg.$key=$previous[$key]};Store-ActiveProfile;throw}
  $script:visualUndo=$null;$script:advancedUndo=$null
}
function Remove-QuickSelection($entry){
  if(!$entry){return}
  $r=$entry.Rule;$plan=[pscustomobject]@{
    ShortcutRules=@(Get-ShortcutRules $script:cfg.ShortcutRules);FunctionRows=@(Get-FunctionRows $script:cfg.FunctionRows);AdvancedRules=@(Get-AdvancedRules $script:cfg.AdvancedRules)
    ShortcutsEnabled=$script:cfg.ShortcutsEnabled;FunctionRowsEnabled=$script:cfg.FunctionRowsEnabled;AdvancedEnabled=$script:cfg.AdvancedEnabled
  }
  switch($entry.Kind){
    'Shortcut'{$plan.ShortcutRules=@($plan.ShortcutRules | Where-Object {!($_.Key -eq $r.Key -and $_.Modifiers -eq $r.Modifiers -and $_.Action -eq $r.Action)})}
    'Fn'{$plan.FunctionRows=@($plan.FunctionRows | Where-Object {!($_.Key -eq $r.Key -and $_.ReturnKey -eq $r.ReturnKey -and $_.MediaFirst -eq $r.MediaFirst -and $_.Action -eq $r.Action -and $_.Payload -eq $r.Payload)})}
    'App'{$plan.AdvancedRules=@($plan.AdvancedRules | Where-Object {!($_.Key -eq $r.Key -and $_.Modifiers -eq $r.Modifiers -and $_.Gesture -eq 'Press' -and !$_.Scope -and $_.Action -eq 'LaunchApp' -and $_.Payload -eq $r.Payload)})}
    default{throw 'Unknown shortcut type.'}
  }
  Save-QuickPlan $plan
}
# Stable modal controls; capture and app picker run only in this explicit editing session.
$quickForm=New-Object Windows.Forms.Form
$quickForm.Text='LAYR | 快速設定';$quickForm.ClientSize=New-Object Drawing.Size(610,484)
$quickForm.StartPosition='CenterParent';$quickForm.Font=$f.Font;$quickForm.BackColor=$baseColor;$quickForm.ForeColor=$ink;$quickForm.AutoScaleMode='Dpi';$quickForm.MinimizeBox=$false
Enable-WindowFit $quickForm
$qeTitle=Studio-Label $quickForm '' 24 18 562 36
$qeTitle.Font=New-Object Drawing.Font('Microsoft JhengHei UI',16,[Drawing.FontStyle]::Bold)
$qeHelp=Studio-Label $quickForm '' 24 58 562 47
$qeKeyLabel=Studio-Label $quickForm '' 24 111 562 25
$qeKey=Studio-Capture $quickForm 24 140 562
$qeOtherLabel=Studio-Label $quickForm (L '② 按住 Fn，再按剛剛同一顆鍵' '② Hold Fn and press the same key') 24 182 562 25
$qeOther=Studio-Capture $quickForm 24 211 562
$qeActionLabel=Studio-Label $quickForm '' 24 251 562 25
$qeActions=@($script:shortcutActions.Keys)+@((L '開啟應用程式…' 'Open an app…'))
$qeAction=Studio-Combo $quickForm 24 280 388 $qeActions
$qePick=Studio-Button $quickForm (L '選擇應用程式' 'Choose app') 424 278 162 34
$qePreview=Studio-Label $quickForm '' 24 326 562 52
$qeStatus=Studio-Label $quickForm '' 24 383 562 43
$qePlainOnly=Studio-Button $quickForm (L '只改單按 F 鍵' 'Change plain F-key only') 24 385 268 34
$qePlainOnly.Visible=$false
$qeSave=Studio-Button $quickForm (L '儲存' 'Save') 24 436 268 36
Style-Button $qeSave $true
$qeCancel=Studio-Button $quickForm (L '取消' 'Cancel') 440 436 146 36
$quickForm.CancelButton=$qeCancel
Name-Control $qeKey '按下想設定的快捷鍵' 'Press the shortcut you want'
Name-Control $qeOther '按住 Fn 再按同一顆鍵' 'Hold Fn and press the same key'
$script:qeKind='Shortcut';$script:qeApp='';$script:qeAppName='';$script:qeSelected=$null;$script:qeInitializing=$false;$script:qeProbeOk=$false;$script:qePauseAtOpen=0L;$script:qePreset=$null
function Initialize-HJ821Draft($preset,[bool]$swap){
  if(!$preset){return}
  $name='F'+$preset.F
  $expected=[KeySwitch21.HotkeyWindow]::Describe([uint32]$preset.VK,0)
  $qeTitle.Text='HJ-821 | '+$(if($swap){$name+' / Fn + '+$name}else{'Fn + '+$name})
  if($swap){
    # Never turn inferred pairs into calibrated Fn rules. The physical probe must fill both fields.
    $qeHelp.Text=(L "請單按 $name，再按 Fn + $name（預期 $expected）。兩個實體訊號不同才可儲存。" "Press $name then Fn + ${name} (expected $expected). Two distinct physical keys required.")
  }else{
    $qeHelp.Text=(L "依原廠功能預填 $expected，未保證實機輸出。可重新按 Fn + $name 確認或改鍵。" "Prefilled $expected from the key legend, not hardware-verified. Press Fn + $name to correct.")
    $qeKey.SetCapture([uint32]$preset.VK,0)
  }
  if($preset.Suggested -eq 'LaunchApp'){$qeAction.SelectedIndex=$qeActions.Count-1}
  elseif($preset.Suggested -and ($script:shortcutActions.Values -contains $preset.Suggested)){$qeAction.SelectedItem=Action-Name $preset.Suggested}
}
function Get-QuickAction{
  if($qeAction.SelectedIndex -lt 0){return $null}
  if($qeAction.SelectedIndex -eq ($qeActions.Count-1)){return 'LaunchApp'}
  return $script:shortcutActions[[string]$qeAction.SelectedItem]
}
function Refresh-QuickEditor{
  if($script:qeInitializing -or !$script:shotHelper){return}
  $fn=$script:qeKind -eq 'Fn';$action=Get-QuickAction
  $qePick.Enabled=$action -eq 'LaunchApp'
  $qeSave.Enabled=$false;$qePlainOnly.Visible=$false
  $label=if(!$action){L '請選擇功能' 'Choose an action'}elseif($action -eq 'LaunchApp'){if($script:qeApp){(L '開啟 ' 'Open ')+$script:qeAppName}else{L '尚未選擇應用程式' 'Choose an app'}}else{Action-Name $action}
  if($qeKey.MediaCommand -or ($fn -and $qeOther.MediaCommand)){
    if($fn -and [KeySwitch21.HotkeyWindow]::PlainFunctionFallbackAllowed($qeKey.CapturedKey,$qeKey.CapturedModifiers,$qeKey.MediaCommand,$qeOther.MediaCommand,$script:qeProbeOk,[bool]$script:qeSelected)){
      $qePreview.Text=L 'Fn 組合只有多媒體指令，無法安全反轉。可改為只設定單按，Fn 組合仍保持原功能。' 'Fn sends only an app command. Change the plain key instead; Fn keeps its original action.'
      $qePlainOnly.Visible=$true
    }else{$qePreview.Text=L '只收到應用程式指令，無法確認可全域攔截。請改用其他可辨識的快捷鍵。' 'Application command only; a global key cannot be confirmed. Choose another shortcut.'}
    return
  }
  if(!$qeKey.CapturedKey){$qePreview.Text=(L '請先點上方欄位，按下想設定的鍵。' 'Click the first field and press your key.');return}
  if($fn -and !$qeOther.CapturedKey){$qePreview.Text=(L '已辨識單按。接著點第二欄，按住 Fn 再按同一顆鍵。' 'First signal detected. Click the second field, hold Fn and press the same key.');return}
  if($fn){
    if(!$script:qeProbeOk -or $qeKey.MediaCommand -or $qeOther.MediaCommand -or $qeKey.CapturedModifiers -or $qeOther.CapturedModifiers){$qePreview.Text=L '未收到可攔截的實體按鍵訊號，無法安全設定。' 'No interceptable physical key signal; cannot safely configure.';return}
    $row=[KeySwitch21.HotkeyWindow]::CalibrateFunctionRow($qeKey.CapturedKey,$qeOther.CapturedKey,'Mute')
    if(!$row){$qePreview.Text=L '兩種訊號相同或不支援。請重新按同一顆 F 鍵；若仍相同，無法反轉。' 'The signals are identical or unsupported. Try the same F key again; firmware may not support inversion.';return}
    $name=[KeySwitch21.HotkeyWindow]::Describe($row.Key,0)
    $first=[KeySwitch21.HotkeyWindow]::Describe($qeKey.CapturedKey,0);$second=[KeySwitch21.HotkeyWindow]::Describe($qeOther.CapturedKey,0)
    $qePreview.Text="$name ($first) → $label"+[Environment]::NewLine+"Fn + $name ($second) → $name"
  }else{
    if(![KeySwitch21.HotkeyWindow]::AllowedKey($qeKey.CapturedKey,$qeKey.CapturedModifiers)){$qePreview.Text=L '請選功能鍵、Ins、瀏覽器／多媒體鍵，或 Ctrl／Alt／Win 組合。' 'Choose function, Insert, browser/media keys or a Ctrl/Alt/Win chord.';return}
    $actual=[KeySwitch21.HotkeyWindow]::Describe($qeKey.CapturedKey,$qeKey.CapturedModifiers)
    if($script:qePreset -and $qeKey.CapturedKey -eq $script:qePreset.VK -and !$qeKey.CapturedModifiers){
      $qePreview.Text=('Fn + F'+$script:qePreset.F+' ('+$actual+') → '+$label)
    }else{$qePreview.Text=$actual+' → '+$label}
    if($qeKey.CapturedKey -ge 166 -and $qeKey.CapturedKey -le 172){$qePreview.Text+=[Environment]::NewLine+(L '已辨識瀏覽器快捷鍵。若要交換單按與 Fn，請使用功能鍵設定。' 'Browser key detected. To swap plain/Fn, use function-key setup.')}
  }
  if($action -eq 'LaunchApp' -and !$script:qeApp){return}
  $qeSave.Enabled=[bool]$action
}
$qeKey.Add_TextChanged({Refresh-QuickEditor});$qeOther.Add_TextChanged({Refresh-QuickEditor})
$qeAction.Add_SelectedIndexChanged({Refresh-QuickEditor})
$qePlainOnly.Add_Click({
  if(!$qePlainOnly.Visible -or $script:qeKind -ne 'Fn' -or ![KeySwitch21.HotkeyWindow]::PlainFunctionFallbackAllowed($qeKey.CapturedKey,$qeKey.CapturedModifiers,$qeKey.MediaCommand,$qeOther.MediaCommand,$script:qeProbeOk,[bool]$script:qeSelected)){return}
  $script:qeInitializing=$true
  try{
    $script:shotHelper.StopFunctionProbe()
    $script:qeKind='Shortcut';$script:qePreset=$null;$qeKey.ProbeOnly=$false;$qeOther.ProbeOnly=$false
    $qeOther.SetCapture(0,0);$qeOther.Visible=$false;$qeOtherLabel.Visible=$false;$qePlainOnly.Visible=$false
    $qeTitle.Text=L '只設定單按功能鍵' 'Customize plain function key'
    $qeHelp.Text=L '此設定會影響所有鍵盤的相同按鍵；Fn 組合維持原本功能，並未反轉。' 'Affects the same key on all keyboards; Fn keeps its original action. This is not inversion.'
    $qeKeyLabel.Text=L '① 單按功能鍵' '① Plain function key'
    $qeActionLabel.Text=L '② 選擇功能' '② Choose an action'
    $qeKey.Enabled=$false;$qeStatus.Text=''
    $qeActionLabel.Top=182;$qeAction.Top=211;$qePick.Top=209;$qePreview.Top=257;$qeStatus.Top=314;$qeSave.Top=367;$qeCancel.Top=367
    $quickForm.ClientSize=New-Object Drawing.Size(610,415)
  }finally{$script:qeInitializing=$false;Refresh-QuickEditor}
})
$qePick.Add_Click({
  try{$app=Open-InstalledAppPicker $quickForm;if($app){$script:qeApp=$app.Id;$script:qeAppName=$app.Name;Refresh-QuickEditor}}
  catch{$qeStatus.Text=$_.Exception.Message}
})
$qeCancel.Add_Click({$quickForm.DialogResult='Cancel'})
$qeSave.Add_Click({
  try{
    Refresh-QuickEditor;if(!$qeSave.Enabled){return}
    $action=Get-QuickAction;$payload=if($action -eq 'LaunchApp'){$script:qeApp}else{''}
    $other=if($script:qeKind -eq 'Fn'){$qeOther.CapturedKey}else{0}
    $plan=New-QuickPlan $script:cfg $script:qeKind $qeKey.CapturedKey $qeKey.CapturedModifiers $other $action $payload $script:qeAppName
    if($plan.Replace -and !$script:qeSelected -and [Windows.Forms.MessageBox]::Show((L '此按鍵已設定功能，是否替換？其他規則保持原樣。' 'This key already has an action. Replace it? Other rules stay unchanged.'),'LAYR','YesNo','Question') -ne 'Yes'){return}
    # Never override a new emergency request during editing; explicit resume on the existing pause marker only.
    $resume=$false
    if(Test-Path -LiteralPath $fnPause){
      $marker=(Get-Item -LiteralPath $fnPause).LastWriteTimeUtc.Ticks
      if($script:qePauseAtOpen -ne $marker){$qeStatus.Text=L '設定期間收到緊急暫停要求。請取消後再重新開啟設定。' 'Emergency pause was requested during editing. Cancel and reopen settings.';return}
      if([Windows.Forms.MessageBox]::Show((L '目前所有快捷鍵已安全暫停。確定儲存並重新啟用這類快捷鍵？' 'All shortcuts are paused. Save and resume this group?'),'LAYR','YesNo','Question') -ne 'Yes'){return}
      $resume=$true
    }
    Save-QuickPlan $plan
    if($resume -and (Test-Path -LiteralPath $fnPause) -and (Get-Item -LiteralPath $fnPause).LastWriteTimeUtc.Ticks -eq $script:qePauseAtOpen){Remove-Item -LiteralPath $fnPause -Force -ErrorAction Stop}
    $quickForm.DialogResult='OK'
  }catch{$qeStatus.Text=((L '未儲存：' 'Not saved: ')+$_.Exception.Message)}
})
function Open-QuickEditor([string]$kind,$selection,$preset=$null){
  if(!$script:shotHelper){State '快捷鍵元件不可用，請重新安裝。';return}
  $wasEditing=[bool]$script:shortcutEditing;$script:shortcutEditing=$true;$script:shotHelper.Stop()
  try{
    $script:qePauseAtOpen=if(Test-Path -LiteralPath $fnPause){(Get-Item -LiteralPath $fnPause).LastWriteTimeUtc.Ticks}else{0L}
    $script:qeInitializing=$true;$script:qeKind=$kind;$script:qeSelected=$selection;$script:qeApp='';$script:qeAppName='';$script:qeProbeOk=$false;$script:qePreset=$preset
    $fn=$kind -eq 'Fn'
    $qeTitle.Text=if($fn){L '設定功能鍵（F1–F12）' 'Customize F1–F12'}else{L '設定快捷鍵' 'Customize a shortcut'}
    $qeHelp.Text=if($fn){L '按同一顆鍵的兩種按法；例如 F10 與 BrowserHome。首次辨識後即可修改動作。' 'Press both forms of one key, e.g. F10 and BrowserHome. Identify once.'}else{L '按下想修改的鍵或組合鍵，再選擇功能。' 'Press the key or chord you want to change, then choose its action.'}
    $qeKeyLabel.Text=if($fn){L '① 單按想設定的 F 鍵' '① Press the function key normally'}else{L '① 按下快捷鍵（含 Fn 組合、瀏覽器及多媒體鍵）' '① Press a shortcut (including Fn, browser or media keys)'}
    $qeActionLabel.Text=if($fn){L '③ 單按時要執行什麼？' '③ What should a plain press do?'}else{L '② 選擇功能' '② Choose an action'}
    $qeOther.Visible=$fn;$qeOtherLabel.Visible=$fn
    $offset=if($fn){0}else{-69}
    $qeActionLabel.Top=251+$offset;$qeAction.Top=280+$offset;$qePick.Top=278+$offset;$qePreview.Top=326+$offset;$qeStatus.Top=383+$offset;$qeSave.Top=436+$offset;$qeCancel.Top=436+$offset
    $quickForm.ClientSize=New-Object Drawing.Size(610,(484+$offset))
    $qePlainOnly.Visible=$false;$qeKey.Enabled=(!$selection);$qeOther.Enabled=($fn -and !$selection)
    $qeKey.ProbeOnly=$fn;$qeOther.ProbeOnly=$fn
    $qeKey.SetCapture(0,0);$qeOther.SetCapture(0,0);$qeAction.SelectedIndex=-1;$qeStatus.Text=''
    if($selection){
      $r=$selection.Rule
      if($fn){$qeKey.SetCapture([KeySwitch21.HotkeyWindow]::FunctionActionKey($r),0);$qeOther.SetCapture($(if($r.MediaFirst){$r.Key}else{$r.ReturnKey}),0)}
      else{$qeKey.SetCapture($r.Key,$r.Modifiers)}
      if($r.Action -eq 'LaunchApp'){$qeAction.SelectedIndex=($qeActions.Count-1);$script:qeApp=$r.Payload;$script:qeAppName=if($r.AppName){$r.AppName}else{$r.Payload}}
      else{$qeAction.SelectedItem=Action-Name $r.Action}
      # Stored validated pair is safe to change the action without another typing test.
      $script:qeProbeOk=$true
    }elseif($fn){
      $script:qeProbeOk=$script:shotHelper.StartFunctionProbe($qeKey,$qeOther)
      if(!$script:qeProbeOk){$qeStatus.Text=L '無法啟動按鍵辨識，請取消後重開 LAYR。' 'Key detection unavailable. Cancel and reopen LAYR.'}
    }
    if($preset -and !$selection){Initialize-HJ821Draft $preset $fn}
    $script:qeInitializing=$false;Refresh-QuickEditor
    $quickForm.DialogResult='None'
    $owner=if($studio.Visible){$studio}elseif($deviceOptions.Visible){$deviceOptions}else{$f}
    $result=$quickForm.ShowDialog($owner)
  }finally{
    $script:qeInitializing=$false;$script:qePreset=$null;$script:shotHelper.StopFunctionProbe()
    $script:shortcutEditing=$wasEditing
    if($studio.Visible){Refresh-Quick;Refresh-Visual;Load-Advanced;Refresh-Overview;if($result -eq 'OK'){$studioStatus.Text=L '已儲存。按「完成」返回並啟用。' 'Saved. Choose Done to return and activate.'}}
    else{Update-Shot -Force;Refresh-ShieldUi;Log ("Shortcut status: "+$shotStatus.Text)}
  }
}
$qHJ.Add_Click({$hjMenu.Show($qHJ,(New-Object Drawing.Point(0,$qHJ.Height)))})
$qAdd.Add_Click({Open-QuickEditor 'Shortcut' $null})
$qFn.Add_Click({Open-QuickEditor 'Fn' $null})
$qPair.Add_Click({$pairMenu.Show($qPair,(New-Object Drawing.Point(0,$qPair.Height)))})
$qList.Add_SelectedIndexChanged({$selected=Get-QuickSelection;$qEdit.Enabled=[bool]$selected;$qRemove.Enabled=[bool]$selected})
$qEdit.Add_Click({$selected=Get-QuickSelection;if($selected){Open-QuickEditor $(if($selected.Kind -eq 'Fn'){'Fn'}else{'Shortcut'}) $selected}})
$qList.Add_DoubleClick({$selected=Get-QuickSelection;if($selected){Open-QuickEditor $(if($selected.Kind -eq 'Fn'){'Fn'}else{'Shortcut'}) $selected}})
$tabs.Add_SelectedIndexChanged({if($tabs.SelectedTab -eq $quickTab){Refresh-Quick}})
$qRemove.Add_Click({
  try{$selected=Get-QuickSelection;if($selected -and [Windows.Forms.MessageBox]::Show((L '移除這一組設定並恢復原按鍵？' 'Remove this rule and restore the original key?'),'LAYR','YesNo','Question') -eq 'Yes'){Remove-QuickSelection $selected;Refresh-Quick;Refresh-Visual;Load-Advanced;Refresh-Overview}}
  catch{$studioStatus.Text=$_.Exception.Message}
})

# Local focused-key preview. No global hooks, key logs or action execution.
$null=Studio-Label $testTab (L '按鍵測試' 'Key test') 18 18 808 32
$null=Studio-Label $testTab (L '點選下方欄位，按 Ins、Win + Ins 或其他組合。只顯示目前設定檔配對的功能，不執行。' 'Focus the field and press a combination. Shows matching rules without executing them.') 18 56 808 47
$testCapture=Studio-Capture $testTab 18 117 650
$testClear=Studio-Button $testTab (L '清除' 'Clear') 683 116 143 32
$testOutput=Studio-Text $testTab 18 170 808 270 $true;$testOutput.ReadOnly=$true
Name-Control $testCapture '按鍵測試，Tab 或 Shift+Tab 離開' 'Key test; Tab or Shift+Tab to leave'
Name-Control $testOutput '按鍵測試結果' 'Key test result' 
$null=Studio-Label $testTab (L 'Fn 若由鍵盤韌體處理，Windows 可能看不到；系統保留快捷鍵也可能直接被 Windows 接管。此功能不是全域按鍵紀錄器。' 'Firmware Fn and Windows-reserved shortcuts may not be visible. This is not a global key logger.') 18 454 808 72
$testCapture.Add_TextChanged({
  if($script:shotHelper){
    $testOutput.Text=Get-KeyTestSummary $testCapture.CapturedKey $testCapture.CapturedModifiers $script:cfg
    if($testCapture.MediaCommand){$testOutput.AppendText([Environment]::NewLine+'可能僅為多媒體事件，不能證明實體 Fn 訊號。')}
  }
})
$testClear.Add_Click({if($script:shotHelper){$testCapture.SetCapture(0,0);$testCapture.Focus()}})
# Read-only overview of the active profile; configured state is not a hook/driver status.
$null=Studio-Label $overviewTab (L '目前設定檔的快捷鍵' 'Current profile shortcuts') 18 12 808 30
$oStatus=Studio-Label $overviewTab '' 18 46 808 26
$null=Studio-Label $overviewTab (L '搜尋規則' 'Find rules') 18 84 98 25
$oSearch=Studio-Text $overviewTab 120 80 538 30
$oCount=Studio-Label $overviewTab '' 674 84 152 26
Name-Control $oSearch '搜尋全部快捷鍵' 'Search all shortcuts'
$oRules=Studio-List $overviewTab 18 121 808 224;$oRules.HorizontalScrollbar=$true
Name-Control $oRules '已儲存的快捷鍵總覽' 'Saved shortcut overview'
$null=Studio-Label $overviewTab (L '僅顯示已儲存規則及啟用偏好，並非熱鍵註冊或硬體狀態。進階草稿須先儲存。' 'Saved rules and enable preferences only, not runtime registration or driver state.') 18 352 808 35
$null=Studio-Label $overviewTab (L 'LAYR 全螢幕 PNG 儲存位置' 'LAYR full-screen PNG destination') 18 391 808 26
$oFolder=Studio-Text $overviewTab 18 420 808 30;$oFolder.ReadOnly=$true
Name-Control $oFolder '目前截圖儲存資料夾' 'Current screenshot destination'
$oChoose=Studio-Button $overviewTab (L '選擇資料夾…' 'Choose folder…') 18 459 223 34
$oDefault=Studio-Button $overviewTab (L '使用 Windows 預設' 'Use Windows default') 253 459 279 34
$oOpen=Studio-Button $overviewTab (L '開啟資料夾' 'Open folder') 544 459 282 34
$oFolderStatus=Studio-Label $overviewTab (L '僅影響 LAYR 存檔；Windows 剪取工具的儲存位置由 Windows 設定。' 'Affects LAYR saves only. Windows Snipping Tool manages its own location.') 18 500 808 45
function Get-SavedShortcutOverview($settings,[bool]$paused){
  $rows=@()
  $state={param($enabled) if($paused){L '安全暫停' 'Paused'}elseif($enabled){L '偏好已啟用' 'Enabled preference'}else{L '已停用' 'Disabled'}}
  foreach($r in @(Get-ShortcutRules $settings.ShortcutRules)){
    $rows+=((L '一般' 'Ordinary')+' · '+[KeySwitch21.HotkeyWindow]::Describe($r.Key,$r.Modifiers)+' → '+(Action-Name $r.Action)+' ['+(& $state $settings.ShortcutsEnabled)+']')
  }
  foreach($r in @(Get-FunctionRows $settings.FunctionRows)){
    $rows+=('Fn · '+[KeySwitch21.HotkeyWindow]::Describe([KeySwitch21.HotkeyWindow]::FunctionActionKey($r),0)+' → '+(Quick-ActionName $r)+' / Fn: '+[KeySwitch21.HotkeyWindow]::Describe($r.Key,0)+' ['+(& $state $settings.FunctionRowsEnabled)+']')
  }
  foreach($r in @(Get-AdvancedRules $settings.AdvancedRules)){
    $scope=if($r.Scope){$r.Scope}else{'Global'}
    $rows+=((L '進階' 'Advanced')+' · '+[KeySwitch21.HotkeyWindow]::Describe($r.Key,$r.Modifiers)+' · '+$r.Gesture+' → '+(Advanced-Name $r.Action)+' ['+$scope+'] ['+(& $state $settings.AdvancedEnabled)+']')
  }
  return $rows
}
function Refresh-Overview{
  $paused=Test-Path -LiteralPath $fnPause;$script:overviewPaused=$paused
  $rows=@(Get-SavedShortcutOverview $script:cfg $paused)
  $oStatus.Text=(L '目前設定檔：' 'Active profile: ')+(Profile-Name $script:cfg.ActiveProfile)
  $oRules.Items.Clear()
  foreach($line in $rows){if(Test-RuleSearch $line $oSearch.Text){[void]$oRules.Items.Add($line)}}
  $oCount.Text=('{0} / {1}' -f $oRules.Items.Count,$rows.Count)
}
function Refresh-CaptureFolder{
  try{
    $custom=[KeySwitch21.HotkeyWindow]::CustomCaptureFolder
    $oFolder.Text=[KeySwitch21.HotkeyWindow]::ConfiguredScreenshotsFolder()
  }catch{$oFolder.Text=[string]$script:cfg.CaptureFolder;$oFolderStatus.Text=(L '指定位置不可用，存檔將失敗；不會改存其他位置。' 'Destination unavailable; saves fail without fallback.');return}
  $oFolderStatus.Text=(L '僅影響 LAYR 存檔。Windows 剪取工具由 Windows 管理；不支援網路或連結資料夾。' 'LAYR saves only. Snipping Tool is managed by Windows. Network and link folders are unsupported.')
}
function Set-CaptureFolder([string]$requested){
  $value=[KeySwitch21.HotkeyWindow]::ValidateCustomCaptureFolder($requested)
  $before=$script:cfg.CaptureFolder
  try{$script:cfg.CaptureFolder=$value;Save-Config}
  catch{$script:cfg.CaptureFolder=$before;throw}
  [KeySwitch21.HotkeyWindow]::CustomCaptureFolder=$value
  Refresh-CaptureFolder
}
$oSearch.Add_TextChanged({Refresh-Overview})
$oChoose.Add_Click({
  $dialog=New-Object Windows.Forms.FolderBrowserDialog;$dialog.ShowNewFolderButton=$false
  $dialog.Description=(L '選擇現有本機資料夾；LAYR 全螢幕 PNG 將存於此處。' 'Choose an existing local folder for LAYR full-screen PNG files.')
  try{if($dialog.ShowDialog($studio) -eq 'OK'){Set-CaptureFolder $dialog.SelectedPath;$studioStatus.Text=(L '已儲存截圖位置。' 'Capture destination saved.')}}
  catch{$studioStatus.Text=$_.Exception.Message}finally{$dialog.Dispose()}
})
$oDefault.Add_Click({try{Set-CaptureFolder '';$studioStatus.Text=(L '已恢復 Windows 預設位置。' 'Windows default restored.')}catch{$studioStatus.Text=$_.Exception.Message}})
$oOpen.Add_Click({try{Open-CaptureFolder}catch{$studioStatus.Text=$_.Exception.Message}})
$tabs.Add_SelectedIndexChanged({if($tabs.SelectedTab -eq $overviewTab){Refresh-Overview;Refresh-CaptureFolder}})
# Settings and privacy-respecting diagnostics
$null=Studio-Label $settingsTab (L '外觀與語言' 'Appearance and language') 18 18 808 34
$null=Studio-Label $settingsTab (L '主題' 'Theme') 18 65 160 23
$sTheme=Studio-Combo $settingsTab 18 92 235 @('System','Light','Dark')
$null=Studio-Label $settingsTab (L '語言（英文預覽）' 'Language (English preview)') 275 65 245 23
$sLanguage=Studio-Combo $settingsTab 275 92 235 @('zh-TW','en-US')
$sSave=Studio-Button $settingsTab (L '儲存偏好' 'Save preferences') 532 91 180 34
$sGlass=Studio-Button $settingsTab (L '亮度樣式' 'Glass style') 721 91 105 34
$null=Studio-Label $settingsTab (L '變更主題／語言後，下次重新開啟程式時套用。舊版驅動警示維持繁中。' 'Theme/language apply after restart. Legacy driver warnings remain in Traditional Chinese.') 18 132 808 32
$noticeCapture=Studio-Check $settingsTab (L '截圖成功通知' 'Capture success notices') 18 170 270
$noticeConnection=Studio-Check $settingsTab (L '屏蔽啟用／解除通知' 'Blocking / recovery notices') 295 170 400
$null=Studio-Label $settingsTab (L '失敗及安全警告仍會顯示。' 'Failure and safety warnings remain visible.') 18 200 808 25
$null=Studio-Label $settingsTab (L '版本更新' 'Software updates') 18 231 808 28
$sAuto=Studio-Check $settingsTab (L '啟動時向 GitHub 查詢新版（不自動下載）' 'Check GitHub on startup; never auto-download') 18 261 808
$sCheck=Studio-Button $settingsTab (L '立即檢查更新' 'Check now') 18 296 190 33
$sOpen=Studio-Button $settingsTab (L '下載偵測到的新版' 'Download detected version') 220 296 278 33
$sVerify=Studio-Button $settingsTab (L '核對下載檔 SHA-256' 'Verify downloaded file') 510 296 316 33
$sVerify.Enabled=$false
$sUpdateStatus=Studio-Label $settingsTab 'LAYR 4.1.21 Beta' 18 335 808 28
$null=Studio-Label $settingsTab (L '診斷與相容性' 'Diagnostics and compatibility') 18 368 808 24
$sDiag=Studio-Text $settingsTab 18 394 808 121 $true;$sDiag.ReadOnly=$true
Name-Control $sDiag '安全診斷報告' 'Safe diagnostic report'
Name-Control $sTheme '主題' 'Theme'
Name-Control $sLanguage '語言' 'Language'
$sRefresh=Studio-Button $settingsTab (L '唯讀相容性掃描' 'Scan compatibility') 18 524 206 32
$sCopy=Studio-Button $settingsTab (L '複製診斷' 'Copy report') 236 524 184 32
$sExport=Studio-Button $settingsTab (L '匯出 TXT' 'Save report TXT') 432 524 184 32
$sHelp=Studio-Button $settingsTab (L '問題回報' 'Report an issue') 628 524 198 32
# Build a strictly allowlisted report from counts and fixed status strings.
# Device names, IDs, paths, settings values, raw errors and clipboard contents never enter it.
function Get-InventorySummary($devices,[bool]$bluetoothFresh){
  $hp=0;$healthyHp=0;$usb=0;$bt=0;$btLive=0;$internal=0;$other=0
  foreach($device in @($devices)){
    if(!$device){continue}
    switch([string]$device.Kind){
      'Internal' {$internal++;if(Test-HpInternal $device.InstanceId){$hp++;if($device.Problem -eq 0){$healthyHp++}}}
      'USB' {if($device.Problem -eq 0){$usb++}}
      'Bluetooth' {$bt++;if($device.Connected){$btLive++}}
      default {$other++}
    }
  }
  $eligibility=if($hp -eq 0){'No supported HPQ8001 candidate; blocking unavailable'}elseif($hp -ne 1 -or $healthyHp -ne 1){'HPQ8001 ambiguous or not healthy; do not block'}else{'One healthy HPQ8001 candidate; physical safety checks still required'}
  $btEvidence=if($bluetoothFresh){'fresh, complete'}else{'unknown/incomplete; do not infer absence'}
  @("Inventory (keyboard device entries, not physical keyboards): internal=$internal; other=$other",
    "HPQ8001 candidates: $hp healthy: $healthyHp",
    "Blocking eligibility: $eligibility",
    "Healthy USB entries: $usb | Bluetooth entries: $bt | positively connected BT entries: $btLive",
    "Bluetooth evidence: $btEvidence") -join [Environment]::NewLine
}
$script:diagTask=$null;$script:diagStarted=0L;$script:diagSerial=0;$script:diagResultAt=0L;$script:diagExpired=$false
$script:diagInventory='Inventory: not scanned (read-only scan available).'
function Diagnostic-Serial{if($script:deviceWatch){return [int]$script:deviceWatch.Serial};return -1}
function Refresh-Diagnostics{
  if($script:diagResultAt -gt 0 -and ((Observation-AgeMs $script:diagResultAt ([Diagnostics.Stopwatch]::GetTimestamp())) -gt 60000 -or $script:diagSerial -ne (Diagnostic-Serial))){
    $script:diagResultAt=0L;$script:diagInventory='Inventory: previous observation expired. Scan again.'
  }
  $build=[Environment]::OSVersion.Version.Build
  $hp=$false
  if($in.SelectedItem){$hp=Test-HpInternal $in.SelectedItem.Id}
  $externalKind='None'
  if($ex.SelectedItem -and $ex.SelectedItem.Kind -in @('USB','Bluetooth')){$externalKind=[string]$ex.SelectedItem.Kind}
  $scopeMode=if($script:cfg.AutoProfile){'Automatic profile'}elseif($script:cfg.ShotOnlyUSB){'External connection required'}else{'Global'}
  $filterState=if($script:filterRecoveryFailed){'Release failed; reboot recommended'}elseif($script:filter -and $script:filter.ReleaseFailed){'Release not confirmed'}elseif($script:filter -and $script:filter.IsBlocked){'Reported blocked; physical confirmation required'}elseif($script:filter -and $script:filter.IsRunning){'Checking or releasing'}else{'Not active'}
  $shortcutState=if(Test-Path -LiteralPath $fnPause){'Emergency paused'}elseif($script:shotActivationFailed){'Activation conflict; paused'}elseif($script:shortcutEditing){'Editing; engines temporarily paused'}else{'See shortcut status'}
  $sDiag.Text=(@(
    'LAYR 4.1.21 Beta'
    ("Windows build: $build | 64-bit OS: "+[Environment]::Is64BitOperatingSystem)
    ("HPQ8001 selected: $hp | External type: $externalKind | Native probe: "+[bool]$script:probeReady)
    ("Driver DLL present (not proof loaded): "+(Test-Path -LiteralPath (Join-Path $dir 'interception.dll'))+" | Bluetooth query available: "+[bool]$script:btAvailable)
    "Blocking: $filterState | Shortcut mode: $scopeMode | Shortcut state: $shortcutState"
    ("Profiles: "+@($script:cfg.Profiles).Count+" | Normal: "+@($script:cfg.ShortcutRules).Count+" | Fn: "+@($script:cfg.FunctionRows).Count+" | Advanced: "+@($script:cfg.AdvancedRules).Count)
    $script:diagInventory
    'No device IDs, names, raw logs, paths, screenshots, typed text or macro payloads included. Review before sharing.'
  ) -join [Environment]::NewLine)
}
function Start-DiagnosticScan{
  if($script:diagTask){return}
  if(!$script:probeReady){$script:diagInventory='Inventory: native probe unavailable; status unknown.';Refresh-Diagnostics;return}
  try{
    $script:diagStarted=[Diagnostics.Stopwatch]::GetTimestamp();$script:diagSerial=Diagnostic-Serial;$script:diagResultAt=0L;$script:diagExpired=$false
    $script:diagTask=[KeySwitch22.DeviceProbe]::SnapshotAsync()
    $script:diagInventory='Inventory: scanning (read-only)…';$sRefresh.Enabled=$false;Refresh-Diagnostics
  }catch{$script:diagTask=$null;$sRefresh.Enabled=$true;$script:diagInventory='Inventory: scan unavailable; status unknown.';Refresh-Diagnostics}
}
$diagTimer=New-Object Windows.Forms.Timer;$diagTimer.Interval=250
$diagTimer.Add_Tick({
  if($studio.Visible -and $tabs.SelectedTab -eq $overviewTab -and $script:overviewPaused -ne (Test-Path -LiteralPath $fnPause)){Refresh-Overview}
  if(!$script:diagTask){return}
  $now=[Diagnostics.Stopwatch]::GetTimestamp()
  if(!$script:diagExpired -and ((Observation-AgeMs $script:diagStarted $now) -gt 2500 -or $script:diagSerial -ne (Diagnostic-Serial))){
    $script:diagExpired=$true;$script:diagInventory='Inventory: timed out or devices changed. Result discarded; waiting for scan to finish.';Refresh-Diagnostics
  }
  if(!$script:diagTask.IsCompleted){return}
  $task=$script:diagTask;$script:diagTask=$null;$sRefresh.Enabled=$true
  try{
    if($script:diagExpired){$script:diagInventory='Inventory: outdated result discarded; scan again.'}
    else{
      $fresh=[KeySwitch22.DeviceProbe]::BluetoothStatusFresh()
      $script:diagInventory=Get-InventorySummary @($task.Result) $fresh
      $script:diagResultAt=$script:diagStarted
    }
  }catch{$script:diagInventory='Inventory: scan failed; status unknown.';$script:diagResultAt=0L}
  Refresh-Diagnostics
})
$diagTimer.Start()
$script:updateTask=$null;$script:availableRelease=$null
function Start-ReleaseCheck{
  if($script:updateTask){return}
  if(!$script:shotHelper){$sUpdateStatus.Text='Update component unavailable.';return}
  $script:availableRelease=$null;$sVerify.Enabled=$false
  $sUpdateStatus.Text=(L '正在檢查更新…' 'Checking for updates…');$sCheck.Enabled=$false
  $script:updateTask=[KeySwitch21.ReleaseCheck]::Start()
}
$sCheck.Add_Click({Start-ReleaseCheck})
$sOpen.Add_Click({
  try{
    if($script:availableRelease -and $script:availableRelease.DownloadUrl){
      Start-Process $script:availableRelease.DownloadUrl
      $sUpdateStatus.Text='已請求瀏覽器下載；完成後可核對 SHA-256，再恢復並離開 LAYR 後手動安裝。'
    }else{Start-Process 'https://s10102125.github.io/LAYR/'}
  }catch{$sUpdateStatus.Text=$_.Exception.Message}
})
$sVerify.Add_Click({
  if(!$script:availableRelease -or !$script:availableRelease.Sha256){return}
  $dlg=New-Object Windows.Forms.OpenFileDialog;$dlg.Filter='LAYR Setup (*.exe)|*.exe';$dlg.FileName=$script:availableRelease.FileName
  try{
    if($dlg.ShowDialog($studio) -ne 'OK'){return}
    if([KeySwitch21.ReleaseCheck]::VerifyFile($dlg.FileName,$script:availableRelease.Size,$script:availableRelease.Sha256)){
      $sUpdateStatus.Text='檔案大小與 SHA-256 相符。先恢復並離開，再手動執行安裝。'
      Notice '下載檔與 GitHub Release 的 SHA-256 相符。這不代表程式碼具有數位簽章。請先恢復並離開 LAYR，再手動安裝。'
    }else{$sUpdateStatus.Text='SHA-256 或大小不符，請勿執行；請重新下載。';Notice '檔案驗證失敗，請勿安裝。' 'Warning'}
  }catch{$sUpdateStatus.Text=$_.Exception.Message}finally{$dlg.Dispose()}
})
$sHelp.Add_Click({try{Start-Process 'https://github.com/s10102125/LAYR/issues/new/choose'}catch{$studioStatus.Text=(L '無法開啟問題回報網頁。' 'Could not open issue page.')}})
$sRefresh.Add_Click({Start-DiagnosticScan})
$sCopy.Add_Click({try{Refresh-Diagnostics;[Windows.Forms.Clipboard]::SetText($sDiag.Text);$studioStatus.Text=(L '已複製安全診斷，分享前請先檢查。' 'Diagnostics copied. Review before sharing.')}catch{$studioStatus.Text=(L '無法複製，請重試。' 'Copy failed. Try again.')}})
$sExport.Add_Click({
  $dialog=New-Object Windows.Forms.SaveFileDialog
  $dialog.Filter='Text report (*.txt)|*.txt';$dialog.FileName='LAYR-diagnostics.txt';$dialog.DefaultExt='txt';$dialog.AddExtension=$true;$dialog.OverwritePrompt=$true
  try{Refresh-Diagnostics;if($dialog.ShowDialog($studio) -eq 'OK'){[IO.File]::WriteAllText($dialog.FileName,$sDiag.Text,[Text.Encoding]::UTF8);$studioStatus.Text=(L '已匯出診斷。' 'Report saved.')}}
  catch{$studioStatus.Text=(L '匯出失敗，請選擇其他位置。' 'Save failed. Choose another location.')}
  finally{$dialog.Dispose()}
})
function Get-GlassDialogOptions($mode,$sliders){
  return [KeySwitch21.GlassOptions]::new(($mode.SelectedIndex -eq 1),$sliders.Refraction.Value,$sliders.Dispersion.Value,$sliders.Blur.Value,$sliders.Band.Value,$sliders.BorderWidth.Value,$sliders.BorderOpacity.Value,$sliders.Shape.Value,$sliders.TrackHeight.Value,$sliders.PanelHeight.Value,$sliders.CornerRadius.Value,$sliders.SliderStyle.SelectedIndex,$sliders.IconStyle.SelectedIndex,$sliders.HideTenths.Value)
}
function Get-GlassMaterialStatus{
  $mode=switch([KeySwitch21.HotkeyWindow]::BrightnessMaterialMode){
    'sampling'{L '正在處理背景…' 'Sampling background…'}
    'optical-layered'{L '光學折射 · 平滑邊緣' 'Optical refraction · smooth edges'}
    'optical-region'{L '光學折射 · 備援邊緣' 'Optical refraction · fallback edges'}
    'clear-layered'{L '清透玻璃 · 即時桌面透視' 'Clear glass · live desktop transparency'}
    'acrylic-request'{L 'Windows Acrylic（已接受請求）' 'Windows Acrylic (request accepted)'}
    'translucent-fallback'{L '半透明備援' 'Translucent fallback'}
    'solid-fallback'{L '不透明備援' 'Opaque fallback'}
    default{L '尚未預覽' 'Not previewed'}
  }
  $reason=switch([KeySwitch21.HotkeyWindow]::BrightnessMaterialReason){
    'native-selected'{L '清透模式，僅圖示對比取色' 'Clear mode, icon contrast colors only'}
    'high-contrast'{L '高對比度已開啟' 'High contrast enabled'}
    'transparency-off'{L '系統透明效果已關閉' 'Windows transparency off'}
    'invalid-area'{L '顯示區域超出取樣限制' 'Area outside sampling limits'}
    'capture-timeout'{L '背景處理逾時' 'Background processing timed out'}
    'capture-unavailable'{L '背景取樣失敗或忙碌' 'Sampling unavailable or busy'}
    'geometry-changed'{L '視窗位置或縮放變更，已捨棄取樣' 'Window moved or scaled; sample discarded'}
    'physical-geometry-unavailable'{L '無法確認實際螢幕座標，已停用折射' 'Physical screen coordinates unavailable; no refraction'}
    'theme-changed'{L '系統外觀變更' 'Appearance changed'}
    'already-visible'{L '避免重複擷取浮窗' 'Avoided sampling visible overlay'}
    'layered-unavailable'{L '逐像素合成不可用' 'Per-pixel composition unavailable'}
    'synthetic-demo'{L '合成圖案示範，非桌面背景' 'Generated pattern, not desktop'}
    default{''}
  }
  $prefix=L '最近一次材質：' 'Last material: '
  if($reason){return "$prefix$mode — $reason"}
  return "$prefix$mode"
}
function Update-GlassAppearancePreview($controls){
  if(!$controls -or !$controls.PanelHeight -or !$controls.IconStyle){return}
  [KeySwitch21.HotkeyWindow]::UpdateBrightnessPreviewAppearance($controls.PanelHeight.Value,$controls.TrackHeight.Value,$controls.CornerRadius.Value,$controls.SliderStyle.SelectedIndex,$controls.IconStyle.SelectedIndex,$controls.HideTenths.Value)
}
function New-GlassSettingsDialog{
  $dialog=New-Object Windows.Forms.Form
  $dialog.Text='LAYR | '+(L '亮度樣式' 'Brightness glass')
  $dialog.ClientSize=New-Object Drawing.Size(760,500);$dialog.StartPosition='CenterParent'
  $dialog.Font=$f.Font;$dialog.BackColor=$baseColor;$dialog.ForeColor=$ink;$dialog.FormBorderStyle='FixedDialog'
  $dialog.MaximizeBox=$false;$dialog.MinimizeBox=$false;$dialog.AutoScaleMode='Dpi';Enable-WindowFit $dialog
  $initial=Get-GlassOptions $script:cfg.BrightnessGlass
  $appearanceTitle=Studio-Label $dialog (L '外觀與顯示' 'Appearance & timing') 20 12 350 28
  $appearanceTitle.Font=New-Object Drawing.Font($dialog.Font.FontFamily,12,[Drawing.FontStyle]::Bold)
  $materialTitle=Studio-Label $dialog (L '玻璃材質' 'Glass material') 398 12 340 28
  $materialTitle.Font=New-Object Drawing.Font($dialog.Font.FontFamily,12,[Drawing.FontStyle]::Bold)
  $sliders=@{}
  $null=Studio-Label $dialog (L '滑桿樣式' 'Slider style') 20 51 130 28
  $sliderStyle=Studio-Combo $dialog 152 48 210 @((L '極簡流體 · 無凸起滑塊' 'Fluid · no thumb'),(L '細握把' 'Slim grip'),(L '玻璃膠囊滑塊' 'Glass capsule'))
  $sliderStyle.SelectedIndex=$initial.SliderStyle;$sliderStyle.AccessibleName=(L '滑桿樣式' 'Slider style');$sliders.SliderStyle=$sliderStyle
  $null=Studio-Label $dialog (L '亮度圖示' 'Brightness icon') 20 87 130 28
  $iconStyle=Studio-Combo $dialog 152 84 210 @((L '空心太陽' 'Outline sun'),(L '實心太陽' 'Solid sun'),(L '隱藏圖示' 'Hide icon'))
  $iconStyle.SelectedIndex=$initial.IconStyle;$iconStyle.AccessibleName=(L '亮度圖示' 'Brightness icon');$sliders.IconStyle=$iconStyle
  $mode=Studio-Combo $dialog 398 48 342 @((L '清透玻璃（無桌面截圖）' 'Clear glass (no screenshot)'),(L '液態玻璃（折射與色散）' 'Liquid glass (refraction / dispersion)'))
  $mode.SelectedIndex=if($initial.Optical){1}else{0}
  $null=Studio-Label $dialog (L '清透只取圖示區 9 點色彩；折射取樣小區域。均不儲存、不上傳。' 'Clear: 9 icon-area colors; optical: small-area sample. Never saved or uploaded.') 398 80 342 46
  # These parameters affect the actual physical control, not an imitation.
  $visualSpecs=@(
    @('PanelHeight',(L '玻璃浮窗高度' 'Panel height'),34,100,1,'px'),
    @('CornerRadius',(L '浮窗圓角' 'Corner radius'),0,50,1,'px'),
    @('TrackHeight',(L '內部滑軌粗細' 'Track thickness'),1,18,1,'px'),
    @('HideTenths',(L '自動消失時間' 'Hide delay'),3,100,10,(L ' 秒' ' s'))
  )
  $opticalSpecs=@(
    @('Refraction',(L '折射' 'Refraction'),0,40,1,'px'),
    @('Dispersion',(L '色散' 'Dispersion'),0,12,1,'px'),
    @('Blur',(L '內部模糊' 'Blur'),0,8,1,'px'),
    @('Band',(L '折射帶寬' 'Refraction band'),4,36,1,'px'),
    @('BorderWidth',(L '白邊寬度' 'Rim width'),0,30,10,'px'),
    @('BorderOpacity',(L '白邊不透明度' 'Rim opacity'),0,100,1,'%'),
    @('Shape',(L '形變' 'Distortion'),100,350,100,'')
  )
  $opticalKeys=@('Refraction','Dispersion','Blur','Band','BorderWidth','BorderOpacity','Shape')
  foreach($col in @(0,1)){
    $specs=if($col -eq 0){$visualSpecs}else{$opticalSpecs}
    $x=if($col -eq 0){20}else{398};$y=if($col -eq 0){130}else{128}
    foreach($spec in $specs){
      $key=[string]$spec[0];$null=Studio-Label $dialog $spec[1] $x $y 128 29
      $slider=New-Object Windows.Forms.TrackBar;$slider.Minimum=[int]$spec[2];$slider.Maximum=[int]$spec[3]
      $slider.Value=[int]$initial.$key;$slider.AutoSize=$false;$slider.TickStyle='None';$slider.SmallChange=1;$slider.LargeChange=5
      $slider.Location=New-Object Drawing.Point(($x+128),$y);$slider.Size=New-Object Drawing.Size(165,28);$slider.AccessibleName=[string]$spec[1]
      $dialog.Controls.Add($slider);$sliders[$key]=$slider
      $value=Studio-Label $dialog (([double]$slider.Value/[int]$spec[4]).ToString('0.##')+[string]$spec[5]) ($x+294) $y 55 28
      $slider.Tag=@{Label=$value;Divisor=[int]$spec[4];Suffix=[string]$spec[5]}
      $slider.Add_ValueChanged({param($sender,$e);$sender.Tag.Label.Text=(([double]$sender.Value/$sender.Tag.Divisor).ToString('0.##')+$sender.Tag.Suffix)})
      $slider.Enabled=($col -eq 0 -or $mode.SelectedIndex -eq 1)
      $y+=37
    }
  }
  foreach($key in @('PanelHeight','CornerRadius','TrackHeight','HideTenths')){
    $sliders[$key].Tag.Controls=$sliders
    $sliders[$key].Add_ValueChanged({param($sender,$e);Update-GlassAppearancePreview $sender.Tag.Controls})
  }
  foreach($control in @($sliderStyle,$iconStyle)){
    $control.Tag=$sliders
    $control.Add_SelectedIndexChanged({param($sender,$e);Update-GlassAppearancePreview $sender.Tag})
  }
  $null=Studio-Label $dialog (L '滑鼠停留不消失；移開後重新倒數。圓角上限依浮窗高度自動調整。' 'Hover keeps it visible; leaving restarts the countdown. Corner radius is limited by height.') 20 289 342 55
  $null=Studio-Label $dialog (L '點預覽後，左側外觀設定即時生效，不會調整真實亮度。' 'Preview first; appearance changes update live without changing screen brightness.') 20 352 342 52
  $reset=Studio-Button $dialog (L '恢復預設' 'Reset defaults') 20 420 110 36
  $reset.Tag=$sliders
  $reset.Add_Click({param($sender,$e);$d=[KeySwitch21.GlassOptions]::Default;foreach($key in $sender.Tag.Keys){$control=$sender.Tag[$key];if($control -is [Windows.Forms.ComboBox]){$control.SelectedIndex=[int]$d.$key}else{$control.Value=[int]$d.$key}}})
  $previewButton=Studio-Button $dialog (L '實際背景預覽' 'Live preview') 140 420 154 36
  $previewButton.Tag=@{Mode=$mode;Sliders=$sliders}
  $previewButton.Add_Click({param($sender,$e);[KeySwitch21.HotkeyWindow]::PreviewBrightnessGlass((Get-GlassDialogOptions $sender.Tag.Mode $sender.Tag.Sliders))})
  $demoButton=Studio-Button $dialog (L '光學材質示範' 'Optical demo') 304 420 154 36
  $demoButton.Tag=@{Mode=$mode;Sliders=$sliders}
  $demoButton.Enabled=($mode.SelectedIndex -eq 1)
  $demoButton.Add_Click({param($sender,$e);[KeySwitch21.HotkeyWindow]::DemoBrightnessGlass((Get-GlassDialogOptions $sender.Tag.Mode $sender.Tag.Sliders))})
  $mode.Tag=@{Sliders=$sliders;OpticalKeys=$opticalKeys;Demo=$demoButton}
  $mode.Add_SelectedIndexChanged({param($sender,$e);foreach($key in $sender.Tag.OpticalKeys){$sender.Tag.Sliders[$key].Enabled=($sender.SelectedIndex -eq 1)};$sender.Tag.Demo.Enabled=($sender.SelectedIndex -eq 1)})
  $cancel=Studio-Button $dialog (L '取消' 'Cancel') 562 420 84 36
  $ok=Studio-Button $dialog (L '儲存' 'Save') 656 420 84 36
  $materialStatus=Studio-Label $dialog (Get-GlassMaterialStatus) 20 466 720 29
  $materialTimer=New-Object Windows.Forms.Timer;$materialTimer.Interval=150;$materialTimer.Tag=$materialStatus
  $materialTimer.Add_Tick({param($sender,$e);$value=Get-GlassMaterialStatus;if($sender.Tag.Text -ne $value){$sender.Tag.Text=$value}})
  $cancel.DialogResult=[Windows.Forms.DialogResult]::Cancel;$ok.DialogResult=[Windows.Forms.DialogResult]::OK
  $dialog.CancelButton=$cancel;$dialog.AcceptButton=$ok
  return [pscustomobject]@{Dialog=$dialog;Mode=$mode;Sliders=$sliders;Timer=$materialTimer;Preview=$previewButton;Reset=$reset}
}
function Open-GlassSettings{
  $layout=New-GlassSettingsDialog
  $dialog=$layout.Dialog;$mode=$layout.Mode;$sliders=$layout.Sliders;$materialTimer=$layout.Timer
  $materialTimer.Start()
  try{
    if($dialog.ShowDialog($studio) -eq [Windows.Forms.DialogResult]::OK){
      $next=Get-GlassDialogOptions $mode $sliders;$previous=$script:cfg.BrightnessGlass
      if(!$script:cfg.PSObject.Properties['BrightnessGlass']){$script:cfg | Add-Member -NotePropertyName BrightnessGlass -NotePropertyValue $null}
      try{$script:cfg.BrightnessGlass=Glass-SettingsRecord $next;Save-Config;[KeySwitch21.HotkeyWindow]::BrightnessGlassOptions=$next
        $studioStatus.Text=(L '亮度樣式已儲存，立即生效。' 'Brightness material saved and applied.')}
      catch{$script:cfg.BrightnessGlass=$previous;$studioStatus.Text=(L '無法儲存亮度樣式，原設定保留。' 'Could not save material; original retained.')}
    }
  }finally{$materialTimer.Stop();$materialTimer.Dispose();[KeySwitch21.HotkeyWindow]::EndBrightnessPreview();$dialog.Dispose()}
}
$sGlass.Add_Click({Open-GlassSettings})
$sSave.Add_Click({
  $script:cfg.Theme=[string]$sTheme.SelectedItem;$script:cfg.Language=[string]$sLanguage.SelectedItem;$script:cfg.AutoUpdate=$sAuto.Checked;$script:cfg.CaptureNotices=$noticeCapture.Checked;$script:cfg.ConnectionNotices=$noticeConnection.Checked;[KeySwitch21.HotkeyWindow]::CaptureNoticesEnabled=$noticeCapture.Checked;Save-Config
  $studioStatus.Text=(L '已儲存偏好，請重新開啟 LAYR。' 'Preferences saved. Restart LAYR.')
})
$releaseTimer=New-Object Windows.Forms.Timer;$releaseTimer.Interval=250
$releaseTimer.Add_Tick({
  if(!$script:updateTask -or !$script:updateTask.IsCompleted){return}
  $task=$script:updateTask;$script:updateTask=$null;$sCheck.Enabled=$true
  try{
    $result=$task.Result
    if($result.Error -or !$result.Version){$sUpdateStatus.Text=(L '暫時無法查詢版本。' 'Update check unavailable.');return}
    $latest=[version]($result.Version.Substring(1).Replace('-beta',''))
    if($latest -gt [version]'4.1.21'){
      $script:availableRelease=$result;$sVerify.Enabled=[bool]$result.Sha256
      $sUpdateStatus.Text=(L '已有新版：' 'Update available: ')+$result.Version+$(if(!$result.DownloadUrl){'（請至官網下載）'})
      $tip.ShowBalloonTip(4000,'LAYR',$sUpdateStatus.Text,[Windows.Forms.ToolTipIcon]::Info)
    }
    else{$sUpdateStatus.Text=(L '目前已是最新版本：' 'Up to date: ')+$result.Version}
  }catch{$sUpdateStatus.Text='Update check failed.'}
})
$releaseTimer.Start()
function Refresh-Studio{
  $script:visualUndo=$null;$vSearch.Clear();$aSearch.Clear()
  Refresh-Visual;Refresh-Profiles;Load-Advanced;Refresh-Diagnostics;Refresh-Overview;Refresh-CaptureFolder;Refresh-Quick
  $sTheme.SelectedItem=[string]$script:cfg.Theme;$sLanguage.SelectedItem=[string]$script:cfg.Language;$sAuto.Checked=[bool]$script:cfg.AutoUpdate
  $noticeCapture.Checked=[bool]$script:cfg.CaptureNotices;$noticeConnection.Checked=[bool]$script:cfg.ConnectionNotices
  if($script:shotHelper){$testCapture.SetCapture(0,0);$testOutput.Text=Get-KeyTestSummary 0 0 $script:cfg}
  $studioStatus.Text=(L '目前設定檔：' 'Active profile: ')+(Profile-Name $script:cfg.ActiveProfile)
}
function Open-Studio{
  if(!$script:shotHelper){State 'Keyboard Studio unavailable; reinstall.';return}
  Invalidate-ProfileRoute;$script:shortcutEditing=$true;$script:shotHelper.Stop()
  try{Refresh-Studio;$tabs.SelectedTab=$quickTab;$studio.DialogResult=[Windows.Forms.DialogResult]::None;[void]$studio.ShowDialog($f)}
  finally{$script:shortcutEditing=$false;Update-Shot -Force;Refresh-ShieldUi;Log ("Shortcut status: "+$shotStatus.Text)}
}
$bStudio.Add_Click({Open-Studio});$mStudio.Add_Click({Open-Studio})
function Resume-Shortcuts{
  if(!$script:shotHelper -or $script:shortcutEditing -or $script:closing){return}
  $paused=Test-Path -LiteralPath $fnPause
  $marker=if($paused){(Get-Item -LiteralPath $fnPause).LastWriteTimeUtc.Ticks}else{0L}
  $plan=Get-ShortcutResumePlan $script:cfg $paused
  if(!$plan.HasRules){Notice (L '還沒有儲存快捷鍵。先在 Keyboard Studio 新增。' 'No saved shortcuts. Add one in Keyboard Studio.');Open-Studio;return}
  if($plan.NeedsConsent){
    if([Windows.Forms.MessageBox]::Show((L '恢復目前設定檔內所有已儲存的快捷鍵、Fn 及進階規則？不會啟用內建鍵盤屏蔽。' 'Enable all saved shortcut, Fn, and advanced rules in this profile? Internal keyboard blocking stays unchanged.'),'LAYR','YesNo','Question') -ne 'Yes'){return}
  }
  $keys=@('ShortcutsEnabled','FunctionRowsEnabled','AdvancedEnabled','AutoProfile')
  $before=@{};foreach($key in $keys){$before[$key]=$script:cfg.$key}
  try{
    $latest=if(Test-Path -LiteralPath $fnPause){(Get-Item -LiteralPath $fnPause).LastWriteTimeUtc.Ticks}else{0L}
    if($marker -ne $latest){throw '收到新的緊急暫停要求，請再確認。'}
    foreach($key in $keys){$script:cfg.$key=$plan.$key}
    # Save first. If the marker remains or a new one arrives, normal safety
    # checks still keep all custom input stopped.
    Save-Config
    if($paused){
      if(!(Test-Path -LiteralPath $fnPause) -or (Get-Item -LiteralPath $fnPause).LastWriteTimeUtc.Ticks -ne $marker){throw '緊急暫停狀態已改變，請再確認。'}
      Remove-Item -LiteralPath $fnPause -Force -ErrorAction Stop
      Save-Config
    }
    $script:shotHelper.Stop();$script:shotWanted=-1;$script:shotActivationFailed=$false
    Invalidate-ProfileRoute;Invalidate-ShotProof;$script:shotRefresh=$true
    Update-Shot -Force;Refresh-ShieldUi
    $message=[string]$shotStatus.Text
    if($script:shotWanted -in @(2,3)){$message=(L '已重新檢查；等待指定鍵盤／設定檔連線確認。' 'Checking the intended keyboard or profile; waiting for connection proof.')}
    $tip.ShowBalloonTip(3000,(L '快捷鍵恢復' 'Restore shortcuts'),$message,[Windows.Forms.ToolTipIcon]::Info)
  }catch{
    foreach($key in $keys){$script:cfg.$key=$before[$key]}
    if($paused -and !(Test-Path -LiteralPath $fnPause)){try{Set-Content -LiteralPath $fnPause -Value STOP -Encoding ASCII -ErrorAction Stop}catch{}}
    try{Save-Config}catch{}
    $script:shotHelper.Stop();$script:shotWanted=-1;Update-Shot -Force;Refresh-ShieldUi
    Notice ((L '無法恢復快捷鍵：' 'Could not restore shortcuts: ')+$_.Exception.Message) 'Warning'
  }
}
if($bResumeShot){$bResumeShot.Add_Click({Resume-Shortcuts})}
if($mShotResume){$mShotResume.Add_Click({Resume-Shortcuts})}
function New-GettingStartedDialog{
  $guide=New-Object Windows.Forms.Form
  $guide.Text='LAYR | '+(L '首次使用引導' 'Getting started');$guide.ClientSize=New-Object Drawing.Size(640,410);$guide.StartPosition='CenterParent';$guide.Font=$f.Font;$guide.BackColor=$baseColor;$guide.ForeColor=$ink;$guide.FormBorderStyle='FixedDialog';$guide.MaximizeBox=$false;$guide.MinimizeBox=$false
  $null=Studio-Label $guide (L '你想用 LAYR 做什麼？' 'What would you like to do?') 20 18 600 34
  $null=Studio-Label $guide (L '一般快捷鍵不需要任何第三方驅動，可在所有 Windows 11 x64 電腦試用。' 'Shortcuts do not require a third-party driver. Try on Windows 11 x64.') 20 56 600 40
  $gCopy=Studio-Button $guide (L 'Ins 全螢幕複製 / Win + Ins 儲存' 'Ins copies / Win+Ins saves') 20 103 600 38
  $gSnip=Studio-Button $guide (L 'Ins 原生剪取工具 / Win + Ins 儲存' 'Ins opens Snipping Tool / Win+Ins saves') 20 151 600 38
  $gStudio=Studio-Button $guide (L '建立其他快捷鍵與多鍵盤設定檔' 'Create shortcuts and keyboard profiles') 20 199 600 38
  $gHp=Studio-Button $guide (L 'HP Victus 15 專用：內建鍵盤屏蔽引導' 'HP Victus 15: internal keyboard setup') 20 247 600 38
  $null=Studio-Label $guide (L 'HP 屏蔽需要另外安裝選用驅動，僅限已確認的 HPQ8001；此引導不會安裝驅動、停用鍵盤或自動啟用屏蔽。' 'HP blocking requires an optional driver and confirmed HPQ8001. This guide never installs drivers or arms blocking.') 20 296 600 59
  $gLater=Studio-Button $guide (L '稍後再設定' 'Set up later') 440 363 180 32
  $gCopy.Tag='Clipboard';$gSnip.Tag='Snip';$gStudio.Tag='Studio';$gHp.Tag='HP';$gLater.Tag='Later'
  foreach($button in @($gCopy,$gSnip,$gStudio,$gHp,$gLater)){$button.Add_Click({param($sender,$e) $owner=$sender.FindForm();$owner.Tag=$sender.Tag;$owner.Close()})}
  $guide.AutoScaleMode='Dpi';Enable-WindowFit $guide
  $guide.CancelButton=$gLater
  return $guide
}
function Open-GettingStarted{
  $guide=New-GettingStartedDialog
  try{
    [void]$guide.ShowDialog($(if($deviceOptions.Visible){$deviceOptions}else{$f}))
    $selection=[string]$guide.Tag
  }finally{$guide.Dispose()}
  if(!$selection){return}
  $script:cfg.OnboardingSeen=$true;Save-Config
  if($selection -in @('Clipboard','Snip')){
    if(!$script:shotHelper){State '快捷鍵元件不可用。';return}
    if([Windows.Forms.MessageBox]::Show('要將所選截圖組合套用至目前設定檔？其他快捷鍵會保留；不會啟用 HP 屏蔽。','LAYR','YesNo','Question') -eq 'Yes'){
      Apply-CapturePair $selection;Update-Shot -Force;State $studioStatus.Text
    }
  }elseif($selection -eq 'Studio'){Open-Studio}
  elseif($selection -eq 'HP'){Show-Window;if(!$script:filter -and !$script:scanTask){Start-Scan 'simple'}}
}

# Auto profile selection uses the same read-only, async device snapshot and Bluetooth live proof.
$script:profileTask=$null;$script:profileStarted=0L;$script:profileLast=0L
$script:profileRevision=0;$script:profileTaskRevision=-1;$script:profileGate=$false;$script:profileCandidate='';$script:profileConfirmedId='';$script:profileProofAt=0L;$script:profileCandidateAt=0L;$script:profileBluetooth=$false
$profileTimer=New-Object Windows.Forms.Timer;$profileTimer.Interval=400
$profileTimer.Add_Tick({
  if(!$script:cfg.AutoProfile -or $script:shortcutEditing -or !$script:probeReady){return}
  if(Test-Path -LiteralPath $fnPause){$script:cfg.AutoProfile=$false;Save-Config;return}
  try{
    $now=[Diagnostics.Stopwatch]::GetTimestamp()
    if($script:profileTask -and $script:profileTask.IsCompleted){
      $task=$script:profileTask;$script:profileTask=$null;$script:profileLast=$now
      $age=Observation-AgeMs $script:profileStarted $now
      if($age -ge 0 -and $age -le 2500 -and $script:profileTaskRevision -eq $script:profileRevision){
        $route=Resolve-ProfileRoute $script:cfg.Profiles @($task.Result) $script:cfg.DefaultProfile ([KeySwitch22.DeviceProbe]::BluetoothStatusFresh())
        if($route.State -in @('Bound','Default')){
          if($route.Id -eq $script:profileCandidate -and (Observation-AgeMs $script:profileCandidateAt $now) -le 5000){
            $script:profileGate=$true;$script:profileConfirmedId=$route.Id;$script:profileProofAt=$script:profileStarted;$script:profileCandidateAt=$script:profileStarted;$script:profileBluetooth=$route.Bluetooth
            Switch-Profile $route.Id
          }else{$script:profileGate=$false;$script:profileCandidate=$route.Id;$script:profileCandidateAt=$script:profileStarted}
        }else{$script:profileGate=$false;$script:profileCandidate=''}
      }else{$script:profileGate=$false;$script:profileCandidate=''}
    }
    if($script:profileTask -and (Observation-AgeMs $script:profileStarted $now) -gt 2500){$script:profileGate=$false;$script:profileCandidate=''}
    if(!$script:profileTask -and (Observation-AgeMs $script:profileLast $now) -ge 800){
      $script:profileStarted=$now;$script:profileTaskRevision=$script:profileRevision;$script:profileTask=[KeySwitch22.DeviceProbe]::SnapshotAsync()
    }
  }catch{$script:profileGate=$false;$script:profileCandidate='';$script:profileLast=[Diagnostics.Stopwatch]::GetTimestamp()}
})
$profileTimer.Start()

# Bluetooth connection proof. A paired device is not necessarily connected.
# Query both protocols without initiating a connection or pairing. UI stays non-blocking.
$script:btAvailable=$false
$script:btPending=$null
$script:btStarted=0L
$script:btNext=0L
$script:btExpired=$false
function Initialize-BluetoothQuery{
  Add-Type -AssemblyName System.Runtime.WindowsRuntime
  $script:btInfo=[Windows.Devices.Enumeration.DeviceInformation,Windows.Devices.Enumeration,ContentType=WindowsRuntime]
  $script:btCollection=[Windows.Devices.Enumeration.DeviceInformationCollection,Windows.Devices.Enumeration,ContentType=WindowsRuntime]
  $script:btKind=[Windows.Devices.Enumeration.DeviceInformationKind,Windows.Devices.Enumeration,ContentType=WindowsRuntime]::AssociationEndpoint
  $classic=[Windows.Devices.Bluetooth.BluetoothDevice,Windows.Devices.Bluetooth,ContentType=WindowsRuntime]
  $le=[Windows.Devices.Bluetooth.BluetoothLEDevice,Windows.Devices.Bluetooth,ContentType=WindowsRuntime]
  $script:btSelectors=@($classic::GetDeviceSelectorFromPairingState($true),$le::GetDeviceSelectorFromPairingState($true))
  $method=[System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.IsGenericMethodDefinition -and $_.GetGenericArguments().Length -eq 1 -and
    $_.GetParameters().Length -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
  } | Select-Object -First 1
  if(!$method){throw 'WinRT AsTask 不可用。'}
  $script:btAsTask=$method.MakeGenericMethod($script:btCollection)
  $script:btProperties=[string[]]@('System.Devices.Aep.ContainerId','System.Devices.Aep.IsConnected','System.Devices.Aep.IsPaired')
}
function Start-BluetoothQuery{
  $tasks=@()
  foreach($selector in $script:btSelectors){
    try{
      $operation=$script:btInfo::FindAllAsync([string]$selector,$script:btProperties,$script:btKind)
      $tasks+=($script:btAsTask.Invoke($null,@($operation)))
    }catch{Log "Bluetooth protocol query unavailable: $($_.Exception.Message)"}
  }
  if($tasks.Count -eq 0){throw '無法查詢任何藍牙協定。'}
  return $tasks
}
function Read-BluetoothQuery($tasks){
  # Missing properties or failed protocol queries cannot be interpreted as connected.
  $ids=New-Object 'System.Collections.Generic.HashSet[Guid]'
  foreach($task in $tasks){
    if($task.Status -ne [Threading.Tasks.TaskStatus]::RanToCompletion){continue}
    foreach($device in $task.Result){
      try{
        $properties=$device.Properties
        $connected=$properties['System.Devices.Aep.IsConnected']
        $paired=$properties['System.Devices.Aep.IsPaired']
        $id=$properties['System.Devices.Aep.ContainerId']
        if($connected -is [bool] -and $connected -and $paired -is [bool] -and $paired -and $id -is [Guid]){
          if([KeySwitch22.DeviceProbe]::ValidContainer($id)){[void]$ids.Add($id)}
        }
      }catch{}
    }
  }
  return [Guid[]]@($ids)
}
try{
  if($script:probeReady){Initialize-BluetoothQuery;$script:btAvailable=$true}
}catch{Log "Bluetooth live status unavailable: $($_.Exception.Message)"}
function Clear-BluetoothStatus{
  [void][KeySwitch22.DeviceProbe]::PublishBluetooth([Guid[]]@(),-1)
}
function Invalidate-Bluetooth{
  Clear-BluetoothStatus
  if($script:btPending){$script:btExpired=$true}
  $script:btNext=0L
}
$btTimer=New-Object Windows.Forms.Timer
$btTimer.Interval=250
$btTimer.Add_Tick({
  if(!$script:btAvailable){return}
  $now=[Diagnostics.Stopwatch]::GetTimestamp()
  $freq=[Diagnostics.Stopwatch]::Frequency
  try{
    if($script:btPending){
      if(@($script:btPending | Where-Object {!$_.IsCompleted}).Count -eq 0){
        if(!$script:btExpired -and ($now-$script:btStarted) -le 2*$freq){
          [Guid[]]$ids=@(Read-BluetoothQuery $script:btPending)
          $complete=(@($script:btPending).Count -eq @($script:btSelectors).Count -and @($script:btPending | Where-Object {$_.Status -ne [Threading.Tasks.TaskStatus]::RanToCompletion}).Count -eq 0)
          $changed=[KeySwitch22.DeviceProbe]::PublishBluetooth($ids,$script:btStarted,$complete)
          if($changed -and $script:cfg.AutoProfile){Invalidate-ProfileRoute}
        }else{Clear-BluetoothStatus}
        $script:btPending=$null;$script:btExpired=$false
        $script:btNext=[Math]::Max($now,($script:btStarted+[long]($freq*0.65)))
      }elseif(($now-$script:btStarted) -gt 2*$freq){
        # Do not start another operation until the old one completes.
        Clear-BluetoothStatus;$script:btExpired=$true
      }
    }elseif($now -ge $script:btNext){
      $script:btStarted=$now;$script:btExpired=$false
      $script:btPending=@(Start-BluetoothQuery)
    }
  }catch{
    Clear-BluetoothStatus;$script:btPending=$null;$script:btNext=$now+3*$freq
    Log "Bluetooth live status query failed: $($_.Exception.Message)"
  }
})
$btTimer.Start()

$shotTimer=New-Object Windows.Forms.Timer
$shotTimer.Interval=250
$shotTimer.Add_Tick({Update-Shot})
$shotTimer.Start()
Update-Shot -Force


function Sync-AutoShieldCheckbox{
  $script:autoShieldSync=$true
  try{$autoShield.Checked=(Test-ApprovedShieldPair $script:cfg)}finally{$script:autoShieldSync=$false}
}
function Disable-AutoShield{
  $script:pendingHomeApproval=$null
  $script:cfg.AutoShield=$false;$script:cfg.AutoShieldInternal='';$script:cfg.AutoShieldExternal='';$script:cfg.AutoShieldKind=''
  Sync-AutoShieldCheckbox
}
function Clear-CompletedFilterSession($session){
  if($session -and !$session.IsRunning -and !$session.ReleaseFailed){
    try{if(Test-Path -LiteralPath $filterSessionFlag){Remove-Item -LiteralPath $filterSessionFlag -Force -ErrorAction Stop}}catch{Log "Filter session marker retained: $_"}
  }
}
function Pause-UI([switch]$All,[switch]$ForExit){
  # In-memory stop requests precede disk writes and continue independently.
  $steps=@({if($script:filter){$script:filter.RequestStop()}})
  $script:armed=$false;$script:cfg.Armed=$false
  $script:autoStartAttempted=$true
  if(!$ForExit -and $script:cfg.PSObject.Properties['AutoShield']){Disable-AutoShield}
  if($All){
    Remember-ShortcutPause $script:cfg
    $script:cfg.AdvancedEnabled=$false;$script:cfg.AutoProfile=$false
    $script:cfg.ShortcutsEnabled=$false;$script:cfg.FunctionRowsEnabled=$false
    $script:shotWanted=-1
    $steps+= {if($script:shotHelper){$script:shotHelper.Stop()}}
    $steps+= {Set-Content -LiteralPath $fnPause -Value 'STOP' -Encoding ASCII -ErrorAction Stop}
  }
  # A normal exit with previously approved auto mode does not create a pause marker.
  # Emergency, rescan and existing recovery still do; never remove a marker on exit.
  if(!$ForExit -or !(Test-ApprovedShieldPair $script:cfg) -or $script:filterRecoveryFailed -or (Test-Path -LiteralPath $journal)){
    $steps+= {if(Test-Path -LiteralPath $journal){Stop-Auto}else{Set-Content -LiteralPath $pause -Value 'STOP' -Encoding ASCII -ErrorAction Stop}}
  }
  $steps+= {Save-Config}
  try{
    Invoke-RecoverySteps $steps
    if($All){
      State '已要求解除輸入屏蔽；全部自訂快捷鍵已暫停，規則仍保留。'
      if(!$script:filter){
        if($script:filterRecoveryFailed){Queue-KeyboardNotice ([pscustomobject]@{Title='內建鍵盤恢復未確認';Detail='請使用緊急恢復或重新開機。';IsFailure=$true})}
        else{Queue-KeyboardNotice ([pscustomobject]@{Title='已取消鍵盤屏蔽';Detail='屏蔽已暫停；請確認內建鍵盤可用。';IsFailure=$false})}
      }
    }else{State '已要求解除輸入屏蔽。'}
  }catch{
    State ("恢復未確認：$($_.Exception.Message)");Show-Window
    if($All -and !$script:filter){Queue-KeyboardNotice ([pscustomobject]@{Title='恢復未確認';Detail=$_.Exception.Message;IsFailure=$true})}
  }
}
# No UI blocking while a normal exit waits for the driver worker.
function Exit-RecoveryDecision([bool]$running,[bool]$failed,[long]$elapsed){
  if(!$running){if($failed){return 'Warn'};return 'Close'}
  if($elapsed -ge 5000){return 'Timeout'}
  return 'Wait'
}
function Queue-KeyboardNotice($notice){
  if(!$notice){return}
  if(!$notice.IsFailure -and !$script:cfg.ConnectionNotices){return}
  if($notice.IsFailure){
    # A terminal safety warning must not wait behind or be followed by stale successes.
    $script:filterNoticeQueue.Clear();$script:filterNoticeNext=0L
  }
  if($script:filterNoticeQueue.Count -ge 32){[void]$script:filterNoticeQueue.Dequeue()}
  $script:filterNoticeQueue.Enqueue($notice)
}
function Open-KeyboardNotice{
  Show-Window;Refresh-ShieldUi
  if($script:filter){State ([string]$script:filter.Status)}
}
function Recover-KeyboardNotice{
  # Explicit click only: do not re-arm a failed driver or change shortcut rules.
  Show-Window
  Pause-UI
  Refresh-ShieldUi
  if($script:filterRecoveryFailed -or ($script:filter -and $script:filter.ReleaseFailed)){
    State '恢復未確認：請用滑鼠重新開機。'
  }
}
function Show-FilterNotice{
  if($script:filter){foreach($notice in $script:filter.DrainNotifications()){Queue-KeyboardNotice $notice}}
  if(!$script:filterNoticeQueue.Count){return}
  $now=[Diagnostics.Stopwatch]::GetTimestamp()
  if($now -lt $script:filterNoticeNext){return}
  $notice=$script:filterNoticeQueue.Dequeue()
  Log ("Keyboard notification: "+$notice.Title+" | "+$notice.Detail)
  if(!$notice.IsFailure -and !$script:cfg.ConnectionNotices){return}
  $shown=$false
  if($script:shotHelper){
    $open=[Action]{Open-KeyboardNotice}
    $recover=if($notice.IsFailure){[Action]{Recover-KeyboardNotice}}else{$null}
    $shown=[KeySwitch21.HotkeyWindow]::ShowDeviceFeedback('鍵盤切換',$notice.Title,$notice.Detail,$open,$recover)
  }
  if(!$shown){$icon=if($notice.IsFailure){[Windows.Forms.ToolTipIcon]::Warning}else{[Windows.Forms.ToolTipIcon]::Info};$tip.ShowBalloonTip(5000,$notice.Title,$notice.Detail,$icon)}
  $script:filterNoticeNext=$now+([Diagnostics.Stopwatch]::Frequency*2)
}
$script:noticeSweepAt=0L
$timer=New-Object Windows.Forms.Timer
$timer.Interval=120
$timer.Add_Tick({
  $noticeNow=[Diagnostics.Stopwatch]::GetTimestamp()
  if($script:shotHelper -and $noticeNow -ge $script:noticeSweepAt){[KeySwitch21.SystemNotice]::Sweep();$script:noticeSweepAt=$noticeNow+[Diagnostics.Stopwatch]::Frequency}
  if($script:deviceWatch -and $script:deviceWatch.PowerSerial -ne $script:lastPowerSerial){
    $script:lastPowerSerial=$script:deviceWatch.PowerSerial
    if($script:filter){$script:filter.RequestPowerPause();$script:armed=$false;$script:cfg.Armed=$false}
  }
  if($script:deviceWatch -and $script:deviceWatch.Serial -ne $script:lastDeviceSerial){
    $script:lastDeviceSerial=$script:deviceWatch.Serial
    $hard=($script:deviceWatch.HardSerial -ne $script:lastHardDeviceSerial)
    $script:lastHardDeviceSerial=$script:deviceWatch.HardSerial
    Invalidate-ProfileRoute;$pDevice.Items.Clear();$script:profileDeviceChecked=[DateTime]::MinValue
    if($script:cfg.AutoProfile -and $script:shotHelper){$script:shotHelper.Stop();$script:shotWanted=-1}
    if($script:btAvailable){if($hard){Invalidate-Bluetooth}else{$script:btNext=0L}}
    if($script:cfg.ShotOnlyUSB){
      if($hard -or $script:cfg.AutoProfile){
        Invalidate-ShotProof
        if($script:shotHelper){$script:shotHelper.Stop();$script:shotWanted=-1}
      }else{
        # Refresh the selected keyboard without treating generic USB arrivals as disconnects.
        $script:shotRefresh=$true
        if(!$script:shotConnected){$script:shotTaskId=''}
      }
    }
    if($script:filter){if($hard){$script:filter.NotifyBroadRemoval()}else{$script:filter.NotifyTopologyChange()}}else{$script:homeRescanAt=[Diagnostics.Stopwatch]::GetTimestamp()+[Diagnostics.Stopwatch]::Frequency}
  }
  if($script:filter){$script:homeRescanAt=0L}
  if($script:homeRescanAt -gt 0 -and [Diagnostics.Stopwatch]::GetTimestamp() -ge $script:homeRescanAt -and !$script:filter -and !$script:scanTask -and !$deviceOptions.Visible -and !$script:closing){$script:homeRescanAt=0L;Start-Scan 'simple'}
  if(!$script:filter -and !$script:autoStartAttempted -and !$script:scanTask -and !$script:exitWatch -and !$script:closing){Try-AutoShield}
  if($script:pendingHomeApproval -and $script:filter -eq $script:pendingHomeApproval -and (Can-RememberShield $script:filter (Test-Path -LiteralPath $pause))){
    $script:pendingHomeApproval=$null
    try{
      $script:cfg.AutoShieldInternal=$script:cfg.Internal;$script:cfg.AutoShieldExternal=$script:cfg.External;$script:cfg.AutoShieldKind=$script:cfg.ExternalKind;$script:cfg.AutoShield=$true
      if(!(Test-ApprovedShieldPair $script:cfg)){throw 'Auto approval pair mismatch'}
      Save-Config;Sync-AutoShieldCheckbox
    }catch{Disable-AutoShield;State "無法記住自動切換偏好：$_"}
  }
  Refresh-ShieldUi
  Show-FilterNotice
  if(!$script:filter){return}
  $message=$script:filter.Status
  if($message -ne $script:filterLast){
    $script:filterLast=$message;State $message
  }
  if($script:exitWatch){
    $decision=Exit-RecoveryDecision $script:filter.IsRunning $script:filter.ReleaseFailed $script:exitWatch.ElapsedMilliseconds
    if($decision -eq 'Timeout'){
      $script:exitWatch=$null
      State '解除屏蔽等待逾時，未自動退出；請用滑鼠執行緊急恢復或重新開機。'
      Show-Window
      $tip.ShowBalloonTip(5000,'LAYR 解除屏蔽逾時','LAYR 保持開啟等待復原；若鍵盤仍無法使用，請用滑鼠重新開機。',[Windows.Forms.ToolTipIcon]::Warning)
      return
    }
  }
  if(!$script:filter.IsRunning){
    Show-FilterNotice
    $script:filterRecoveryFailed=$script:filter.ReleaseFailed
    $script:armed=$false;$script:cfg.Armed=$false
    # Unexpected termination (including power pause) requires deliberate manual rearm.
    # Keep the session marker if the pause marker cannot be written.
    $canClear=$true
    if(!$script:exitWatch -and (Test-ApprovedShieldPair $script:cfg)){
      try{Set-Content -LiteralPath $pause -Value 'STOP' -Encoding ASCII -ErrorAction Stop}
      catch{$canClear=$false;Log "Unable to persist safety pause: $_"}
      State ($message+'；自動屏蔽暫停，請手動重新啟用。')
    }
    if($canClear){Clear-CompletedFilterSession $script:filter}
    $script:filter=$null;$script:pendingHomeApproval=$null
    Refresh-ShieldUi
    try{Save-Config}catch{}
    if($script:exitWatch){
      $script:exitWatch=$null
      if($script:filterRecoveryFailed){
        Show-Window
        Notice '驅動未確認釋放。請用滑鼠重新開機；本次工作階段不再啟用屏蔽。' 'Warning'
      }else{
        $script:closing=$true;$f.Close()
      }
    }
  }
})

$bBase.Add_Click({
  if($script:scanTask){return}
  Pause-UI
  if(Test-Path -LiteralPath $journal){return}
  $script:baseline=$null
  Start-Scan 'baseline'
})
$bScan.Add_Click({
  if($script:scanTask){return}
  if($null -eq $script:baseline){State '請先斷開外接鍵盤並完成第一步。';return}
  Start-Scan 'inserted'
})


function Start-ShieldSession([string]$a,[string]$b,[string]$kind,[switch]$Automatic,[switch]$Remember){
  if($script:exitWatch){throw '正在等待安全退出，請稍候。'}
  if($script:filterRecoveryFailed){throw '本次工作階段曾發生解除失敗，請先重新開機。'}
  if(!$script:probeReady){throw '裝置掃描元件無法使用，請重新安裝。'}
  if($script:filter){throw '已在執行或解除屏蔽中。'}
  if($a -eq $b -or !(Safe-Id $a) -or !(Safe-Id $b) -or !(Test-HpInternal $a) -or $kind -notin @('USB','Bluetooth') -or ($kind -eq 'USB' -and $b -notmatch 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}')){throw '裝置安全檢查未通過。'}
  if(Test-Path -LiteralPath $journal){throw '舊版仍有未完成的復原，請先按緊急恢復。'}
  $lib=Join-Path $dir 'interception.dll'
  if(!(Test-Path -LiteralPath $lib)){throw '尚未安裝驅動，請先執行安裝包中的 DriverSetup.cmd 並重新開機。'}
  if($Automatic){
    if((Auto-ShieldDecision $script:cfg (Test-Path -LiteralPath $pause) (Test-Path -LiteralPath $journal) (Test-Path -LiteralPath $filterSessionFlag) $true) -ne 'Ready'){throw '自動屏蔽安全檢查未通過。'}
  }else{
    $script:autoStartAttempted=$true
    $extra=if(Test-Path -LiteralPath $filterSessionFlag){"上次屏蔽工作階段未確認正常結束。請先重新開機並確認兩把鍵盤、滑鼠可用，再繼續。"+[Environment]::NewLine}else{''}
    $rememberText=if($Remember){"本次通過裝置安全檢查後，會記住此組合，下次開啟 LAYR 自動切換。"+[Environment]::NewLine}else{''}
    $answer=[Windows.Forms.MessageBox]::Show(($extra+$rememberText+"測試版只屏蔽 HPQ8001 內建鍵盤輸入，不停用裝置。所選模式：$kind。請確定外接鍵盤、滑鼠或觸控板可用。藍牙只有即時連線確認且驅動辨識相符時才啟用。Interception 舊版驅動可能使裝置失效至重開機或影響遊戲反作弊。是否啟用自動安全確認？"),'安全確認','YesNo','Warning')
    if($answer -ne 'Yes'){return}
    $script:cfg.Internal=$a;$script:cfg.External=$b;$script:cfg.ExternalKind=$kind;$script:cfg.Armed=$false
    if(!(Test-ApprovedShieldPair $script:cfg)){Disable-AutoShield}
    Save-Config
    Remove-Item -LiteralPath $pause -Force -ErrorAction SilentlyContinue
    if(Test-Path -LiteralPath $pause){throw '無法解除暫停旗標。'}
  }
  $session=New-Object KeySwitch23.HpInputFilter($lib,$a,$b,$kind,$pause)
  # Written before Start; left behind on crash or uncertain release.
  Set-Content -LiteralPath $filterSessionFlag -Value $PID -Encoding ASCII -ErrorAction Stop
  $script:filter=$session;$script:filterLast=''
  $script:autoShieldSession=[bool]$Automatic;$script:autoStartAttempted=$true
  $session.Start();$script:armed=$true
  if($Remember -and !$Automatic){$script:pendingHomeApproval=$session}
  Refresh-ShieldUi
  State '正在檢查過濾驅動及指定鍵盤…'
}
function Try-AutoShield{
  # One attempt per run. The existing driver worker watches disconnection/reconnection.
  $script:autoStartAttempted=$true
  $ready=$script:probeReady -and !$script:filterRecoveryFailed -and (Test-Path -LiteralPath (Join-Path $dir 'interception.dll'))
  $decision=Auto-ShieldDecision $script:cfg (Test-Path -LiteralPath $pause) (Test-Path -LiteralPath $journal) (Test-Path -LiteralPath $filterSessionFlag) $ready
  if($decision -eq 'Off'){return}
  if($decision -ne 'Ready'){State '自動屏蔽未啟用：請手動確認安全狀態與裝置後重新啟用。';Show-Window;return}
  try{Start-ShieldSession ([string]$script:cfg.Internal) ([string]$script:cfg.External) ([string]$script:cfg.ExternalKind) -Automatic}
  catch{State "自動屏蔽未啟用：$($_.Exception.Message)";Show-Window;Queue-KeyboardNotice ([pscustomobject]@{Title='自動屏蔽未啟用';Detail=$_.Exception.Message;IsFailure=$true})}
}
function Show-DeviceOptions{
  if($deviceOptions.Visible){$deviceOptions.Activate();return}
  $deviceOptions.DialogResult=[Windows.Forms.DialogResult]::None
  [void]$deviceOptions.ShowDialog($f);Refresh-ShieldUi
}
$bOptions.Add_Click({Show-DeviceOptions})
$bOptionsClose.Add_Click({$deviceOptions.DialogResult=[Windows.Forms.DialogResult]::OK})
$bIdentify.Add_Click({if(!$script:filter -and !$script:scanTask){Start-Scan 'simple'}})
$bPauseShield.Add_Click({Pause-UI;Refresh-ShieldUi})
$bArm.Add_Click({
  if($script:filter -or $script:scanTask -or $script:closing){Refresh-ShieldUi;return}
  try{
    $action=Home-Action (Read-ShieldUiState) ([bool]$in.SelectedItem) ([bool]$ex.SelectedItem) (Test-Path -LiteralPath (Join-Path $dir 'interception.dll')) $script:homeScanState
    switch($action){
      'Scan'{Start-Scan 'simple'}
      'Choose'{Show-DeviceOptions}
      'Driver'{
        if([Windows.Forms.MessageBox]::Show('LAYR 將先安全關閉，再開啟選用鍵盤驅動安裝程式。此第三方驅動可能與 Windows 11 不相容；完成後須重新開機。快捷鍵不需要此驅動。是否繼續？','鍵盤支援','YesNo','Warning') -eq 'Yes'){
          $script:driverInstallRequested=$true;$script:closing=$true;$f.Close()
        }
      }
      'Enable'{Start-ShieldSession $in.SelectedItem.Id $ex.SelectedItem.Id $ex.SelectedItem.Kind -Remember}
    }
  }catch{State "無法啟用：$($_.Exception.Message)";Queue-KeyboardNotice ([pscustomobject]@{Title='無法啟用屏蔽';Detail=$_.Exception.Message;IsFailure=$true})}
})
$autoShield.Add_CheckedChanged({
  if($script:autoShieldSync){return}
  try{
    if(!$autoShield.Checked){Disable-AutoShield;Save-Config;State '下次啟動不會自動屏蔽；目前工作階段不受影響。';return}
    if(!$script:filter -or !$script:filter.IsRunning -or $script:filter.IsStopping -or !($script:filter.IsBlocked -or $script:filter.IsAwaitingProof) -or $script:filter.ReleaseFailed -or (Test-Path -LiteralPath $pause)){throw '請先啟用屏蔽，等候指定鍵盤通過自動安全確認。'}
    $answer=[Windows.Forms.MessageBox]::Show('僅記住目前通過裝置安全確認的內外接鍵盤組合。USB 接收器存在不代表無線鍵盤已開機；請保留滑鼠／觸控板可用。如果驅動回讀為 0x0000，背景監控會繼續，尚無實際證據時不顯示成功。睡眠、異常停止及緊急暫停後須手動重新啟用。是否允許下次開啟 LAYR 自動檢查並屏蔽？','自動屏蔽安全確認','YesNo','Warning')
    if($answer -ne 'Yes'){Disable-AutoShield;Save-Config;return}
    if(!$script:filter -or !$script:filter.IsRunning -or $script:filter.IsStopping -or !($script:filter.IsBlocked -or $script:filter.IsAwaitingProof) -or $script:filter.ReleaseFailed -or (Test-Path -LiteralPath $pause)){throw '目前屏蔽已變更，請重新確認。'}
    $script:cfg.AutoShieldInternal=$script:cfg.Internal;$script:cfg.AutoShieldExternal=$script:cfg.External;$script:cfg.AutoShieldKind=$script:cfg.ExternalKind;$script:cfg.AutoShield=$true
    if(!(Test-ApprovedShieldPair $script:cfg)){throw '裝置組合未通過安全檢查。'}
    Save-Config;State '已允許下次啟動自動屏蔽；仍會重新驗證指定鍵盤。'
  }catch{Disable-AutoShield;try{Save-Config}catch{};State "未啟用自動屏蔽：$($_.Exception.Message)";Notice $_.Exception.Message 'Warning'}
})

$startup.Add_CheckedChanged({
  try{Login-Task $startup.Checked;$script:cfg.Startup=$startup.Checked;Save-Config;State '已更新登入啟動設定。'}
  catch{State "登入啟動設定未完成：$_"}
})
$bStop.Add_Click({Pause-UI -All})
$mStop.Add_Click({Pause-UI -All})
$mShieldOnly.Add_Click({Pause-UI;Refresh-ShieldUi})
$bHide.Add_Click({$deviceOptions.DialogResult=[Windows.Forms.DialogResult]::OK;$f.Hide()})
$mOpen.Add_Click({Show-Window;Refresh-ShieldUi;if($script:filter){State ([string]$script:filter.Status)}})
$mBackups.Add_Click({
  try{
    $backupFolder=Join-Path $dir 'settings-backups'
    if(!(Test-Path -LiteralPath $backupFolder)){Notice '尚無升級備份。首次覆蓋更新時會建立。';return}
    Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList ('"'+$backupFolder+'"')
  }catch{Notice "無法開啟備份資料夾：$($_.Exception.Message)" 'Error'}
})
$mBackup.Add_Click({
  $dialog=New-Object Windows.Forms.SaveFileDialog
  try{
    $dialog.Title='匯出完整設定（含裝置識別、快捷文字及路徑；請勿公開分享）'
    $dialog.Filter='JSON (*.json)|*.json';$dialog.FileName=('LAYR-settings-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'.json')
    if($dialog.ShowDialog() -ne [Windows.Forms.DialogResult]::OK){return}
    if([IO.Path]::GetFullPath($dialog.FileName) -eq [IO.Path]::GetFullPath($config)){throw '請選擇設定檔以外的位置。'}
    Save-Config
    [IO.File]::Copy($config,$dialog.FileName,$true)
    if((Get-FileHash -LiteralPath $config).Hash -ne (Get-FileHash -LiteralPath $dialog.FileName).Hash){throw '備份驗證失敗。'}
    Notice '完整設定已匯出並核對。請妥善保存，勿公開分享。'
  }catch{Notice "匯出失敗：$($_.Exception.Message)" 'Error'}finally{$dialog.Dispose()}
})
$mRestore.Add_Click({
  if($script:filter -and $script:filter.IsRunning){Notice '請先使用緊急恢復／一鍵暫停全部，等候解除屏蔽完成，再還原設定。' 'Warning';return}
  if($script:shortcutEditing){return}
  $dialog=New-Object Windows.Forms.OpenFileDialog
  $dialog.Title='選擇完整 LAYR 設定備份';$dialog.Filter='JSON (*.json)|*.json';$dialog.CheckFileExists=$true
  try{
    if($dialog.ShowDialog() -ne [Windows.Forms.DialogResult]::OK){return}
    if((Get-Item -LiteralPath $dialog.FileName).Length -gt 1048576){throw 'Settings backup exceeds 1 MB.'}
    $data=Get-Content -LiteralPath $dialog.FileName -Raw -Encoding UTF8 | ConvertFrom-Json
    $next=Convert-RestoreSettings $data $script:cfg
    $count=@($next.Profiles).Count
    $answer=[Windows.Forms.MessageBox]::Show("還原 $count 個設定檔及其規則、偏好？會先備份目前設定。還原後所有快捷鍵、Fn、進階規則、自動設定檔切換與屏蔽皆停用。保留本機內建／外接裝置選擇及登入啟動設定；請檢查還原的裝置綁定、快捷文字和執行路徑，再手動啟用。",'安全還原設定','YesNo','Warning')
    if($answer -ne 'Yes'){return}
    if($script:filter -and $script:filter.IsRunning){throw '請先完成屏蔽解除。'}
    Save-Config
    $null=Backup-BeforeRestore $dir
    if($script:shotHelper){$script:shotHelper.Stop()}
    Set-Content -LiteralPath $fnPause -Value STOP -Encoding ASCII
    Set-Content -LiteralPath $pause -Value STOP -Encoding ASCII
    # Atomic settings write. Only after successful disk commit replace the in-memory config.
    Save-Json $config $next
    $script:cfg=$next;$script:shotWanted=-1;$script:armed=$false;$script:autoStartAttempted=$true;Sync-AutoShieldCheckbox
    Invalidate-ProfileRoute;Invalidate-ShotProof
    if($script:shotHelper){[KeySwitch21.HotkeyWindow]::CaptureNoticesEnabled=[bool]$script:cfg.CaptureNotices;[KeySwitch21.HotkeyWindow]::BrightnessGlassOptions=Get-GlassOptions $script:cfg.BrightnessGlass;[KeySwitch21.HotkeyWindow]::CustomCaptureFolder=if($script:cfg.CaptureFolder -is [string]){$script:cfg.CaptureFolder}else{'<invalid>'}}
    $bStudio.Text=('Keyboard Studio  ·  '+(Profile-Name $script:cfg.ActiveProfile))
    Refresh-Studio;Update-Shot -Force
    Notice '還原完成，原設定已備份。所有自訂輸入維持暫停；請檢查規則後手動啟用。外觀／語言於下次啟動套用。'
  }catch{Notice "還原未完成：$($_.Exception.Message)" 'Warning'}finally{$dialog.Dispose()}
})
$mProfiles.Add_DropDownOpening({
  $mProfiles.DropDownItems.Clear()
  foreach($profile in @($script:cfg.Profiles)){
    $item=$mProfiles.DropDownItems.Add([string]$profile.Name)
    $item.Tag=$profile.Id;$item.Checked=($profile.Id -eq $script:cfg.ActiveProfile)
    $item.Enabled=(!$script:shortcutEditing -and !$script:exitWatch)
    $item.Add_Click({
      param($sender,$e)
      try{
        if($script:shortcutEditing -or $script:exitWatch){return}
        $script:cfg.AutoProfile=$false;Invalidate-ProfileRoute
        Switch-Profile ([string]$sender.Tag);Save-Config;Update-Shot -Force
        State ('已手動切換設定檔：'+(Profile-Name $script:cfg.ActiveProfile))
      }catch{State "設定檔切換失敗：$_"}
    })
  }
})
$bGuide.Add_Click({Open-GettingStarted});$mGuide.Add_Click({Show-Window;Open-GettingStarted})
$tip.Add_DoubleClick({Show-Window})
$tip.Add_BalloonTipClicked({if(!$script:shotHelper -or ![KeySwitch21.SystemNotice]::BalloonClicked()){Open-KeyboardNotice}})
$mExit.Add_Click({
  if($script:exitWatch){return}
  Pause-UI -ForExit
  if(Test-Path -LiteralPath $journal){return}
  if($script:filter -and $script:filter.IsRunning){
    $script:exitWatch=[Diagnostics.Stopwatch]::StartNew()
    State '正在等待驅動釋放內建鍵盤，完成後會自動離開。'
    return
  }
  if($script:filterRecoveryFailed -or ($script:filter -and $script:filter.ReleaseFailed)){
    if([Windows.Forms.MessageBox]::Show('解除屏蔽未確認。建議先重新開機。確定仍要離開 LAYR？','LAYR','YesNo','Warning') -ne 'Yes'){return}
  }
  $script:closing=$true;$f.Close()
})
$f.Add_FormClosing({
  param($sender,$e)
  if(!$script:closing -and $e.CloseReason -eq 'UserClosing'){$e.Cancel=$true;$f.Hide();return}
  $timer.Stop()
  if($script:filter){$script:filter.RequestStop();[void]$script:filter.WaitStopped(1000);if($script:closing -or $e.CloseReason -eq 'WindowsShutDown'){Clear-CompletedFilterSession $script:filter}}
  try{With-Lock {Restore-Inner}}catch{Log "Close recovery error: $_"}
  if($script:taskbarIdentityReady -and $f.IsHandleCreated){try{[LayrShell.TaskbarIdentity]::ClearWindow($f.Handle)}catch{Log "Taskbar cleanup: $_"}}
})
try{
  if(Test-Path -LiteralPath $journal){Stop-Auto}
  Start-Scan 'simple'
}catch{State "初始化不完整：$($_.Exception.Message)"}
$timer.Start()
try{
  # A tray-only context starts hidden if login auto-start was requested.
  $f.Add_Shown({if($AtLogon -and ($script:armed -or (Test-ApprovedShieldPair $script:cfg) -or [bool]$script:cfg.AdvancedEnabled -or [bool]$script:cfg.FunctionRowsEnabled -or ([bool]$script:cfg.ShortcutsEnabled -and @($script:cfg.ShortcutRules).Count -gt 0))){$f.Hide()}elseif(!$AtLogon -and !$script:cfg.OnboardingSeen){$script:cfg.OnboardingSeen=$true;try{Save-Config}catch{}}})
  if($script:cfg.AutoUpdate){Start-ReleaseCheck}
  [Windows.Forms.Application]::Run($f)
}finally{
  if($script:filter){$script:filter.RequestStop();[void]$script:filter.WaitStopped(1000);if($script:closing){Clear-CompletedFilterSession $script:filter}}
  $timer.Stop();$scanTimer.Stop();$scanTimer.Dispose();$tip.Visible=$false;$tip.Dispose()
  $btTimer.Stop();$btTimer.Dispose();if($script:probeReady){Clear-BluetoothStatus}
  $shotTimer.Stop();$shotTimer.Dispose();if($script:shotHelper){$script:shotHelper.Dispose()}
  $profileTimer.Stop();$profileTimer.Dispose();$pDeviceTimer.Stop();$pDeviceTimer.Dispose();$releaseTimer.Stop();$releaseTimer.Dispose();$diagTimer.Stop();$diagTimer.Dispose();$studio.Dispose()
  $shotForm.Dispose();$fnForm.Dispose();$quickForm.Dispose();$deviceOptions.Dispose();$pairMenu.Dispose();$hjMenu.Dispose();$templateMenu.Dispose()
  if($brandPicture.Image){$brandPicture.Image.Dispose()}
  if($script:deviceWatch){$script:deviceWatch.Dispose()}
  try{With-Lock {Restore-Inner}}catch{Log "Final recovery error: $_"}
  $uiMutex.ReleaseMutex();$uiMutex.Dispose()
}

if($script:driverInstallRequested){
  try{
    $driverSetup=Join-Path $dir 'DriverSetup.ps1'
    if(!(Test-Path -LiteralPath $driverSetup) -or ((Get-Item -LiteralPath $driverSetup).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Driver setup unavailable'}
    Start-Process -FilePath $ps -ArgumentList ('-NoProfile -STA -ExecutionPolicy Bypass -File "'+$driverSetup+'"')
  }catch{Notice "無法開啟鍵盤支援安裝：$_" 'Error'}
}
