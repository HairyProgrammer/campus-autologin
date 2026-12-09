param(
    [ValidateSet('Setup','Run','Status','StatusGui','Uninstall','UninstallGui','UpdatePrompt')]
    [string]$Mode = 'Setup'
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# ==================== 版本与 GitHub 更新源配置 ====================
$ScriptVersion     = '2.2.1'
$ScriptUpdateDate  = '2026-12-09'
$ScriptUpdateNotes = '修复断网重定向网址/AC参数(172.16.253.1)动态识别与后台守护脚本热重载，避免旧进程驻留锁死旧接口'
$GitHubRepoOwner   = 'HairyProgrammer'
$GitHubRepoName    = 'campus-autologin'
$GitHubBranch      = 'master'
# ==================================================================

$DataDir = Join-Path $env:LOCALAPPDATA 'CampusAutoLogin'
$CredentialFile = Join-Path $DataDir 'credential.xml'
$ConfigFile = Join-Path $DataDir 'config.json'
$LogFile = Join-Path $DataDir 'status.log'
$StopFile = Join-Path $DataDir 'stop'
$TriggerFile = Join-Path $DataDir 'trigger'
$StartupFile = Join-Path ([Environment]::GetFolderPath('Startup')) 'CampusAutoLogin.vbs'
$DesktopDir = [Environment]::GetFolderPath('Desktop')
$DesktopShortcut = Join-Path $DesktopDir '校园网状态.lnk'
$LegacyShortcut = Join-Path $DesktopDir '校园网自动登录状态.lnk'
$MutexName = 'Local\CampusAutoLogin172162533'
$UpdatePromptMutexName = 'Local\CampusAutoLoginUpdatePrompt'
$WorkerVersionFile = Join-Path $DataDir 'worker.ver'
$BaseHost = '172.16.253.3'
$Base = "http://$BaseHost"
$DefaultPortalPort = 803
$DefaultAcIp = '172.16.253.1'
$IntervalPresets = @(3, 5, 10, 15, 30, 60)

Add-Type -AssemblyName System.Net.Http
$handler = New-Object System.Net.Http.HttpClientHandler
$handler.UseProxy = $false
$handler.AllowAutoRedirect = $false
$handler.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
$client = New-Object System.Net.Http.HttpClient($handler)
$client.Timeout = [TimeSpan]::FromSeconds(8)

$script:DynamicBaseHost = $BaseHost
$script:DynamicBase = $Base
$script:CachedJsMeta = $null
$script:CachedJsMetaAt = [DateTime]::MinValue
$script:LastRedirectHints = @{ UserIp = ''; AcIp = ''; AcName = ''; UserMac = ''; Vlan = '0' }

function Get-AppConfig {
    $interval = 5
    $autoStart = if (Test-Path -LiteralPath $CredentialFile) { Test-Path -LiteralPath $StartupFile } else { $true }
    $autoCheckUpdate = $true
    $skippedHash = ''
    if (Test-Path -LiteralPath $ConfigFile) {
        try {
            $raw = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $raw.CheckIntervalSec) {
                $parsed = [int]$raw.CheckIntervalSec
                $interval = [Math]::Max(2, [Math]::Min(3600, $parsed))
            }
            if ($null -ne $raw.AutoStart) {
                $autoStart = [bool]$raw.AutoStart
            }
            if ($null -ne $raw.AutoCheckUpdate) {
                $autoCheckUpdate = [bool]$raw.AutoCheckUpdate
            }
            if ($null -ne $raw.SkippedUpdateHash) {
                $skippedHash = [string]$raw.SkippedUpdateHash
            }
        } catch {}
    }
    return [pscustomobject]@{
        CheckIntervalSec  = $interval
        AutoStart         = $autoStart
        AutoCheckUpdate   = $autoCheckUpdate
        SkippedUpdateHash = $skippedHash
        StartupInstalled  = (Test-Path -LiteralPath $StartupFile)
    }
}

function Sync-StartupEntry([bool]$EnableAutoStart) {
    if ($EnableAutoStart) {
        $installed = Join-Path $DataDir 'campus-autologin.ps1'
        if (-not (Test-Path -LiteralPath $installed)) { $installed = $PSCommandPath }
        $command = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $installed + '" -Mode Run'
        $vbs = 'CreateObject("WScript.Shell").Run "' + $command.Replace('"','""') + '", 0, False'
        Set-Content -LiteralPath $StartupFile -Value $vbs -Encoding Unicode
    } else {
        if (Test-Path -LiteralPath $StartupFile) {
            Remove-Item -LiteralPath $StartupFile -Force -ErrorAction SilentlyContinue
        }
    }
}

function Save-AppConfig([int]$IntervalSec, [bool]$AutoStart, [bool]$AutoCheckUpdate = $true, [string]$SkippedUpdateHash = $null) {
    $existing = Get-AppConfig
    $safeInterval = [Math]::Max(2, [Math]::Min(3600, $IntervalSec))
    $finalHash = if ($null -ne $SkippedUpdateHash) { $SkippedUpdateHash } else { $existing.SkippedUpdateHash }
    if (-not (Test-Path -LiteralPath $DataDir)) {
        [void](New-Item -ItemType Directory -Path $DataDir -Force)
    }
    $cfgObj = [ordered]@{
        CheckIntervalSec  = $safeInterval
        AutoStart         = $AutoStart
        AutoCheckUpdate   = $AutoCheckUpdate
        SkippedUpdateHash = $finalHash
    }
    $json = $cfgObj | ConvertTo-Json
    Set-Content -LiteralPath $ConfigFile -Value $json -Encoding UTF8
    Sync-StartupEntry -EnableAutoStart $AutoStart
}

function Get-NormalizedScriptText([string]$RawText) {
    if ([string]::IsNullOrEmpty($RawText)) { return '' }
    $clean = $RawText.TrimStart([char]0xFEFF)
    $clean = $clean -replace "`r?`n", "`r`n"
    return $clean.TrimEnd() + "`r`n"
}

