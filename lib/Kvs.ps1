# ============================================================================
# KVS.ps1 (Restored Pure ASCII Version)
# Purpose: Common library for Key-Value Store (KVS) operations
# ============================================================================

function Invoke-GiipKvsPut {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Config,
        [Parameter(Mandatory = $true)][string]$Type,
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $true)][string]$Factor,
        [Parameter(Mandatory = $true)][object]$Value
    )
    
    # Construct Payload (Linux standard compatible)
    $payload = @{
        kType   = $Type
        kKey    = $Key
        kFactor = $Factor
        kValue  = $Value 
    }
    
    $jsonPayload = $payload | ConvertTo-Json -Compress -Depth 10
    
    # Save Payload Log for debugging (ASCII safe)
    try {
        $base = if ($Global:BaseDir) { $Global:BaseDir } else { Get-Location }
        $logBaseDir = Join-Path $base "../giipLogs"
        $payloadLogDir = Join-Path $logBaseDir "payloads"
        if (-not (Test-Path $payloadLogDir)) { New-Item -Path $payloadLogDir -ItemType Directory -Force | Out-Null }
        
        $timestamp = Get-Date -Format "yyyyMMdd_HHmmss_fff"
        $safeKey = $Key -replace '[\\/:*?"<>|]', '_'
        $filePath = Join-Path $payloadLogDir "KVSPut_${Type}_${safeKey}_${timestamp}.json"
        
        $jsonPayload | Set-Content -Path $filePath -Encoding ASCII
    } catch {}

    # Standard Command Text
    $cmdText = "KVSPut kType kKey kFactor kValue"

    # Call API (Assumes Common.ps1 is loaded)
    $response = Invoke-GiipApiV2 -Config $Config -CommandText $cmdText -JsonData $jsonPayload
    return $response
}

# ---------------------------------------------------------------------------
# Invoke-GiipKvsGet - KVS 행을 읽는다 (giip #7235).
#
# Invoke-GiipKvsPut 과 대칭인 읽기 경로다. 같은 디스패처 규약("text" 의
# 필드명 토큰 순서 = jsondata 키 순서)을 그대로 쓴다.
#   - CommandText "KVSGet kType kKey kFactor" -> SP pApiKVSGetbySk
#     (SP 는 kType/kKey/kFactor 로 TOP 50 행을 ksn DESC(최신순)로 돌려준다)
#
# 반환: 최신 행 1건(해시테이블). 행이 없으면 $null.
#   -RawList 를 붙이면 전체 행 배열을 받는다(상태 조회 스크립트용).
# ---------------------------------------------------------------------------
function Invoke-GiipKvsGet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Config,
        [Parameter(Mandatory = $true)][string]$Type,
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $true)][string]$Factor,
        [switch]$RawList
    )

    $payload = @{
        kType   = $Type
        kKey    = $Key
        kFactor = $Factor
    } | ConvertTo-Json -Compress

    if ($RawList) {
        $response = Invoke-GiipApiV2 -Config $Config -CommandText "KVSGet kType kKey kFactor" -JsonData $payload -RawList
        if ($response -and $response.data) { return $response.data }
        return @()
    }

    # 기본 경로: Invoke-GiipApiV2 가 data[0](최신 행) 을 돌려준다.
    $response = Invoke-GiipApiV2 -Config $Config -CommandText "KVSGet kType kKey kFactor" -JsonData $payload
    if (-not $response) { return $null }
    # 행이 없을 때는 Invoke-GiipApiV2 가 응답 객체 전체를 돌려준다(data 가 빈 배열).
    if ($response.PSObject.Properties['kValue']) { return $response }
    return $null
}