function Get-StringSha256([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
        $hashBytes = $sha.ComputeHash($bytes)
        return ([BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Get-GitHubUpdateInfo {
    $ts = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $rawUrl1 = "https://raw.githubusercontent.com/$GitHubRepoOwner/$GitHubRepoName/$GitHubBranch/campus-autologin.ps1?t=$ts"
    $apiUrl  = "https://api.github.com/repos/$GitHubRepoOwner/$GitHubRepoName/contents/campus-autologin.ps1?ref=$GitHubBranch"
    $rawUrl2 = "https://github.com/$GitHubRepoOwner/$GitHubRepoName/raw/$GitHubBranch/campus-autologin.ps1?t=$ts"

    $fetchedText = $null
    $sourceUsed = ''

    foreach ($useProxy in @($true, $false)) {
        if ($null -ne $fetchedText) { break }
        $ghHandler = New-Object System.Net.Http.HttpClientHandler
        $ghHandler.UseProxy = $useProxy
        $ghHandler.AllowAutoRedirect = $true
        $ghHandler.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
        $ghClient = New-Object System.Net.Http.HttpClient($ghHandler)
        $ghClient.Timeout = [TimeSpan]::FromSeconds(8)
        $ghClient.DefaultRequestHeaders.UserAgent.ParseAdd("CampusAutoLogin/$ScriptVersion")
        $ghClient.DefaultRequestHeaders.CacheControl = New-Object System.Net.Http.Headers.CacheControlHeaderValue -Property @{ NoCache = $true }
        try {
            foreach ($candidate in @(
                @{ Type = 'raw'; Url = $rawUrl1; Name = 'GitHub Raw' },
                @{ Type = 'api'; Url = $apiUrl;  Name = 'GitHub API' },
                @{ Type = 'raw'; Url = $rawUrl2; Name = 'GitHub Mirror' }
            )) {
                $resp = $null
                try {
                    $resp = $ghClient.GetAsync($candidate.Url).GetAwaiter().GetResult()
                    if (-not $resp.IsSuccessStatusCode) { continue }
                    $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                    if ($candidate.Type -eq 'api') {
                        $jsonObj = $body | ConvertFrom-Json
                        if ($jsonObj.content) {
                            $b64Clean = ([string]$jsonObj.content) -replace '\s+', ''
                            $decodedBytes = [Convert]::FromBase64String($b64Clean)
                            $body = [Text.Encoding]::UTF8.GetString($decodedBytes)
                        } else { continue }
                    }
                    if ($body -match 'Local\\CampusAutoLogin172162533' -and $body -match 'function\s+Show-StatusWindow') {
                        $fetchedText = $body
                        $sourceUsed = $candidate.Name
                        break
                    }
                } catch {} finally {
                    if ($null -ne $resp) { $resp.Dispose() }
                }
            }
        } finally {
            $ghClient.Dispose()
        }
    }

    if ([string]::IsNullOrWhiteSpace($fetchedText)) {
        throw '无法连接 GitHub 更新源，请检查外网连接后重试。'
    }

    $normalizedRemote = Get-NormalizedScriptText $fetchedText
    $tokens = $null; $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($normalizedRemote, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        throw '远端脚本语法校验未通过，已自动拦截更新以保护本机环境。'
    }

    $remoteVer = '0.0.0'
    $remoteDate = ''
    $remoteNotes = '包含最新功能优化与校园网协议适配'
    if ($normalizedRemote -match '\$ScriptVersion\s*=\s*[''"]([^''"]+)[''"]') { $remoteVer = $Matches[1].Trim() }
    if ($normalizedRemote -match '\$ScriptUpdateDate\s*=\s*[''"]([^''"]+)[''"]') { $remoteDate = $Matches[1].Trim() }
    if ($normalizedRemote -match '\$ScriptUpdateNotes\s*=\s*[''"]([^''"]+)[''"]') { $remoteNotes = $Matches[1].Trim() }

    $localTarget = if ($PSCommandPath -and (Test-Path -LiteralPath $PSCommandPath)) {
        $PSCommandPath
    } else {
        Join-Path $DataDir 'campus-autologin.ps1'
    }
    $localRaw = [IO.File]::ReadAllText($localTarget, [Text.Encoding]::UTF8)
    $normalizedLocal = Get-NormalizedScriptText $localRaw

    $remoteHash = Get-StringSha256 $normalizedRemote
    $localHash  = Get-StringSha256 $normalizedLocal

    $hasUpdate = $false
    $updateKind = 'None'
    if ($remoteVer -match '^v?(\d+(?:\.\d+){1,3})' -and $ScriptVersion -match '^v?(\d+(?:\.\d+){1,3})') {
        $vRemoteStr = if ($remoteVer -match '^v?(\d+(?:\.\d+){1,3})') { $Matches[1] } else { '0.0.0' }
        $vLocalStr  = if ($ScriptVersion -match '^v?(\d+(?:\.\d+){1,3})') { $Matches[1] } else { '0.0.0' }
        $vRemote = [version]$vRemoteStr
        $vLocal  = [version]$vLocalStr
        if ($vRemote -gt $vLocal) {
            $hasUpdate = $true
            $updateKind = 'NewVersion'
        } elseif ($vRemote -eq $vLocal -and $remoteHash -ne $localHash) {
            $hasUpdate = $true
            $updateKind = 'Hotfix'
        }
    } elseif ($remoteHash -ne $localHash) {
        $hasUpdate = $true
        $updateKind = 'Hotfix'
    }

    return [pscustomobject]@{
        HasUpdate        = $hasUpdate
        UpdateKind       = $updateKind
        LocalVersion     = $ScriptVersion
        RemoteVersion    = $remoteVer
        RemoteDate       = $remoteDate
        RemoteNotes      = $remoteNotes
        RemoteHash       = $remoteHash
        LocalHash        = $localHash
        NormalizedScript = $normalizedRemote
        Source           = $sourceUsed
    }
}

function Install-GitHubScriptUpdate([object]$UpdateInfo) {
    if ($null -eq $UpdateInfo -or [string]::IsNullOrWhiteSpace($UpdateInfo.NormalizedScript)) {
        throw '更新包内容为空。'
    }
    if (-not (Test-Path -LiteralPath $DataDir)) {
        [void](New-Item -ItemType Directory -Path $DataDir -Force)
    }

    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    $installed = Join-Path $DataDir 'campus-autologin.ps1'

    if (Test-Path -LiteralPath $installed) {
        Copy-Item -LiteralPath $installed -Destination "$installed.bak" -Force -ErrorAction SilentlyContinue
    }
    $tmpFile = "$installed.tmp"
    [IO.File]::WriteAllText($tmpFile, $UpdateInfo.NormalizedScript, $utf8Bom)
    Move-Item -LiteralPath $tmpFile -Destination $installed -Force

    # If the user launched from an external folder (e.g. downloaded directory), keep it updated too
    if ($PSCommandPath -and ($PSCommandPath -ne $installed) -and (Test-Path -LiteralPath $PSCommandPath)) {
        try {
            $extTmp = "$PSCommandPath.tmp"
            [IO.File]::WriteAllText($extTmp, $UpdateInfo.NormalizedScript, $utf8Bom)
            Move-Item -LiteralPath $extTmp -Destination $PSCommandPath -Force
        } catch {}
    }

    # Best-effort update local README if present alongside external script
    if ($PSCommandPath -and ($PSCommandPath -ne $installed)) {
        try {
            $parentDir = Split-Path -Parent $PSCommandPath
            $readmeCandidates = @(
                (Join-Path $parentDir 'README.md'),
                (Join-Path $parentDir 'campus-autologin-README.md')
            ) | Where-Object { Test-Path -LiteralPath $_ }
            if ($readmeCandidates.Count -gt 0) {
                $ghH = New-Object System.Net.Http.HttpClientHandler
                $ghH.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
                $ghC = New-Object System.Net.Http.HttpClient($ghH)
                $ghC.Timeout = [TimeSpan]::FromSeconds(5)
                $ghC.DefaultRequestHeaders.UserAgent.ParseAdd("CampusAutoLogin/$ScriptVersion")
                try {
                    $ts = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                    $rmUrl = "https://raw.githubusercontent.com/$GitHubRepoOwner/$GitHubRepoName/$GitHubBranch/README.md?t=$ts"
                    $rmResp = $ghC.GetAsync($rmUrl).GetAwaiter().GetResult()
                    if ($rmResp.IsSuccessStatusCode) {
                        $rmText = $rmResp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                        if (-not [string]::IsNullOrWhiteSpace($rmText)) {
                            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
                            foreach ($rmPath in $readmeCandidates) {
                                [IO.File]::WriteAllText($rmPath, $rmText, $utf8NoBom)
                            }
                        }
                    }
                    $rmResp.Dispose()
                } finally { $ghC.Dispose() }
            }
        } catch {}
    }

    $cfg = Get-AppConfig
    Save-AppConfig -IntervalSec $cfg.CheckIntervalSec -AutoStart $cfg.AutoStart -AutoCheckUpdate $cfg.AutoCheckUpdate -SkippedUpdateHash $UpdateInfo.RemoteHash
    Write-Status "[UPD] Updated from GitHub to v$($UpdateInfo.RemoteVersion) (source=$($UpdateInfo.Source))."

    if (Test-Path -LiteralPath $CredentialFile) {
        Start-Worker -ForceRestart $true
    }
}

function ConvertTo-Utf8Base64([string]$Text) {
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text))
}

function Get-DrcomXorKey([string]$KeyText) {
    $ret = 0
    if ([string]::IsNullOrEmpty($KeyText)) { return 0 }
    foreach ($ch in $KeyText.ToCharArray()) {
        $ret = $ret -bxor [int][char]$ch
    }
    return $ret
}

function Protect-DrcomValue([string]$PlainText, [int]$XorKey) {
    if ([string]::IsNullOrEmpty($PlainText)) { return '' }
    $bytes = [Text.Encoding]::UTF8.GetBytes($PlainText)
    $sb = New-Object Text.StringBuilder ($bytes.Length * 2)
    foreach ($b in $bytes) {
        [void]$sb.Append(('{0:x2}' -f ($b -bxor $XorKey)))
    }
    return $sb.ToString()
}

function Get-PortalJson([string]$Url) {
    $response = $client.GetAsync($Url).GetAwaiter().GetResult()
    try {
        [void]$response.EnsureSuccessStatusCode()
        $raw = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if ($raw -notmatch '(?s)^\s*(?:[\w.]+\s*\(\s*)?(\{.*\})\s*\)?\s*;?\s*$') { throw 'Invalid portal response' }
        return ($Matches[1] | ConvertFrom-Json)
    } finally { $response.Dispose() }
}

function Update-RedirectHintsFromText([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    if ($Text -match 'https?://([0-9]{1,3}(?:\.[0-9]{1,3}){3}|[A-Za-z0-9.\-]+\.ahu\.edu\.cn)(?::\d+)?/(?:a\d+\.htm|eportal|index\.htm)') {
        $detectedHost = $Matches[1]
        if ($detectedHost -ne $script:DynamicBaseHost) {
            $script:DynamicBaseHost = $detectedHost
            $script:DynamicBase = "http://$detectedHost"
            $script:CachedJsMeta = $null
        }
    }
    if ($Text -match '(?:wlanuserip|userip|wlan_user_ip)=([0-9]{1,3}(?:\.[0-9]{1,3}){3})') {
        $script:LastRedirectHints.UserIp = $Matches[1]
    }
    if ($Text -match '(?:wlanacip|acip|switchip|nasip|nas-ip)=([0-9]{1,3}(?:\.[0-9]{1,3}){3})') {
        $script:LastRedirectHints.AcIp = $Matches[1]
    }
    if ($Text -match '(?:wlanacname|sysname|nasname|nas-name)=([^&"''\s<>]*)') {
        $script:LastRedirectHints.AcName = [Uri]::UnescapeDataString($Matches[1])
    }
    if ($Text -match '(?:wlanusermac|usermac|mac)=([0-9A-Fa-f:\-]{12,17})') {
        $cleanMac = ($Matches[1] -replace '[:\-]','').ToLowerInvariant()
        if ($cleanMac -notmatch '^0+$') { $script:LastRedirectHints.UserMac = $cleanMac }
    }
    if ($Text -match '(?:vlanid|vlan)=(\d{1,4})') {
        $script:LastRedirectHints.Vlan = $Matches[1]
    }
}

function Get-CampusEthernetMac([string]$TargetIp = '') {
    $nics = @([Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
        Where-Object { $_.OperationalStatus -eq 'Up' -and $_.NetworkInterfaceType -eq 'Ethernet' })
    foreach ($nic in $nics) {
        $ips = @($nic.GetIPProperties().UnicastAddresses | ForEach-Object { $_.Address.ToString() })
        if ([string]::IsNullOrWhiteSpace($TargetIp) -or ($ips -contains $TargetIp)) {
            $mac = ($nic.GetPhysicalAddress().ToString() -replace '[^0-9A-Fa-f]','').ToLowerInvariant()
            if ($mac.Length -eq 12 -and $mac -notmatch '^0+$') { return $mac }
        }
    }
    return ''
}

function Get-PortalJsMetadata([bool]$ForceRefresh = $false) {
    if ((-not $ForceRefresh) -and ($null -ne $script:CachedJsMeta) -and (([DateTime]::Now - $script:CachedJsMetaAt).TotalMinutes -lt 30)) {
        return $script:CachedJsMeta
    }
    $activeBase = $script:DynamicBase
    $meta = [pscustomobject]@{
        PortalBase      = $activeBase
        PortalHost      = $script:DynamicBaseHost
        EpHttpPort      = $DefaultPortalPort
        PageDataEncrypt = '1'
        EncryptionType  = '1'
        SecretKey       = 'drcom'
        JsVersion       = '4.2.1'
    }
    try {
        $rootResp = $client.GetAsync("$activeBase/").GetAwaiter().GetResult()
        $jsRel = 'a41.js'
        try {
            $rootHtml = $rootResp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            if ($rootHtml -match 'src=["''](a41\.js[^"'']*)["'']') {
                $jsRel = $Matches[1]
            }
        } finally { $rootResp.Dispose() }

        $jsResp = $client.GetAsync("$activeBase/$jsRel").GetAwaiter().GetResult()
        try {
            $jsBytes = $jsResp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
            $jsText = [Text.Encoding]::ASCII.GetString($jsBytes)
            if ($jsText -match 'var\s+epHTTPPort\s*=\s*(\d+)\s*;') {
                $meta.EpHttpPort = [int]$Matches[1]
            }
            if ($jsText -match 'var\s+page_data_encrypt\s*=\s*[''"]?(\d+)[''"]?\s*;') {
                $meta.PageDataEncrypt = $Matches[1]
            }
            if ($jsText -match 'var\s+encryption_type\s*=\s*[''"]?(\d+)[''"]?\s*;') {
                $meta.EncryptionType = $Matches[1]
            }
            if ($jsText -match 'var\s+secret_key\s*=\s*[''"]([^''"]+)[''"]\s*;') {
                $meta.SecretKey = $Matches[1]
            }
        } finally { $jsResp.Dispose() }
        $script:CachedJsMeta = $meta
        $script:CachedJsMetaAt = [DateTime]::Now
    } catch {}
    return $meta
}

function Get-PortalRuntimeConfig([string]$ClientIp, [string]$AcIp, [bool]$ForceRefresh = $false) {
    $jsMeta = Get-PortalJsMetadata -ForceRefresh $ForceRefresh
    $port = $jsMeta.EpHttpPort
    $activeBase = $jsMeta.PortalBase
    $rt = [pscustomobject]@{
        PortalBase      = $activeBase
        PortalHost      = $jsMeta.PortalHost
        EpHttpPort      = $port
        PageDataEncrypt = $jsMeta.PageDataEncrypt
        EncryptionType  = $jsMeta.EncryptionType
        SecretKey       = $jsMeta.SecretKey
        JsVersion       = $jsMeta.JsVersion
        ProgramIndex    = ''
        PageIndex       = ''
        LoginMethod     = 1
        NoFilterBase64  = 1
        AccountPrefix   = 0
        EnableR3        = 0
        Rcn             = ''
    }
    $effAc = if (-not [string]::IsNullOrWhiteSpace($AcIp)) { $AcIp } else { $DefaultAcIp }
    $ipB64 = ConvertTo-Utf8Base64 $ClientIp
    $acB64 = ConvertTo-Utf8Base64 $effAc
    $vRand = Get-Random -Minimum 500 -Maximum 10499
    $cfgUrl = "${activeBase}:${port}/eportal/portal/page/loadConfig?callback=dr1001&program_index=&wlan_vlan_id=0&wlan_user_ip=$([Uri]::EscapeDataString($ipB64))&wlan_user_ipv6=&wlan_user_ssid=&wlan_user_areaid=&wlan_ac_ip=$([Uri]::EscapeDataString($acB64))&wlan_ap_mac=000000000000&gw_id=000000000000&jsVersion=$($jsMeta.JsVersion)&v=$vRand&lang=zh"
    $cfgJson = Get-PortalJson $cfgUrl
    if ($null -ne $cfgJson -and $null -ne $cfgJson.data) {
        $d = $cfgJson.data
        if ($d.program_index) { $rt.ProgramIndex = [string]$d.program_index }
        if ($d.page_index)    { $rt.PageIndex    = [string]$d.page_index }
        if ($null -ne $d.login_method -and "$($d.login_method)" -match '^\d+$') { $rt.LoginMethod = [int]$d.login_method }
        if ($null -ne $d.no_filter_accandpwd -and "$($d.no_filter_accandpwd)" -match '^\d+$') { $rt.NoFilterBase64 = [int]$d.no_filter_accandpwd }
        if ($null -ne $d.account_prefix -and "$($d.account_prefix)" -match '^\d+$') { $rt.AccountPrefix = [int]$d.account_prefix }
        if ($null -ne $d.enable_r3 -and "$($d.enable_r3)" -match '^\d+$') { $rt.EnableR3 = [int]$d.enable_r3 }
        if ($d.rcn) { $rt.Rcn = [string]$d.rcn }
    }
    return $rt
}

function Invoke-PortalApiRequest([object]$RuntimeCfg, [string]$EndpointName, [System.Collections.IDictionary]$DataParams, [string]$ClientIp) {
    $port = $RuntimeCfg.EpHttpPort
    $activeBase = if ($RuntimeCfg.PortalBase) { $RuntimeCfg.PortalBase } else { $script:DynamicBase }
    $ordered = [ordered]@{ callback = 'dr1003' }
    foreach ($kv in $DataParams.GetEnumerator()) {
        $ordered[[string]$kv.Key] = [string]$kv.Value
    }
    $ordered['program_index'] = [string]$RuntimeCfg.ProgramIndex
    $ordered['page_index']    = [string]$RuntimeCfg.PageIndex
    $ordered['jsVersion']     = [string]$RuntimeCfg.JsVersion

    $queryParts = New-Object System.Collections.Generic.List[string]
    if ($RuntimeCfg.PageDataEncrypt -eq '1') {
        $keySource = if ($RuntimeCfg.EncryptionType -eq '1') { $RuntimeCfg.SecretKey } else { $ClientIp }
        $xorKey = Get-DrcomXorKey $keySource
        foreach ($kv in $ordered.GetEnumerator()) {
            $encVal = Protect-DrcomValue ([string]$kv.Value) $xorKey
            $queryParts.Add(([Uri]::EscapeDataString([string]$kv.Key) + '=' + [Uri]::EscapeDataString($encVal)))
        }
        $queryParts.Add('encrypt=1')
    } else {
        foreach ($kv in $ordered.GetEnumerator()) {
            $queryParts.Add(([Uri]::EscapeDataString([string]$kv.Key) + '=' + [Uri]::EscapeDataString([string]$kv.Value)))
        }
    }
    $queryParts.Add('v=' + (Get-Random -Minimum 500 -Maximum 10499))
    $queryParts.Add('lang=zh')

    $fullUrl = "${activeBase}:${port}/eportal/portal/${EndpointName}?" + ($queryParts -join '&')
    try {
        return Get-PortalJson $fullUrl
    } finally {
        $ordered.Clear()
        $queryParts.Clear()
        $fullUrl = $null
    }
}

function Submit-CampusPortalLogin([string]$AccountName, [string]$PlainPassword, [string]$ClientIp, [bool]$ForceMetaRefresh = $false) {
    $hintAcIp = $script:LastRedirectHints.AcIp
    $rt = Get-PortalRuntimeConfig -ClientIp $ClientIp -AcIp $hintAcIp -ForceRefresh $ForceMetaRefresh

    $prefix = if ($rt.AccountPrefix -eq 1) { ',0,' } else { '' }
    $wireAccount = $prefix + $AccountName
    $encodedAcc = if ($rt.NoFilterBase64 -eq 1) { ConvertTo-Utf8Base64 $wireAccount } else { $wireAccount }
    $encodedPwd = if ($rt.NoFilterBase64 -eq 1) { ConvertTo-Utf8Base64 $PlainPassword } else { $PlainPassword }

    # Prioritize live captive-portal redirected wlanacip, then AHU wired BRAS 172.16.253.1, then empty / 11.11.11.11
    $acCandidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($hintAcIp)) { $acCandidates.Add($hintAcIp) }
    if (-not $acCandidates.Contains($DefaultAcIp)) { $acCandidates.Add($DefaultAcIp) }
    if (-not $acCandidates.Contains('')) { $acCandidates.Add('') }
    if (-not $acCandidates.Contains('11.11.11.11')) { $acCandidates.Add('11.11.11.11') }

    $ethMac = Get-CampusEthernetMac -TargetIp $ClientIp
    $macVal = if (-not [string]::IsNullOrWhiteSpace($script:LastRedirectHints.UserMac)) {
        $script:LastRedirectHints.UserMac
    } elseif (-not [string]::IsNullOrWhiteSpace($ethMac)) {
        $ethMac
    } else {
        '000000000000'
    }
    $vlanVal = if (-not [string]::IsNullOrWhiteSpace($script:LastRedirectHints.Vlan)) { $script:LastRedirectHints.Vlan } else { '0' }

    $lastReply = $null
    $usedAc = ''
    try {
        foreach ($acIp in $acCandidates) {
            $usedAc = $acIp
            $loginData = [ordered]@{
                login_method    = [string]$rt.LoginMethod
                is_base64encode = [string]$rt.NoFilterBase64
                user_account    = $encodedAcc
                user_password   = $encodedPwd
                wlan_user_ip    = $ClientIp
                wlan_user_ipv6  = ''
                wlan_user_mac   = $macVal
                wlan_vlan_id    = $vlanVal
                wlan_ac_ip      = $acIp
                wlan_ac_name    = $script:LastRedirectHints.AcName
                authex_enable   = ''
                uuid            = ''
                terminal_type   = '1'
                lang            = 'zh-cn'
                user_agent      = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
                enable_r3       = [string]$rt.EnableR3
                mac_type        = '0'
                rcn             = [string]$rt.Rcn
                operate         = 'portal_login'
                business_type   = '1'
            }
            try {
                $lastReply = Invoke-PortalApiRequest -RuntimeCfg $rt -EndpointName 'login' -DataParams $loginData -ClientIp $ClientIp
            } finally {
                $loginData.Clear()
            }
            if ($null -eq $lastReply) { continue }
            if ("$($lastReply.result)" -eq '1' -or "$($lastReply.result)" -eq 'ok') { break }
            $rc = [string]$lastReply.ret_code
            if ($rc -eq '2') { break }
            $msgText = [string]$lastReply.msg
            if ($rc -eq '1' -and $msgText -match '密码|账号|用户|不存在|欠费|停机|锁定|上限|时段') { break }
        }
        return [pscustomobject]@{
            Reply      = $lastReply
            Port       = $rt.EpHttpPort
            PortalHost = $rt.PortalHost
            AcIp       = $usedAc
        }
    } finally {
        $wireAccount = $null; $encodedAcc = $null; $encodedPwd = $null; $PlainPassword = $null
    }
}

function Invoke-CaptiveRedirectCapture([int]$MaxTimeSec = 3) {
    # Probe direct IPv4 HTTP without DNS dependency so BRAS returns real-time portal URL & wlanacip even when offline DNS is blocked
    foreach ($probeUrl in @('http://119.29.29.29/', 'http://223.5.5.5/', 'http://www.msftconnecttest.com/connecttest.txt')) {
        $cts = New-Object Threading.CancellationTokenSource([TimeSpan]::FromSeconds($MaxTimeSec))
        $resp = $null
        try {
            $resp = $client.GetAsync($probeUrl, $cts.Token).GetAwaiter().GetResult()
            if ($null -ne $resp.Headers.Location) {
                $loc = $resp.Headers.Location.ToString()
                Update-RedirectHintsFromText $loc
                if ($loc -match 'wlanacip=|a\d+\.htm|eportal') { break }
            }
            $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            if (-not [string]::IsNullOrWhiteSpace($body)) {
                Update-RedirectHintsFromText $body
                if ($body -match 'wlanacip=|a\d+\.htm|eportal') { break }
            }
        } catch {} finally {
            if ($null -ne $resp) { $resp.Dispose() }
            $cts.Dispose()
        }
    }
}

function Test-InternetWithLatency([int]$MaxTimeSec = 4) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    # Tier 1: Zero-process-spawn in-memory IPv4 HTTP probe (ideal for 5s interval)
    try {
        $ipv4List = @([Net.Dns]::GetHostAddresses('www.msftconnecttest.com') | Where-Object { $_.AddressFamily -eq 'InterNetwork' })
        if ($ipv4List.Count -gt 0) {
            $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, "http://$($ipv4List[0].IPAddressToString)/connecttest.txt")
            $req.Headers.Host = 'www.msftconnecttest.com'
            $cts = New-Object Threading.CancellationTokenSource([TimeSpan]::FromSeconds($MaxTimeSec))
            $resp = $null
            try {
                $resp = $client.SendAsync($req, $cts.Token).GetAwaiter().GetResult()
                $code = [int]$resp.StatusCode
                if ($code -ge 300 -and $code -lt 400 -and $null -ne $resp.Headers.Location) {
                    Update-RedirectHintsFromText $resp.Headers.Location.ToString()
                } elseif ($code -eq 200) {
                    $txt = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                    if (([string]$txt).Trim() -eq 'Microsoft Connect Test') {
                        return [pscustomobject]@{ Online = $true; LatencyMs = [int]$sw.ElapsedMilliseconds }
                    }
                    Update-RedirectHintsFromText $txt
                }
            } finally {
                if ($null -ne $resp) { $resp.Dispose() }
                $req.Dispose()
                $cts.Dispose()
            }
        }
    } catch {}

    # Tier 2: curl.exe -4 dual fallback before declaring offline
    foreach ($probe in @(
        @('http://www.msftconnecttest.com/connecttest.txt', 'Microsoft Connect Test'),
        @('http://connectivitycheck.gstatic.com/generate_204', '204')
    )) {
        $sw.Restart()
        if ($probe[1] -eq '204') {
            $body = & curl.exe -4 --noproxy '*' --silent --max-time $MaxTimeSec --output NUL --write-out '%{http_code}' $probe[0] 2>$null
        } else {
            $body = & curl.exe -4 --noproxy '*' --silent --fail --max-time $MaxTimeSec $probe[0] 2>$null
        }
        if ($LASTEXITCODE -eq 0 -and ([string]$body).Trim() -eq $probe[1]) {
            return [pscustomobject]@{ Online = $true; LatencyMs = [int]$sw.ElapsedMilliseconds }
        }
    }
    return [pscustomobject]@{ Online = $false; LatencyMs = -1 }
}

function Get-CampusEthernetIps {
    return @([Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
        Where-Object { $_.OperationalStatus -eq 'Up' -and $_.NetworkInterfaceType -eq 'Ethernet' } |
        ForEach-Object { $_.GetIPProperties().UnicastAddresses } |
        ForEach-Object { $_.Address.ToString() } |
        Where-Object { $_ -match '^(?:172\.(?:1[6-9]|2\d|3[01])|10\.\d{1,3})\.\d{1,3}\.\d{1,3}$' })
}

function Get-Status([int]$MaxTimeSec = 4) {
    $probe = Test-InternetWithLatency -MaxTimeSec $MaxTimeSec
    if ($probe.Online) {
        return [pscustomobject]@{ result = 1; v46ip = ''; latencyMs = $probe.LatencyMs }
    }
    # Capture live BRAS captive-portal redirect (portal host, wlanuserip, wlanacip=172.16.253.1) even if DNS is blocked
    Invoke-CaptiveRedirectCapture -MaxTimeSec 2

    $observedIp = ''
    try {
        $s = Get-PortalJson "$($script:DynamicBase)/drcom/chkstatus?callback=campus"
        if ($null -ne $s.ss4 -and "$($s.ss4)" -notmatch '^0+$' -and "$($s.ss4)".Length -eq 12) {
            $script:LastRedirectHints.UserMac = ([string]$s.ss4).ToLowerInvariant()
        }
        if ($null -ne $s.vid -and "$($s.vid)" -match '^\d+$') {
            $script:LastRedirectHints.Vlan = [string]$s.vid
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$s.v46ip)) {
            $observedIp = [string]$s.v46ip
        }
    } catch {}

    if ([string]::IsNullOrWhiteSpace($observedIp) -and (-not [string]::IsNullOrWhiteSpace($script:LastRedirectHints.UserIp))) {
        $observedIp = $script:LastRedirectHints.UserIp
    }
    if ([string]::IsNullOrWhiteSpace($observedIp)) {
        $ethIps = @(Get-CampusEthernetIps)
        if ($ethIps.Count -gt 0) {
            # Verify portal port is reachable before returning local Ethernet IP
            $jsMeta = Get-PortalJsMetadata -ForceRefresh $false
            $tcp = New-Object Net.Sockets.TcpClient
            try {
                $ar = $tcp.BeginConnect($jsMeta.PortalHost, $jsMeta.EpHttpPort, $null, $null)
                if ($ar.AsyncWaitHandle.WaitOne(2000, $false) -and $tcp.Connected) {
                    $observedIp = $ethIps[0]
                }
            } catch {} finally {
                $tcp.Close()
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($observedIp)) {
        throw 'Campus portal unreachable'
    }
    return [pscustomobject]@{ result = 0; v46ip = $observedIp; latencyMs = -1 }
}

function Test-NamedMutexHeld([string]$Name) {
    $m = $null
    if (-not [Threading.Mutex]::TryOpenExisting($Name, [ref]$m)) { return $false }
    $acquired = $false
    try {
        try { $acquired = $m.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $acquired = $true }
        return (-not $acquired)
    } finally {
        if ($acquired) { try { $m.ReleaseMutex() } catch {} }
        $m.Dispose()
    }
}

function Test-WorkerRunning {
    return (Test-NamedMutexHeld $MutexName)
}

function Write-Status([string]$Message) {
    if (-not (Test-Path -LiteralPath $DataDir)) {
        [void](New-Item -ItemType Directory -Path $DataDir -Force)
    }
    if ((Test-Path -LiteralPath $LogFile) -and (Get-Item -LiteralPath $LogFile).Length -gt 524288) {
        Move-Item -LiteralPath $LogFile -Destination "$LogFile.old" -Force
    }
    Add-Content -LiteralPath $LogFile -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Message" -Encoding UTF8
}

function Format-MaskAccount([string]$Account) {
    if ([string]::IsNullOrWhiteSpace($Account)) { return '***' }
    $suffix = ''
    $base = $Account
    if ($Account -match '(@[A-Za-z0-9]+)$') {
        $suffix = $Matches[1]
        $base = $Account.Substring(0, $Account.Length - $suffix.Length)
    }
    if ($base.Length -le 3) { return ($base.Substring(0, 1) + '**' + $suffix) }
    return ($base.Substring(0, 3) + '***' + $base.Substring($base.Length - 2) + $suffix)
}

function Format-DurationShort([TimeSpan]$Span) {
    if ($Span.TotalDays -ge 1) { return ('{0}天{1}小时' -f [int][Math]::Floor($Span.TotalDays), $Span.Hours) }
    if ($Span.TotalHours -ge 1) { return ('{0}小时{1}分' -f [int][Math]::Floor($Span.TotalHours), $Span.Minutes) }
    if ($Span.TotalMinutes -ge 1) { return ('{0}分{1}秒' -f [int][Math]::Floor($Span.TotalMinutes), $Span.Seconds) }
    return ('{0}秒' -f [Math]::Max(1, [int]$Span.TotalSeconds))
}

function Get-RunningWorkerVersion {
    if (-not (Test-Path -LiteralPath $WorkerVersionFile)) { return '' }
    try { return ([string](Get-Content -LiteralPath $WorkerVersionFile -Raw -Encoding Ascii)).Trim() }
    catch { return '' }
}

function Start-Worker([bool]$ForceRestart = $false) {
    $installed = Join-Path $DataDir 'campus-autologin.ps1'
    if (-not (Test-Path -LiteralPath $installed)) { $installed = $PSCommandPath }
    if (Test-WorkerRunning) {
        $needUpgrade = ((Get-RunningWorkerVersion) -ne $ScriptVersion)
        if ($ForceRestart -or $needUpgrade) {
            Set-Content -LiteralPath $StopFile -Value 'stop' -Encoding Ascii
            $cmd = "for(`$i=0;`$i -lt 35;`$i++){ Start-Sleep -Seconds 1; `$m=`$null; if(-not [Threading.Mutex]::TryOpenExisting('$MutexName',[ref]`$m)){ break }; `$acq=`$false; try{`$acq=`$m.WaitOne(0)}catch{`$acq=`$true}; if(`$acq){try{`$m.ReleaseMutex()}catch{};`$m.Dispose();break}; `$m.Dispose() }; Remove-Item -LiteralPath '$StopFile' -Force -ErrorAction SilentlyContinue; & '$installed' -Mode Run"
            Start-Process -FilePath "$PSHOME\powershell.exe" -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-Command', $cmd)
            return
        }
        if (Test-Path -LiteralPath $StopFile) { Remove-Item -LiteralPath $StopFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $DataDir) { Set-Content -LiteralPath $TriggerFile -Value '1' -Encoding Ascii }
        return
    }
    if (Test-Path -LiteralPath $StopFile) { Remove-Item -LiteralPath $StopFile -Force -ErrorAction SilentlyContinue }
    Start-Process -FilePath "$PSHOME\powershell.exe" -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode Run' -f $installed)
}

function Get-SavedAccountInfo {
    if (-not (Test-Path -LiteralPath $CredentialFile)) {
        return [pscustomobject]@{
            Configured = $false; RawAccount = ''; BaseAccount = ''; CarrierIndex = 3; CarrierText = '未配置'
        }
    }
    try {
        $savedCred = Import-Clixml -LiteralPath $CredentialFile
        $rawAccount = [string]$savedCred.UserName
        $savedCred = $null
        $idx = 3
        $carrierText = '不加后缀'
        $baseAcc = $rawAccount
        if ($rawAccount -match '@(xyw|dx|lt)$') {
            $tag = $Matches[1]
            $idx = @('xyw','dx','lt').IndexOf($tag)
            $carrierText = @('校园用户 (@xyw)','校园电信 (@dx)','校园联通 (@lt)')[$idx]
            $baseAcc = $rawAccount -replace '@(xyw|dx|lt)$',''
        }
        return [pscustomobject]@{
            Configured = $true; RawAccount = $rawAccount; BaseAccount = $baseAcc; CarrierIndex = $idx; CarrierText = $carrierText
        }
    } catch {
        return [pscustomobject]@{
            Configured = $true; RawAccount = ''; BaseAccount = '（读取失败，请重填）'; CarrierIndex = 3; CarrierText = '未知'
        }
    }
}

function Parse-LogEntry([string]$Line) {
    if ([string]::IsNullOrWhiteSpace($Line)) { return $null }
    if ($Line -notmatch '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\s+(.*)$') {
        return [pscustomobject]@{ Category = 'System'; Kind = 'info'; Text = $Line }
    }
    $ts = $Matches[1]
    $msg = $Matches[2].Trim()
    switch -Regex ($msg) {
        '^(?:\[SYS\]\s*)?Worker started(?:\s*\(interval=(\d+)s,\s*autostart=(on|off)(?:,\s*portal=([^,)]+))?(?:,\s*ver=([^)]+))?\))?\.$' {
            $extra = ''
            if ($Matches[1]) {
                $autoTxt = if ($Matches[2] -eq 'on') { '开' } else { '关' }
                $ptTxt = if ($Matches[3]) { " | 认证端：$($Matches[3])" } else { '' }
                $vrTxt = if ($Matches[4]) { " | v$($Matches[4])" } else { '' }
                $extra = "（间隔 $($Matches[1]) 秒 | 自启：$autoTxt$ptTxt$vrTxt）"
            }
            return [pscustomobject]@{ Category = 'System'; Kind = 'sys'; Text = "$ts  [后台启动] 守护进程已启动$extra" }
        }
        '^(?:\[SYS\]\s*)?Worker stopped\.$' {
            return [pscustomobject]@{ Category = 'System'; Kind = 'stop'; Text = "$ts  [后台停止] 守护进程已退出" }
        }
        '^\[SYS\]\s*Config updated \(interval=(\d+)s,\s*autostart=(on|off)\)\.$' {
            $autoTxt = if ($Matches[2] -eq 'on') { '开启' } else { '关闭' }
            return [pscustomobject]@{ Category = 'System'; Kind = 'sys'; Text = "$ts  [参数生效] 检测间隔调整为 $($Matches[1]) 秒，开机自启：$autoTxt" }
        }
        '^(?:\[SYS\]\s*)?Credentials updated; retry delay cleared\.$' {
            return [pscustomobject]@{ Category = 'System'; Kind = 'sys'; Text = "$ts  [凭据更新] 已加载新保存的账号密码，立即重测" }
        }
        '^\[SYS\]\s*Log cleared by user' {
            return [pscustomobject]@{ Category = 'System'; Kind = 'sys'; Text = "$ts  [日志归档] 已清空当前视图日志（旧记录归档至 status.log.old）" }
        }
        '^\[UPD\]\s*GitHub update available:\s*v([^\s]+)\s*\((.*)\)\.$' {
            return [pscustomobject]@{ Category = 'System'; Kind = 'upd'; Text = "$ts  [发现更新] GitHub 发布新版本 v$($Matches[1])：$($Matches[2])" }
        }
        '^\[UPD\]\s*Updated from GitHub to v([^\s]+)' {
            return [pscustomobject]@{ Category = 'System'; Kind = 'success'; Text = "$ts  [更新完成] 已从 GitHub 自动升级至 v$($Matches[1]) 并热重启后台！" }
        }
        '^(?:\[ACT\]\s*)?Manual check triggered; retry delay cleared\.$' {
            return [pscustomobject]@{ Category = 'System'; Kind = 'act'; Text = "$ts  [手动检测] 收到手动指令，立即执行连通性检查" }
        }
        '^Worker heartbeat: connectivity check completed\.$' {
            return [pscustomobject]@{ Category = 'Heartbeat'; Kind = 'hb'; Text = "$ts  [定时巡检] 后台运行正常" }
        }
        '^\[HB\]\s*Heartbeat:\s*state=(\w+),\s*latency=([^,]+),\s*reconnects=(\d+),\s*uptime=(.+)\.$' {
            $stTxt = if ($Matches[1] -eq 'online') { '在线' } else { '待恢复' }
            return [pscustomobject]@{ Category = 'Heartbeat'; Kind = 'hb'; Text = "$ts  [定时巡检] 状态：$stTxt | 延迟：$($Matches[2]) | 本次运行重连：$($Matches[3]) 次 | 已守护：$($Matches[4])" }
        }
        '^Online\.$' {
            return [pscustomobject]@{ Category = 'Network'; Kind = 'online'; Text = "$ts  [网络正常] IPv4 外网连接畅通" }
        }
        '^\[NET\]\s*Online \(ip=([^,]+),\s*latency=(\d+)ms\)\.$' {
            $ipPart = if ($Matches[1] -and $Matches[1] -ne 'non-campus') { "有线 IP：$($Matches[1]) | " } else { '' }
            return [pscustomobject]@{ Category = 'Network'; Kind = 'online'; Text = "$ts  [网络正常] IPv4 外网连接畅通（${ipPart}探测耗时 $($Matches[2])ms）" }
        }
        '^\[NET\]\s*Offline detected; portal_ip=([^\s.]+)\.$' {
            return [pscustomobject]@{ Category = 'Reconnect'; Kind = 'warn'; Text = "$ts  [断网检测] 检测到外网断开（待认证 IP：$($Matches[1])），准备自动登录" }
        }
        '^\[SYS\]\s*Script updated on disk; hot-reloading worker\.$' {
            return [pscustomobject]@{ Category = 'System'; Kind = 'upd'; Text = "$ts  [热重载] 检测到脚本文件已更新，后台守护自动热切换至新版本" }
        }
        '^\[AUTH\]\s*Submitting login \(account=([^,]+),\s*ip=([^,)]+)(?:,\s*port=(\d+))?(?:,\s*ac=([^)]*))?\)\.$' {
            $pTxt = if ($Matches[3]) { " | 端口：$($Matches[3])" } else { '' }
            $acTxt = if ($Matches[4]) { " | AC：$($Matches[4])" } else { '' }
            return [pscustomobject]@{ Category = 'Reconnect'; Kind = 'auth'; Text = "$ts  [发起重连] 正在提交认证（账号：$($Matches[1]) | IP：$($Matches[2])$pTxt$acTxt）" }
        }
        '^Login verified: online(?:\s*\(ip=([^,]+),\s*port=(\d+),\s*elapsed=([^)]+)\)|\s*\(ip=([^,]+),\s*elapsed=([^)]+)\))?\.$' {
            $detail = ''
            if ($Matches[1] -and $Matches[3]) {
                $detail = "（IP：$($Matches[1]) | 端口：$($Matches[2]) | 耗时 $($Matches[3])）"
            } elseif ($Matches[4] -and $Matches[5]) {
                $detail = "（IP：$($Matches[4]) | 耗时 $($Matches[5])）"
            }
            return [pscustomobject]@{ Category = 'Reconnect'; Kind = 'success'; Text = "$ts  [重连成功] 自动登录成功，外网已恢复！$detail" }
        }
        '^(?:\[ERR\]\s*)?Authentication rejected:' {
            return [pscustomobject]@{ Category = 'Error'; Kind = 'error'; Text = "$ts  [认证被拒] 登录失败(code=1)！请点「账号设置」核对账号、密码与运营商后缀" }
        }
        '^(?:\[WARN\]\s*)?IPv4 connectivity not verified; portal code=([^;]+); retry in (\d+) seconds(?:\s*\(([^)]+)\))?' {
            $code = $Matches[1]; $sec = $Matches[2]; $paren = $Matches[3]
            $hint = if ($code -eq '1') { '（账号/密码/后缀错误）' } elseif ($code -eq '2') { '（认证端显示该 IP 已在线，外网暂未通）' } else { '' }
            $nextTxt = if ($paren -and $paren -match 'next=([0-9:]+)') { "（下次重试 $($Matches[1])）" } else { '' }
            return [pscustomobject]@{ Category = 'Error'; Kind = 'warn'; Text = "$ts  [重连重试] 登录后外网暂未恢复 code=$code$hint，$sec 秒后重试$nextTxt" }
        }
        '^(?:\[NET\]\s*)?Portal/network unavailable; waiting(?:\s*\(([^)]+)\))?\.$' {
            $reason = if ($Matches[1]) { "：$($Matches[1])" } else { '：未插好有线网线或非 172.19.* 网段' }
            return [pscustomobject]@{ Category = 'Network'; Kind = 'muted'; Text = "$ts  [等待网络] 校园有线网未就绪$reason" }
        }
        default {
            return [pscustomobject]@{ Category = 'System'; Kind = 'info'; Text = "$ts  $msg" }
        }
    }
}

function Get-LogStatistics {
    $reconnectCount = 0
    $lastReconnect = '暂无'
    $errorCount = 0
    foreach ($f in @("$LogFile.old", $LogFile)) {
        if (Test-Path -LiteralPath $f) {
            foreach ($line in (Get-Content -LiteralPath $f -Encoding UTF8 -ErrorAction SilentlyContinue)) {
                if ($line -match '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\s+Login verified: online') {
                    $reconnectCount++
                    $lastReconnect = $Matches[1]
                } elseif ($line -match 'Authentication rejected:|portal code=1;') {
                    $errorCount++
                }
            }
        }
    }
    return [pscustomobject]@{
        ReconnectCount = $reconnectCount
        LastReconnect  = $lastReconnect
        ErrorCount     = $errorCount
    }
}

function Install-LauncherFiles([bool]$CreateDesktopShortcut) {
    $launchers = @{
        'setup-campus-login.cmd'     = "@echo off`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File `"%~dp0campus-autologin.ps1`" -Mode Setup`r`n"
        'check-campus-status.cmd'    = "@echo off`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File `"%~dp0campus-autologin.ps1`" -Mode StatusGui`r`n"
        'uninstall-campus-login.cmd' = "@echo off`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File `"%~dp0campus-autologin.ps1`" -Mode UninstallGui`r`n"
    }
    foreach ($entry in $launchers.GetEnumerator()) {
        Set-Content -LiteralPath (Join-Path $DataDir $entry.Key) -Value $entry.Value -Encoding Ascii
    }
    if (Test-Path -LiteralPath $LegacyShortcut) {
        Remove-Item -LiteralPath $LegacyShortcut -Force -ErrorAction SilentlyContinue
    }
    if ($CreateDesktopShortcut) {
        try {
            $wsh = New-Object -ComObject WScript.Shell
            $lnk = $wsh.CreateShortcut($DesktopShortcut)
            $lnk.TargetPath = "$PSHOME\powershell.exe"
            $lnk.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $DataDir 'campus-autologin.ps1') + '" -Mode StatusGui'
            $lnk.WorkingDirectory = $DataDir
            $lnk.WindowStyle = 7
            $lnk.Description = '查看校园网状态与重连日志'
            $lnk.IconLocation = "$env:SystemRoot\System32\shell32.dll,13"
            $lnk.Save()
        } catch {}
    }
}

function Invoke-DisableAutoLogin {
    if (Test-Path -LiteralPath $DataDir) { Set-Content -LiteralPath $StopFile -Value 'stop' -Encoding Ascii }
    foreach ($path in @($TriggerFile, $WorkerVersionFile, $StartupFile, $CredentialFile, $DesktopShortcut, $LegacyShortcut)) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    }
    for ($i = 0; $i -lt 12; $i++) {
        if (-not (Test-WorkerRunning)) { break }
        Start-Sleep -Milliseconds 200
    }
}

if ($Mode -eq 'Status') {
    $workerAlive = Test-WorkerRunning
    $accInfo = Get-SavedAccountInfo
    $cfg = Get-AppConfig
    $stats = Get-LogStatistics
    $jsMeta = Get-PortalJsMetadata -ForceRefresh $false
    "Version: v$ScriptVersion ($ScriptUpdateDate)"
    try {
        $s = Get-Status -MaxTimeSec 4
        if ($s.result -eq 1) { "Portal: online (IPv4 外网正常, $($s.latencyMs)ms, 认证端口 $($jsMeta.EpHttpPort))" }
        elseif ($s.result -eq 0) { "Portal: offline (校园网待认证, IP=$($s.v46ip), 认证端口 $($jsMeta.EpHttpPort))" }
        else { 'Portal: unknown' }
    } catch { 'Portal: unreachable or invalid response (未检测到校园网或认证服务不可达)' }
    "Worker running: $workerAlive (Interval: $($cfg.CheckIntervalSec)s, AutoUpdateCheck: $($cfg.AutoCheckUpdate))"
    "Credentials configured: $($accInfo.Configured)"
    "Windows logon startup: $($cfg.StartupInstalled)"
    "Verified auto-reconnects: $($stats.ReconnectCount) (Last: $($stats.LastReconnect), Auth errors: $($stats.ErrorCount))"
    if (Test-Path -LiteralPath $LogFile) {
        '--- Recent Logs ---'
        Get-Content -LiteralPath $LogFile -Tail 12 -Encoding UTF8 | ForEach-Object {
            $parsed = Parse-LogEntry $_
            if ($parsed) { $parsed.Text }
        }
    }
    exit
}

if ($Mode -eq 'Uninstall') {
    Invoke-DisableAutoLogin
    'Auto login disabled; startup entry and saved credential removed.'
    exit
}

if ($Mode -eq 'Run') {
    $mutex = New-Object Threading.Mutex($false, $MutexName)
    $hasHandle = $false
    try {
        try { $hasHandle = $mutex.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $hasHandle = $true }
        if (-not $hasHandle) { exit }
        if (-not (Test-Path -LiteralPath $CredentialFile)) { exit }

        Set-Content -LiteralPath $WorkerVersionFile -Value $ScriptVersion -Encoding Ascii
        $selfScriptPath = if ($PSCommandPath -and (Test-Path -LiteralPath $PSCommandPath)) { $PSCommandPath } else { Join-Path $DataDir 'campus-autologin.ps1' }
        $selfScriptWriteUtc = (Get-Item -LiteralPath $selfScriptPath).LastWriteTimeUtc
        $reloadSuccessor = $false

        $cfg = Get-AppConfig
        $intervalSec = $cfg.CheckIntervalSec
        $autoTag = if ($cfg.StartupInstalled) { 'on' } else { 'off' }
        $initMeta = Get-PortalJsMetadata -ForceRefresh $true
        Write-Status "[SYS] Worker started (interval=${intervalSec}s, autostart=$autoTag, portal=$($initMeta.PortalHost):$($initMeta.EpHttpPort), ver=$ScriptVersion)."

        $startedAt = [DateTime]::Now
        $sessionReconnects = 0
        $failures = 0
        $nextAttempt = [DateTime]::MinValue
        $lastState = ''
        $heartbeat = [DateTime]::Now.AddMinutes(10)
        # First silent GitHub update check 2 minutes after start, then every 12 hours while online
        $nextUpdateCheck = [DateTime]::Now.AddMinutes(2)
        $credentialVersion = (Get-Item -LiteralPath $CredentialFile).LastWriteTimeUtc
        $configVersion = if (Test-Path -LiteralPath $ConfigFile) { (Get-Item -LiteralPath $ConfigFile).LastWriteTimeUtc } else { [DateTime]::MinValue }

        while (-not (Test-Path -LiteralPath $StopFile)) {
            try {
                if (-not (Test-Path -LiteralPath $CredentialFile)) { break }

                # Automatic self-hot-reload whenever campus-autologin.ps1 is updated on disk (prevents stale in-memory daemon!)
                if (Test-Path -LiteralPath $selfScriptPath) {
                    $curScriptUtc = (Get-Item -LiteralPath $selfScriptPath).LastWriteTimeUtc
                    if ($curScriptUtc -ne $selfScriptWriteUtc) {
                        Write-Status '[SYS] Script updated on disk; hot-reloading worker.'
                        $reloadSuccessor = $true
                        break
                    }
                }

                if (Test-Path -LiteralPath $ConfigFile) {
                    $curCfgVer = (Get-Item -LiteralPath $ConfigFile).LastWriteTimeUtc
                    if ($curCfgVer -ne $configVersion) {
                        $configVersion = $curCfgVer
                        $cfg = Get-AppConfig
                        $intervalSec = $cfg.CheckIntervalSec
                        $autoTag = if ($cfg.StartupInstalled) { 'on' } else { 'off' }
                        Write-Status "[SYS] Config updated (interval=${intervalSec}s, autostart=$autoTag)."
                    }
                }

                if (Test-Path -LiteralPath $TriggerFile) {
                    Remove-Item -LiteralPath $TriggerFile -Force -ErrorAction SilentlyContinue
                    $failures = 0; $nextAttempt = [DateTime]::MinValue
                    Write-Status '[ACT] Manual check triggered; retry delay cleared.'
                }

                $currentVersion = (Get-Item -LiteralPath $CredentialFile).LastWriteTimeUtc
                if ($currentVersion -ne $credentialVersion) {
                    $credentialVersion = $currentVersion
                    $failures = 0; $nextAttempt = [DateTime]::MinValue
                    Write-Status '[SYS] Credentials updated; retry delay cleared.'
                }

                $status = Get-Status -MaxTimeSec 4
                if ([DateTime]::Now -ge $heartbeat) {
                    $latStr = if ($status.result -eq 1) { "$($status.latencyMs)ms" } else { 'offline' }
                    $upStr = Format-DurationShort ([DateTime]::Now - $startedAt)
                    $stName = if ($status.result -eq 1) { 'online' } else { 'offline' }
                    Write-Status "[HB] Heartbeat: state=$stName, latency=$latStr, reconnects=$sessionReconnects, uptime=$upStr."
                    $heartbeat = [DateTime]::Now.AddMinutes(10)
                }

                if ($status.result -eq 1) {
                    if ($lastState -ne 'online') {
                        $ethIps = @(Get-CampusEthernetIps)
                        $ipTag = if ($ethIps.Count -gt 0) { $ethIps[0] } else { 'non-campus' }
                        Write-Status "[NET] Online (ip=$ipTag, latency=$($status.latencyMs)ms)."
                    }
                    $lastState = 'online'; $failures = 0; $nextAttempt = [DateTime]::MinValue

                    # Low-frequency background GitHub update check (never blocks reconnect loop!)
                    if ($cfg.AutoCheckUpdate -and ([DateTime]::Now -ge $nextUpdateCheck)) {
                        $nextUpdateCheck = [DateTime]::Now.AddHours(12)
                        try {
                            $upd = Get-GitHubUpdateInfo
                            $latestCfg = Get-AppConfig
                            if ($upd.HasUpdate -and ($upd.RemoteHash -ne $latestCfg.SkippedUpdateHash) -and (-not (Test-NamedMutexHeld $UpdatePromptMutexName))) {
                                Write-Status "[UPD] GitHub update available: v$($upd.RemoteVersion) ($($upd.RemoteNotes))."
                                Save-AppConfig -IntervalSec $latestCfg.CheckIntervalSec -AutoStart $latestCfg.AutoStart -AutoCheckUpdate $latestCfg.AutoCheckUpdate -SkippedUpdateHash $upd.RemoteHash
                                $configVersion = (Get-Item -LiteralPath $ConfigFile).LastWriteTimeUtc
                                $installedPath = Join-Path $DataDir 'campus-autologin.ps1'
                                if (-not (Test-Path -LiteralPath $installedPath)) { $installedPath = $PSCommandPath }
                                Start-Process -FilePath "$PSHOME\powershell.exe" -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode UpdatePrompt' -f $installedPath)
                            }
                        } catch {}
                    }
                } elseif ($status.result -eq 0 -and [DateTime]::Now -ge $nextAttempt) {
                    $ip = [string]$status.v46ip
                    $ethernet = @([Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Where-Object {
                        $_.OperationalStatus -eq 'Up' -and $_.NetworkInterfaceType -eq 'Ethernet' -and
                        @($_.GetIPProperties().UnicastAddresses | Where-Object { $_.Address.ToString() -eq $ip }).Count -gt 0
                    })
                    if ($ip -notmatch '^(?:172\.(?:1[6-9]|2\d|3[01])|10\.\d{1,3})\.\d{1,3}\.\d{1,3}$' -or $ethernet.Count -eq 0) {
                        throw 'Not on configured wired campus network'
                    }
                    if ($lastState -ne 'reconnecting') {
                        Write-Status "[NET] Offline detected; portal_ip=$ip."
                    }
                    $lastState = 'reconnecting'
                    $loginWatch = [Diagnostics.Stopwatch]::StartNew()
                    $credential = Import-Clixml -LiteralPath $CredentialFile
                    $accPlain = [string]$credential.UserName
                    $pwdPlain = $credential.GetNetworkCredential().Password
                    $credential = $null
                    $maskedAcc = Format-MaskAccount $accPlain

                    $curMeta = Get-PortalJsMetadata -ForceRefresh ($failures -gt 0)
                    $effHintAc = if (-not [string]::IsNullOrWhiteSpace($script:LastRedirectHints.AcIp)) { $script:LastRedirectHints.AcIp } else { $DefaultAcIp }
                    Write-Status "[AUTH] Submitting login (account=$maskedAcc, ip=$ip, port=$($curMeta.EpHttpPort), ac=$effHintAc)."

                    $submitResult = $null
                    try {
                        $submitResult = Submit-CampusPortalLogin -AccountName $accPlain -PlainPassword $pwdPlain -ClientIp $ip -ForceMetaRefresh ($failures -gt 0)
                    } finally {
                        $accPlain = $null; $pwdPlain = $null
                    }

                    $reply = $submitResult.Reply
                    $usedPort = $submitResult.Port
                    Start-Sleep -Seconds 2
                    $verified = Get-Status -MaxTimeSec 4
                    $elapsedSec = ('{0:N1}s' -f $loginWatch.Elapsed.TotalSeconds)
                    if ($verified.result -eq 1) {
                        $sessionReconnects++
                        Write-Status "Login verified: online (ip=$ip, port=$usedPort, elapsed=$elapsedSec)."
                        $failures = 0; $lastState = 'online'
                    } else {
                        $failures++
                        $delay = [Math]::Min(1800, 30 * [Math]::Pow(2, [Math]::Min($failures - 1, 6)))
                        $nextAttempt = [DateTime]::Now.AddSeconds($delay)
                        $nextClock = $nextAttempt.ToString('HH:mm:ss')
                        $code = 'unknown'
                        if ($null -ne $reply -and [string]$reply.ret_code -match '^\d{1,4}$') { $code = [string]$reply.ret_code }
                        elseif ($null -ne $reply -and "$($reply.result)" -eq '1') { $code = 'ok_pending_net' }
                        if ($code -eq '1') { Write-Status '[ERR] Authentication rejected: check saved account, password and carrier in Setup.' }
                        Write-Status "[WARN] IPv4 connectivity not verified; portal code=$code; retry in $delay seconds (next=$nextClock)."
                        $lastState = 'offline'
                    }
                }
            } catch {
                if ($lastState -ne 'unavailable') {
                    $ethNow = @(Get-CampusEthernetIps)
                    $why = if ($ethNow.Count -eq 0) { '未检测到有线校园网卡连接' } else { '认证服务暂不可达' }
                    Write-Status "[NET] Portal/network unavailable; waiting ($why)."
                }
                $lastState = 'unavailable'
                $nextAttempt = [DateTime]::Now.AddSeconds([Math]::Max(15, $intervalSec))
            }

            for ($s = 0; $s -lt $intervalSec; $s++) {
                if ((Test-Path -LiteralPath $StopFile) -or (Test-Path -LiteralPath $TriggerFile)) { break }
                Start-Sleep -Seconds 1
            }
        }
        if (-not $reloadSuccessor) {
            Write-Status '[SYS] Worker stopped.'
        }
    } finally {
        if ($hasHandle) {
            if (Test-Path -LiteralPath $WorkerVersionFile) { Remove-Item -LiteralPath $WorkerVersionFile -Force -ErrorAction SilentlyContinue }
            try { $mutex.ReleaseMutex() } catch {}
        }
        $mutex.Dispose()
        $client.Dispose()
        if ($reloadSuccessor -and (-not (Test-Path -LiteralPath $StopFile))) {
            Start-Process -FilePath "$PSHOME\powershell.exe" -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode Run' -f $selfScriptPath)
        }
    }
    exit
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()

function Invoke-InteractiveUpdateFlow([object]$PreloadedInfo = $null, [bool]$SilentIfUpToDate = $false) {
    $updInfo = $PreloadedInfo
    if ($null -eq $updInfo) {
        try {
            $updInfo = Get-GitHubUpdateInfo
        } catch {
            if (-not $SilentIfUpToDate) {
                [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, '检查更新失败', [Windows.Forms.MessageBoxButtons]::OK, [Windows.Forms.MessageBoxIcon]::Warning)
            }
            return $false
        }
    }
    if (-not $updInfo.HasUpdate) {
        if (-not $SilentIfUpToDate) {
            [void][Windows.Forms.MessageBox]::Show(
                "当前已是最新版本（v$ScriptVersion）。`r`n更新源：$($updInfo.Source) ($GitHubRepoOwner/$GitHubRepoName)",
                '检查更新',
                [Windows.Forms.MessageBoxButtons]::OK,
                [Windows.Forms.MessageBoxIcon]::Information
            )
        }
        return $false
    }

    $titleLabel = if ($updInfo.UpdateKind -eq 'Hotfix') { "v$($updInfo.RemoteVersion) 最新热修复提交" } else { "v$($updInfo.RemoteVersion)" }
    $datePart = if ($updInfo.RemoteDate) { "（$($updInfo.RemoteDate)）" } else { '' }
    $promptMsg = "发现 GitHub 新版本：$titleLabel$datePart`r`n当前本机版本：v$($updInfo.LocalVersion)`r`n`r`n更新内容：`r`n$($updInfo.RemoteNotes)`r`n`r`n是否立即一键下载并自动热更新？（无需重输密码，不影响当前联网）"
    $choice = [Windows.Forms.MessageBox]::Show(
        $promptMsg,
        '发现新版本 — 校园网自动重连',
        [Windows.Forms.MessageBoxButtons]::YesNo,
        [Windows.Forms.MessageBoxIcon]::Information
    )
    if ($choice -ne [Windows.Forms.DialogResult]::Yes) {
        $curCfg = Get-AppConfig
        Save-AppConfig -IntervalSec $curCfg.CheckIntervalSec -AutoStart $curCfg.AutoStart -AutoCheckUpdate $curCfg.AutoCheckUpdate -SkippedUpdateHash $updInfo.RemoteHash
        return $false
    }

    try {
        Install-GitHubScriptUpdate -UpdateInfo $updInfo
        [void][Windows.Forms.MessageBox]::Show(
            "已成功更新至 $titleLabel！`r`n后台守护进程正在自动热切换至新版本，原有账号密码与设置均已保留。",
            '更新完成',
            [Windows.Forms.MessageBoxButtons]::OK,
            [Windows.Forms.MessageBoxIcon]::Information
        )
        return $true
    } catch {
        [void][Windows.Forms.MessageBox]::Show(
            "自动更新未完成：$($_.Exception.Message)`r`n本机原有版本未受影响。",
            '更新失败',
            [Windows.Forms.MessageBoxButtons]::OK,
            [Windows.Forms.MessageBoxIcon]::Error
        )
        return $false
    }
}

if ($Mode -eq 'UpdatePrompt') {
    $pm = New-Object Threading.Mutex($false, $UpdatePromptMutexName)
    $gotPm = $false
    try {
        try { $gotPm = $pm.WaitOne(0) } catch [Threading.AbandonedMutexException] { $gotPm = $true }
        if (-not $gotPm) { exit }
        $info = $null
        try { $info = Get-GitHubUpdateInfo } catch { exit }
        if (-not $info.HasUpdate) { exit }

        # Show non-intrusive system tray notification balloon first
        $tray = New-Object Windows.Forms.NotifyIcon
        try {
            $tray.Icon = [Drawing.SystemIcons]::Information
            $tray.BalloonTipTitle = "校园网自动重连发现新版本 v$($info.RemoteVersion)"
            $tray.BalloonTipText = "$($info.RemoteNotes)`r`n可在弹窗中点击「是」一键自动热更新。"
            $tray.Visible = $true
            $tray.ShowBalloonTip(6000)
            [void](Invoke-InteractiveUpdateFlow -PreloadedInfo $info -SilentIfUpToDate $true)
        } finally {
            $tray.Visible = $false
            $tray.Dispose()
        }
    } finally {
        if ($gotPm) { try { $pm.ReleaseMutex() } catch {} }
        $pm.Dispose()
    }
    exit
}

if ($Mode -eq 'UninstallGui') {
    $ans = [Windows.Forms.MessageBox]::Show(
        "确定停用校园网自动重连吗？`r`n`r`n将执行：`r`n1. 停止后台守护进程`r`n2. 取消开机自动启动`r`n3. 清除本机保存的账号密码（保留历史日志）",
        '确认停用',
        [Windows.Forms.MessageBoxButtons]::YesNo,
        [Windows.Forms.MessageBoxIcon]::Question
    )
    if ($ans -eq [Windows.Forms.DialogResult]::Yes) {
        Invoke-DisableAutoLogin
        [void][Windows.Forms.MessageBox]::Show(
            "已停用自动重连，开机自启与保存的密码已清除。`r`n`r`n如需重新启用，双击 setup-campus-login.cmd 即可。`r`n如需连同日志彻底删除，可删除目录：`r`n$DataDir",
            '已停用',
            [Windows.Forms.MessageBoxButtons]::OK,
            [Windows.Forms.MessageBoxIcon]::Information
        )
    }
    exit
}

function Show-StatusWindow {
    $sForm = New-Object Windows.Forms.Form
    $sForm.Text = "校园网状态与日志 v$ScriptVersion"
    $sForm.ClientSize = New-Object Drawing.Size(710, 520)
    $sForm.MinimumSize = New-Object Drawing.Size(680, 480)
    $sForm.StartPosition = 'CenterScreen'
    $sForm.Font = New-Object Drawing.Font('Microsoft YaHei UI', 9)

    $grp = New-Object Windows.Forms.GroupBox
    $grp.Text = '运行状态'
    $grp.Location = New-Object Drawing.Point(14, 10)
    $grp.Size = New-Object Drawing.Size(682, 146)
    $grp.Anchor = 'Top,Left,Right'
    $sForm.Controls.Add($grp)

    function New-StatusRow([int]$y) {
        $lbl = New-Object Windows.Forms.Label
        $lbl.Location = New-Object Drawing.Point(16, $y)
        $lbl.Size = New-Object Drawing.Size(650, 22)
        $lbl.Anchor = 'Top,Left,Right'
        $grp.Controls.Add($lbl)
        return $lbl
    }

    $lblNet     = New-StatusRow 24
    $lblCampus  = New-StatusRow 48
    $lblWorker  = New-StatusRow 72
    $lblConfig  = New-StatusRow 96
    $lblStats   = New-StatusRow 120

    $lblLogTitle = New-Object Windows.Forms.Label
    $lblLogTitle.Text = '日志筛选：'
    $lblLogTitle.Location = New-Object Drawing.Point(14, 168)
    $lblLogTitle.Size = New-Object Drawing.Size(72, 22)
    $sForm.Controls.Add($lblLogTitle)

    $cmbFilter = New-Object Windows.Forms.ComboBox
    $cmbFilter.Location = New-Object Drawing.Point(88, 165)
    $cmbFilter.Size = New-Object Drawing.Size(142, 24)
    $cmbFilter.DropDownStyle = 'DropDownList'
    [void]$cmbFilter.Items.AddRange(@('全部日志', '仅重连与异常', '隐藏定时巡检', '仅系统与参数'))
    $cmbFilter.SelectedIndex = 0
    $sForm.Controls.Add($cmbFilter)

    $cmbLimit = New-Object Windows.Forms.ComboBox
    $cmbLimit.Location = New-Object Drawing.Point(238, 165)
    $cmbLimit.Size = New-Object Drawing.Size(118, 24)
    $cmbLimit.DropDownStyle = 'DropDownList'
    [void]$cmbLimit.Items.AddRange(@('最近 100 条', '最近 300 条', '全部记录'))
    $cmbLimit.SelectedIndex = 0
    $sForm.Controls.Add($cmbLimit)

    $btnCheckUpdate = New-Object Windows.Forms.Button
    $btnCheckUpdate.Text = '检查更新'
    $btnCheckUpdate.Location = New-Object Drawing.Point(456, 163)
    $btnCheckUpdate.Size = New-Object Drawing.Size(142, 27)
    $btnCheckUpdate.Anchor = 'Top,Right'
    $sForm.Controls.Add($btnCheckUpdate)

    $chkAuto = New-Object Windows.Forms.CheckBox
    $chkAuto.Text = '自动刷新'
    $chkAuto.Location = New-Object Drawing.Point(608, 166)
    $chkAuto.Size = New-Object Drawing.Size(88, 24)
    $chkAuto.Anchor = 'Top,Right'
    $chkAuto.Checked = $true
    $sForm.Controls.Add($chkAuto)

    $logBox = New-Object Windows.Forms.RichTextBox
    $logBox.Location = New-Object Drawing.Point(14, 196)
    $logBox.Size = New-Object Drawing.Size(682, 262)
    $logBox.Anchor = 'Top,Bottom,Left,Right'
    $logBox.ReadOnly = $true
    $logBox.WordWrap = $false
    $logBox.DetectUrls = $false
    $logBox.BackColor = [Drawing.Color]::White
    $logBox.Font = New-Object Drawing.Font('Microsoft YaHei UI', 9)
    $sForm.Controls.Add($logBox)

    $btnRefresh = New-Object Windows.Forms.Button
    $btnRefresh.Text = '刷新状态'
    $btnRefresh.Location = New-Object Drawing.Point(14, 470)
    $btnRefresh.Size = New-Object Drawing.Size(102, 34)
    $btnRefresh.Anchor = 'Bottom,Left'
    $sForm.Controls.Add($btnRefresh)

    $btnTrigger = New-Object Windows.Forms.Button
    $btnTrigger.Text = '立即重连'
    $btnTrigger.Location = New-Object Drawing.Point(124, 470)
    $btnTrigger.Size = New-Object Drawing.Size(102, 34)
    $btnTrigger.Anchor = 'Bottom,Left'
    $sForm.Controls.Add($btnTrigger)

    $btnSetup = New-Object Windows.Forms.Button
    $btnSetup.Text = '账号设置'
    $btnSetup.Location = New-Object Drawing.Point(234, 470)
    $btnSetup.Size = New-Object Drawing.Size(102, 34)
    $btnSetup.Anchor = 'Bottom,Left'
    $sForm.Controls.Add($btnSetup)

    $btnOpenDir = New-Object Windows.Forms.Button
    $btnOpenDir.Text = '日志目录'
    $btnOpenDir.Location = New-Object Drawing.Point(344, 470)
    $btnOpenDir.Size = New-Object Drawing.Size(102, 34)
    $btnOpenDir.Anchor = 'Bottom,Left'
    $sForm.Controls.Add($btnOpenDir)

    $btnClearLog = New-Object Windows.Forms.Button
    $btnClearLog.Text = '清空日志'
    $btnClearLog.Location = New-Object Drawing.Point(454, 470)
    $btnClearLog.Size = New-Object Drawing.Size(102, 34)
    $btnClearLog.Anchor = 'Bottom,Left'
    $sForm.Controls.Add($btnClearLog)

    $btnStop = New-Object Windows.Forms.Button
    $btnStop.Text = '停用卸载'
    $btnStop.Location = New-Object Drawing.Point(594, 470)
    $btnStop.Size = New-Object Drawing.Size(102, 34)
    $btnStop.Anchor = 'Bottom,Right'
    $sForm.Controls.Add($btnStop)

    $script:lastLogKey = ''
    $script:cachedRemoteUpdate = $null
    $script:isOnlineNow = $false
    $fontRegular = New-Object Drawing.Font('Microsoft YaHei UI', 9, [Drawing.FontStyle]::Regular)
    $fontBold    = New-Object Drawing.Font('Microsoft YaHei UI', 9, [Drawing.FontStyle]::Bold)

    $getKindColor = {
        param([string]$kind)
        switch ($kind) {
            'success' { return [Drawing.Color]::FromArgb(18, 125, 45) }
            'online'  { return [Drawing.Color]::FromArgb(30, 115, 70) }
            'auth'    { return [Drawing.Color]::FromArgb(20, 95, 175) }
            'upd'     { return [Drawing.Color]::FromArgb(115, 35, 165) }
            'warn'    { return [Drawing.Color]::FromArgb(185, 95, 0) }
            'error'   { return [Drawing.Color]::FromArgb(185, 30, 30) }
            'sys'     { return [Drawing.Color]::FromArgb(55, 75, 130) }
            'act'     { return [Drawing.Color]::FromArgb(0, 115, 140) }
            'stop'    { return [Drawing.Color]::FromArgb(130, 60, 60) }
            'hb'      { return [Drawing.Color]::FromArgb(130, 135, 142) }
            'muted'   { return [Drawing.Color]::FromArgb(115, 115, 115) }
            default   { return [Drawing.Color]::FromArgb(45, 45, 45) }
        }
    }

    $renderLogs = {
        param([bool]$ForceRender = $false)
        $tailCount = @(100, 300, 5000)[$cmbLimit.SelectedIndex]
        $filterIdx = $cmbFilter.SelectedIndex
        $rawLines = @()
        if (Test-Path -LiteralPath $LogFile) {
            if ($tailCount -ge 5000) {
                $rawLines = @(Get-Content -LiteralPath $LogFile -Encoding UTF8 -ErrorAction SilentlyContinue)
            } else {
                $rawLines = @(Get-Content -LiteralPath $LogFile -Tail $tailCount -Encoding UTF8 -ErrorAction SilentlyContinue)
            }
        }

        $entries = @()
        foreach ($line in $rawLines) {
            $e = Parse-LogEntry $line
            if ($null -eq $e) { continue }
            if ($filterIdx -eq 1 -and $e.Category -notin @('Reconnect', 'Error')) { continue }
            if ($filterIdx -eq 2 -and $e.Category -eq 'Heartbeat') { continue }
            if ($filterIdx -eq 3 -and $e.Category -ne 'System') { continue }
            $entries += $e
        }

        $snapshotKey = "$filterIdx|$tailCount|$($entries.Count)|" + $(if ($entries.Count -gt 0) { $entries[-1].Text } else { 'empty' })
        if ((-not $ForceRender) -and ($snapshotKey -eq $script:lastLogKey)) { return }
        $script:lastLogKey = $snapshotKey

        $logBox.SuspendLayout()
        try {
            $logBox.Clear()
            if ($entries.Count -eq 0) {
                $logBox.SelectionColor = [Drawing.Color]::DimGray
                if (-not (Test-Path -LiteralPath $LogFile)) {
                    $logBox.AppendText("暂无运行日志（$LogFile）。`r`n完成「账号设置」并启用后，此处将实时显示多元化运行日志。")
                } else {
                    $logBox.AppendText('当前筛选条件下暂无匹配的日志记录。')
                }
            } else {
                for ($i = 0; $i -lt $entries.Count; $i++) {
                    $item = $entries[$i]
                    $logBox.SelectionStart = $logBox.TextLength
                    $logBox.SelectionLength = 0
                    $logBox.SelectionColor = (& $getKindColor $item.Kind)
                    $logBox.SelectionFont = if ($item.Kind -in @('success', 'error', 'upd')) { $fontBold } else { $fontRegular }
                    $prefix = if ($i -gt 0) { "`r`n" } else { '' }
                    $logBox.AppendText($prefix + $item.Text)
                }
                $logBox.SelectionStart = $logBox.TextLength
                $logBox.ScrollToCaret()
            }
        } finally {
            $logBox.ResumeLayout()
        }
    }

    $updateLocalInfo = {
        param([bool]$ForceLog = $false)
        $alive = Test-WorkerRunning
        $cfg = Get-AppConfig
        $autoTxt = if ($cfg.StartupInstalled) { '已开启' } else { '已关闭' }
        if ($alive) {
            $verNote = if ((Get-RunningWorkerVersion) -ne $ScriptVersion) { '（正在热切换至新版守护进程...）' } else { '' }
            $lblWorker.Text = "后台守护：运行中$verNote  |  检测间隔：$($cfg.CheckIntervalSec) 秒  |  开机自启：$autoTxt"
            $lblWorker.ForeColor = [Drawing.Color]::FromArgb(20, 120, 40)
        } else {
            $lblWorker.Text = "后台守护：未运行  |  设定间隔：$($cfg.CheckIntervalSec) 秒  |  开机自启：$autoTxt"
            $lblWorker.ForeColor = [Drawing.Color]::FromArgb(180, 40, 40)
        }

        $acc = Get-SavedAccountInfo
        if ($acc.Configured) {
            $lblConfig.Text = "账号配置：$($acc.BaseAccount)  |  运营商：$($acc.CarrierText)  |  当前版本：v$ScriptVersion"
            $lblConfig.ForeColor = [Drawing.Color]::FromArgb(30, 30, 30)
        } else {
            $lblConfig.Text = "账号配置：尚未保存账号密码（请点击下方「账号设置」） |  版本：v$ScriptVersion"
            $lblConfig.ForeColor = [Drawing.Color]::FromArgb(160, 90, 0)
        }

        $st = Get-LogStatistics
        $lblStats.Text = "重连统计：累计重连成功 $($st.ReconnectCount) 次（最近：$($st.LastReconnect)） |  认证异常：$($st.ErrorCount) 次"

        & $renderLogs -ForceRender $ForceLog
    }

    $probeNetworkNow = {
        $lblNet.Text = '外网状态：正在检测...'
        $lblNet.ForeColor = [Drawing.Color]::DimGray
        $lblCampus.Text = '校园网络：正在查询...'
        $sForm.Refresh()
        try {
            $s = Get-Status -MaxTimeSec 3
            $jsMeta = Get-PortalJsMetadata -ForceRefresh $false
            if ($s.result -eq 1) {
                $script:isOnlineNow = $true
                $lblNet.Text = "外网状态：已联网（IPv4 正常，探测延迟 $($s.latencyMs)ms）"
                $lblNet.ForeColor = [Drawing.Color]::FromArgb(20, 120, 40)
                $ethIps = @(Get-CampusEthernetIps)
                if ($ethIps.Count -gt 0) {
                    $lblCampus.Text = "校园网络：已连接有线校园网（IP：$($ethIps -join ', ')  |  认证端：$($jsMeta.PortalHost):$($jsMeta.EpHttpPort)）"
                } else {
                    $lblCampus.Text = '校园网络：外网已通（当前非校园有线网段）'
                }
            } else {
                $script:isOnlineNow = $false
                $lblNet.Text = '外网状态：未联网（待登录或认证已过期）'
                $lblNet.ForeColor = [Drawing.Color]::FromArgb(180, 40, 40)
                $lblCampus.Text = "校园网络：已到达认证端 $($jsMeta.PortalHost):$($jsMeta.EpHttpPort)（识别 IP：$($s.v46ip)）"
            }
        } catch {
            $script:isOnlineNow = $false
            $lblNet.Text = '外网状态：未联网'
            $lblNet.ForeColor = [Drawing.Color]::FromArgb(180, 40, 40)
            $lblCampus.Text = '校园网络：未检测到认证服务（请检查网线）'
        }
        & $updateLocalInfo -ForceLog $false
    }

    $relaunchStatusGui = {
        $target = Join-Path $DataDir 'campus-autologin.ps1'
        if (-not (Test-Path -LiteralPath $target)) { $target = $PSCommandPath }
        Start-Process -FilePath "$PSHOME\powershell.exe" -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Mode StatusGui' -f $target)
        $sForm.Close()
    }

    $timer = New-Object Windows.Forms.Timer
    $timer.Interval = 3000
    $timer.Add_Tick({
        if ($chkAuto.Checked) { & $updateLocalInfo -ForceLog $false }
    })

    # One-shot startup update check 1.2s after window opens (only when online and AutoCheckUpdate is enabled)
    $startupUpdTimer = New-Object Windows.Forms.Timer
    $startupUpdTimer.Interval = 1200
    $startupUpdTimer.Add_Tick({
        $startupUpdTimer.Stop()
        $cfgNow = Get-AppConfig
        if ($script:isOnlineNow -and $cfgNow.AutoCheckUpdate) {
            try {
                $uInfo = Get-GitHubUpdateInfo
                if ($uInfo.HasUpdate) {
                    $script:cachedRemoteUpdate = $uInfo
                    $btnCheckUpdate.Text = "一键更新 v$($uInfo.RemoteVersion)"
                    $btnCheckUpdate.BackColor = [Drawing.Color]::FromArgb(225, 245, 230)
                    $btnCheckUpdate.ForeColor = [Drawing.Color]::FromArgb(15, 110, 40)
                    $btnCheckUpdate.Font = $fontBold
                    if ($uInfo.RemoteHash -ne $cfgNow.SkippedUpdateHash) {
                        if (Invoke-InteractiveUpdateFlow -PreloadedInfo $uInfo -SilentIfUpToDate $true) {
                            & $relaunchStatusGui
                        }
                    }
                }
            } catch {}
        }
    })

    $cmbFilter.Add_SelectedIndexChanged({ & $renderLogs -ForceRender $true })
    $cmbLimit.Add_SelectedIndexChanged({ & $renderLogs -ForceRender $true })

    $btnCheckUpdate.Add_Click({
        $origText = $btnCheckUpdate.Text
        $btnCheckUpdate.Enabled = $false
        $btnCheckUpdate.Text = '正在检查...'
        $sForm.Refresh()
        try {
            $pre = $script:cachedRemoteUpdate
            $script:cachedRemoteUpdate = $null
            if (Invoke-InteractiveUpdateFlow -PreloadedInfo $pre -SilentIfUpToDate $false) {
                & $relaunchStatusGui
                return
            }
            $btnCheckUpdate.Text = '检查更新'
            $btnCheckUpdate.UseVisualStyleBackColor = $true
            $btnCheckUpdate.ForeColor = [Drawing.SystemColors]::ControlText
            $btnCheckUpdate.Font = $fontRegular
        } finally {
            if (-not $sForm.IsDisposed) {
                $btnCheckUpdate.Enabled = $true
                if ($btnCheckUpdate.Text -eq '正在检查...') { $btnCheckUpdate.Text = $origText }
            }
        }
    })

    $sForm.Add_Shown({
        if ((Test-Path -LiteralPath $CredentialFile) -and (Test-WorkerRunning) -and ((Get-RunningWorkerVersion) -ne $ScriptVersion)) {
            Start-Worker -ForceRestart $true
        }
        & $updateLocalInfo -ForceLog $true
        & $probeNetworkNow
        $timer.Start()
        $startupUpdTimer.Start()
    })
    $sForm.Add_FormClosed({
        $timer.Stop()
        $timer.Dispose()
        $startupUpdTimer.Stop()
        $startupUpdTimer.Dispose()
        $fontRegular.Dispose()
        $fontBold.Dispose()
    })

    $btnRefresh.Add_Click({ & $probeNetworkNow })

    $btnTrigger.Add_Click({
        $acc = Get-SavedAccountInfo
        if (-not $acc.Configured) {
            [void][Windows.Forms.MessageBox]::Show('尚未保存账号密码，请先点击「账号设置」。', '提示')
            return
        }
        $btnTrigger.Enabled = $false
        $btnRefresh.Enabled = $false
        try {
            $lblNet.Text = '外网状态：正在唤醒后台执行检测与重连（约 3 秒）...'
            $lblNet.ForeColor = [Drawing.Color]::FromArgb(0, 90, 170)
            Start-Worker -ForceRestart $false
            for ($i = 0; $i -lt 16; $i++) {
                [Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 200
            }
            & $probeNetworkNow
        } finally {
            $btnTrigger.Enabled = $true
            $btnRefresh.Enabled = $true
        }
    })

    $btnSetup.Add_Click({
        $timer.Stop()
        Show-SetupWindow -OpenedFromStatus $true
        & $probeNetworkNow
        $timer.Start()
    })

    $btnOpenDir.Add_Click({
        if (-not (Test-Path -LiteralPath $DataDir)) {
            [void](New-Item -ItemType Directory -Path $DataDir -Force)
        }
        Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $DataDir)
    })

    $btnClearLog.Add_Click({
        if (-not (Test-Path -LiteralPath $LogFile)) { return }
        $ans = [Windows.Forms.MessageBox]::Show(
            '确定清空当前运行日志吗？（旧记录将备份为 status.log.old）',
            '清空日志',
            [Windows.Forms.MessageBoxButtons]::YesNo,
            [Windows.Forms.MessageBoxIcon]::Question
        )
        if ($ans -eq [Windows.Forms.DialogResult]::Yes) {
            Move-Item -LiteralPath $LogFile -Destination "$LogFile.old" -Force
            Write-Status '[SYS] Log cleared by user (archived to status.log.old).'
            & $updateLocalInfo -ForceLog $true
        }
    })

    $btnStop.Add_Click({
        $ans = [Windows.Forms.MessageBox]::Show(
            "确定停用自动重连并清除保存的密码吗？`r`n（历史日志文件会保留）",
            '确认停用',
            [Windows.Forms.MessageBoxButtons]::YesNo,
            [Windows.Forms.MessageBoxIcon]::Warning
        )
        if ($ans -eq [Windows.Forms.DialogResult]::Yes) {
            Invoke-DisableAutoLogin
            & $probeNetworkNow
            [void][Windows.Forms.MessageBox]::Show('已停用自动重连，开机自启与保存的密码已清除。', '已停用')
        }
    })

    [void]$sForm.ShowDialog()
}

function Show-SetupWindow([bool]$OpenedFromStatus = $false) {
    $form = New-Object Windows.Forms.Form
    $form.Text = "校园网自动重连设置 v$ScriptVersion"
    $form.ClientSize = New-Object Drawing.Size(476, 452)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.Font = New-Object Drawing.Font('Microsoft YaHei UI', 9)

    $banner = New-Object Windows.Forms.Label
    $banner.Location = New-Object Drawing.Point(18, 14)
    $banner.Size = New-Object Drawing.Size(440, 40)
    $banner.BorderStyle = 'FixedSingle'
    $banner.TextAlign = 'MiddleLeft'
    $banner.Padding = New-Object Windows.Forms.Padding(8, 0, 8, 0)
    $form.Controls.Add($banner)

    $refreshBanner = {
        $alive = Test-WorkerRunning
        $acc = Get-SavedAccountInfo
        $cfg = Get-AppConfig
        $autoStr = if ($cfg.StartupInstalled) { '开' } else { '关' }
        if ($alive -and $acc.Configured) {
            $banner.Text = "状态：运行中（$($cfg.CheckIntervalSec)s 检测 | 自启：$autoStr） | 账号：$($acc.BaseAccount)"
            $banner.BackColor = [Drawing.Color]::FromArgb(232, 245, 233)
            $banner.ForeColor = [Drawing.Color]::FromArgb(20, 100, 35)
        } elseif ($acc.Configured) {
            $banner.Text = "状态：后台未运行  |  已保存账号：$($acc.BaseAccount)"
            $banner.BackColor = [Drawing.Color]::FromArgb(255, 248, 225)
            $banner.ForeColor = [Drawing.Color]::FromArgb(140, 80, 0)
        } else {
            $banner.Text = '状态：未启用（填写账号密码后点「保存并启用」）'
            $banner.BackColor = [Drawing.Color]::FromArgb(245, 247, 250)
            $banner.ForeColor = [Drawing.Color]::FromArgb(50, 60, 70)
        }
    }
    & $refreshBanner

    $intro = New-Object Windows.Forms.Label
    $intro.Text = '填写平时网页登录使用的账号与密码（仅加密保存在本机）：'
    $intro.Location = New-Object Drawing.Point(18, 66)
    $intro.Size = New-Object Drawing.Size(440, 22)
    $form.Controls.Add($intro)

    $lblUser = New-Object Windows.Forms.Label
    $lblUser.Text = '账号：'
    $lblUser.Location = New-Object Drawing.Point(18, 98)
    $lblUser.Size = New-Object Drawing.Size(72, 22)
    $form.Controls.Add($lblUser)

    $user = New-Object Windows.Forms.TextBox
    $user.Location = New-Object Drawing.Point(96, 95)
    $user.Width = 362
    $form.Controls.Add($user)

    $lblPass = New-Object Windows.Forms.Label
    $lblPass.Text = '密码：'
    $lblPass.Location = New-Object Drawing.Point(18, 132)
    $lblPass.Size = New-Object Drawing.Size(72, 22)
    $form.Controls.Add($lblPass)

    $pass = New-Object Windows.Forms.TextBox
    $pass.Location = New-Object Drawing.Point(96, 129)
    $pass.Width = 272
    $pass.UseSystemPasswordChar = $true
    $form.Controls.Add($pass)

    $chkShowPass = New-Object Windows.Forms.CheckBox
    $chkShowPass.Text = '显示密码'
    $chkShowPass.Location = New-Object Drawing.Point(378, 131)
    $chkShowPass.Size = New-Object Drawing.Size(82, 22)
    $chkShowPass.Add_CheckedChanged({ $pass.UseSystemPasswordChar = (-not $chkShowPass.Checked) })
    $form.Controls.Add($chkShowPass)

    $savedInfo = Get-SavedAccountInfo
    $lblPassHint = New-Object Windows.Forms.Label
    $lblPassHint.Text = if ($savedInfo.Configured) { '已保存加密密码；若仅修改下方运行设置，密码可留空' } else { '首次配置请输入校园网密码' }
    $lblPassHint.Location = New-Object Drawing.Point(96, 155)
    $lblPassHint.Size = New-Object Drawing.Size(362, 18)
    $lblPassHint.ForeColor = [Drawing.Color]::DimGray
    $form.Controls.Add($lblPassHint)

    $lblCarrier = New-Object Windows.Forms.Label
    $lblCarrier.Text = '运营商：'
    $lblCarrier.Location = New-Object Drawing.Point(18, 182)
    $lblCarrier.Size = New-Object Drawing.Size(72, 22)
    $form.Controls.Add($lblCarrier)

    $carrier = New-Object Windows.Forms.ComboBox
    $carrier.Location = New-Object Drawing.Point(96, 179)
    $carrier.Width = 362
    $carrier.DropDownStyle = 'DropDownList'
    [void]$carrier.Items.AddRange(@(
        '校园用户 (@xyw)',
        '校园电信 (@dx)',
        '校园联通 (@lt)',
        '不加后缀（默认，与网页一致）'
    ))
    $carrier.SelectedIndex = 3
    $form.Controls.Add($carrier)

    if ($savedInfo.Configured -and $savedInfo.BaseAccount -notmatch '^（') {
        $user.Text = $savedInfo.BaseAccount
        $carrier.SelectedIndex = $savedInfo.CarrierIndex
    }

    $lblTip = New-Object Windows.Forms.Label
    $lblTip.Text = '网页登录只填学号/工号时，请保持默认「不加后缀」（误选 @xyw 会被拒）。'
    $lblTip.Location = New-Object Drawing.Point(96, 206)
    $lblTip.Size = New-Object Drawing.Size(362, 20)
    $lblTip.ForeColor = [Drawing.Color]::FromArgb(70, 90, 110)
    $form.Controls.Add($lblTip)

    $lblInterval = New-Object Windows.Forms.Label
    $lblInterval.Text = '检测间隔：'
    $lblInterval.Location = New-Object Drawing.Point(18, 236)
    $lblInterval.Size = New-Object Drawing.Size(72, 22)
    $form.Controls.Add($lblInterval)

    $cmbInterval = New-Object Windows.Forms.ComboBox
    $cmbInterval.Location = New-Object Drawing.Point(96, 233)
    $cmbInterval.Width = 362
    $cmbInterval.DropDownStyle = 'DropDownList'
    [void]$cmbInterval.Items.AddRange(@(
        '3 秒（极速响应）',
        '5 秒（推荐）',
        '10 秒（均衡）',
        '15 秒',
        '30 秒（低频）',
        '60 秒'
    ))
    $curCfg = Get-AppConfig
    $presetIdx = $IntervalPresets.IndexOf([int]$curCfg.CheckIntervalSec)
    $cmbInterval.SelectedIndex = if ($presetIdx -ge 0) { $presetIdx } else { 1 }
    $form.Controls.Add($cmbInterval)

    $chkAutoStart = New-Object Windows.Forms.CheckBox
    $chkAutoStart.Text = '开机自动启动（登录 Windows 后自动在后台运行）'
    $chkAutoStart.Location = New-Object Drawing.Point(18, 270)
    $chkAutoStart.Size = New-Object Drawing.Size(440, 24)
    $chkAutoStart.Checked = $curCfg.AutoStart
    $form.Controls.Add($chkAutoStart)

    $chkAutoUpdate = New-Object Windows.Forms.CheckBox
    $chkAutoUpdate.Text = 'GitHub 有新版本时自动提醒（支持客户端内一键热更新）'
    $chkAutoUpdate.Location = New-Object Drawing.Point(18, 298)
    $chkAutoUpdate.Size = New-Object Drawing.Size(440, 24)
    $chkAutoUpdate.Checked = $curCfg.AutoCheckUpdate
    $form.Controls.Add($chkAutoUpdate)

    $chkDesktop = New-Object Windows.Forms.CheckBox
    $chkDesktop.Text = '创建桌面快捷方式「校园网状态」（方便随时查看日志与状态）'
    $chkDesktop.Location = New-Object Drawing.Point(18, 326)
    $chkDesktop.Size = New-Object Drawing.Size(440, 24)
    $chkDesktop.Checked = $true
    $form.Controls.Add($chkDesktop)

    $lblSafe = New-Object Windows.Forms.Label
    $lblSafe.Text = '密码经 Windows 加密保存在本机；修改间隔与自启设置立即生效。'
    $lblSafe.Location = New-Object Drawing.Point(18, 358)
    $lblSafe.Size = New-Object Drawing.Size(440, 22)
    $lblSafe.ForeColor = [Drawing.Color]::DimGray
    $form.Controls.Add($lblSafe)

    $btnStatus = New-Object Windows.Forms.Button
    $btnStatus.Text = '状态与日志'
    $btnStatus.Location = New-Object Drawing.Point(18, 394)
    $btnStatus.Size = New-Object Drawing.Size(106, 36)
    $form.Controls.Add($btnStatus)

    $btnCheckUpd = New-Object Windows.Forms.Button
    $btnCheckUpd.Text = '检查更新'
    $btnCheckUpd.Location = New-Object Drawing.Point(132, 394)
    $btnCheckUpd.Size = New-Object Drawing.Size(96, 36)
    $form.Controls.Add($btnCheckUpd)

    $btnDisable = New-Object Windows.Forms.Button
    $btnDisable.Text = '停用'
    $btnDisable.Location = New-Object Drawing.Point(236, 394)
    $btnDisable.Size = New-Object Drawing.Size(76, 36)
    $form.Controls.Add($btnDisable)

    $save = New-Object Windows.Forms.Button
    $save.Text = '保存并启用'
    $save.Location = New-Object Drawing.Point(320, 394)
    $save.Size = New-Object Drawing.Size(138, 36)
    $save.Font = New-Object Drawing.Font('Microsoft YaHei UI', 9, [Drawing.FontStyle]::Bold)
    $form.Controls.Add($save)
    $form.AcceptButton = $save

    $user.TabIndex = 0; $pass.TabIndex = 1; $chkShowPass.TabIndex = 2
    $carrier.TabIndex = 3; $cmbInterval.TabIndex = 4; $chkAutoStart.TabIndex = 5
    $chkAutoUpdate.TabIndex = 6; $chkDesktop.TabIndex = 7; $save.TabIndex = 8
    $btnStatus.TabIndex = 9; $btnCheckUpd.TabIndex = 10; $btnDisable.TabIndex = 11

    $form.Add_Shown({
        if ([string]::IsNullOrWhiteSpace($user.Text)) { $user.Select() } else { $pass.Select() }
    })

    $btnStatus.Add_Click({
        if ($OpenedFromStatus) {
            $form.Close()
        } else {
            $form.Hide()
            Show-StatusWindow
            & $refreshBanner
            $form.Show()
        }
    })

    $btnCheckUpd.Add_Click({
        $btnCheckUpd.Enabled = $false
        $btnCheckUpd.Text = '检查中...'
        $form.Refresh()
        try {
            if (Invoke-InteractiveUpdateFlow -PreloadedInfo $null -SilentIfUpToDate $false) {
                $target = Join-Path $DataDir 'campus-autologin.ps1'
                if (-not (Test-Path -LiteralPath $target)) { $target = $PSCommandPath }
                if (-not $OpenedFromStatus) {
                    Start-Process -FilePath "$PSHOME\powershell.exe" -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Mode Setup' -f $target)
                }
                $form.Close()
                return
            }
        } finally {
            if (-not $form.IsDisposed) {
                $btnCheckUpd.Enabled = $true
                $btnCheckUpd.Text = '检查更新'
            }
        }
    })

    $btnDisable.Add_Click({
        $ans = [Windows.Forms.MessageBox]::Show(
            '确定停用自动重连并删除已保存的账号密码吗？',
            '确认停用',
            [Windows.Forms.MessageBoxButtons]::YesNo,
            [Windows.Forms.MessageBoxIcon]::Question
        )
        if ($ans -eq [Windows.Forms.DialogResult]::Yes) {
            Invoke-DisableAutoLogin
            $lblPassHint.Text = '首次配置请输入校园网密码'
            & $refreshBanner
            [void][Windows.Forms.MessageBox]::Show('已停用自动重连并清除保存的密码。', '已停用')
        }
    })

    $save.Add_Click({
        $accountInput = $user.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($accountInput)) {
            [void][Windows.Forms.MessageBox]::Show('请填写校园网账号。', '提示')
            return
        }
        $suffix = @('@xyw','@dx','@lt','')[$carrier.SelectedIndex]
        $cleanBase = $accountInput -replace '@(xyw|dx|lt)$',''
        $fullAccount = $cleanBase + $suffix

        $latestSaved = Get-SavedAccountInfo
        $canReusePassword = ($pass.Text.Length -eq 0) -and $latestSaved.Configured -and ($latestSaved.RawAccount -eq $fullAccount)
        if ((-not $canReusePassword) -and ($pass.Text.Length -eq 0)) {
            [void][Windows.Forms.MessageBox]::Show('请输入校园网密码（首次配置或修改账号/运营商时需填写密码）。', '提示')
            return
        }

        try {
            [void](New-Item -ItemType Directory -Path $DataDir -Force)
            $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            & icacls.exe $DataDir /inheritance:r /grant:r "*${sid}:(OI)(CI)F" '*S-1-5-18:(OI)(CI)F' | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Credential directory permissions failed' }

            if (-not $canReusePassword) {
                $secret = ConvertTo-SecureString $pass.Text -AsPlainText -Force
                $cred = New-Object Management.Automation.PSCredential($fullAccount, $secret)
                $cred | Export-Clixml -LiteralPath $CredentialFile
                $pass.Clear(); $cred = $null; $secret = $null
            }

            $installed = Join-Path $DataDir 'campus-autologin.ps1'
            $scriptChanged = $false
            if ($PSCommandPath -ne $installed) {
                if (-not (Test-Path -LiteralPath $installed)) {
                    $scriptChanged = $true
                } else {
                    $hSrc = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash
                    $hDst = (Get-FileHash -LiteralPath $installed -Algorithm SHA256).Hash
                    $scriptChanged = ($hSrc -ne $hDst)
                }
                Copy-Item -LiteralPath $PSCommandPath -Destination $installed -Force
            }

            $chosenInterval = $IntervalPresets[$cmbInterval.SelectedIndex]
            $enableAuto = $chkAutoStart.Checked
            $enableUpd  = $chkAutoUpdate.Checked
            Save-AppConfig -IntervalSec $chosenInterval -AutoStart $enableAuto -AutoCheckUpdate $enableUpd
            Install-LauncherFiles -CreateDesktopShortcut $chkDesktop.Checked

            if (Test-Path -LiteralPath $StopFile) { Remove-Item -LiteralPath $StopFile -Force -ErrorAction SilentlyContinue }
            Start-Worker -ForceRestart $scriptChanged
            & $refreshBanner

            $autoLabel = if ($enableAuto) { '已开启开机自启' } else { '未开启开机自启（仅本次运行）' }
            if ($OpenedFromStatus) {
                [void][Windows.Forms.MessageBox]::Show("设置已保存并生效！（每 $chosenInterval 秒检测，$autoLabel）", '已启用')
                $form.Close()
            } else {
                $openNow = [Windows.Forms.MessageBox]::Show(
                    "已启用自动重连（每 $chosenInterval 秒检测，$autoLabel）。`r`n`r`n是否打开「校园网状态与日志」查看实时状态？",
                    '已启用',
                    [Windows.Forms.MessageBoxButtons]::YesNo,
                    [Windows.Forms.MessageBoxIcon]::Information
                )
                $form.Hide()
                if ($openNow -eq [Windows.Forms.DialogResult]::Yes) {
                    Show-StatusWindow
                }
                $form.Close()
            }
        } catch {
            [void][Windows.Forms.MessageBox]::Show('设置未完成，请检查目录权限或安全软件拦截后重试。（未显示含凭据的错误详情）', '设置失败')
        }
    })

    [void]$form.ShowDialog()
}

if ($Mode -eq 'StatusGui') {
    Show-StatusWindow
    exit
}

Show-SetupWindow -OpenedFromStatus $false
