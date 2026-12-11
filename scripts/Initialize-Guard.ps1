[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][string]$ControllerResourceGroup
)
$ErrorActionPreference = 'Stop'
$azureCli = Get-Command az -CommandType Application | Select-Object -First 1 -ExpandProperty Source
$root = Split-Path $PSScriptRoot
. "$root\src\Guard.Core.ps1"
$arm = 'https://management.azure.com'
function Invoke-GuardBootstrapRest {
    param([string]$Method, [string]$Path, [object]$Body = $null, [switch]$Text)
    if (-not $Path.StartsWith("/subscriptions/$SubscriptionId/", [StringComparison]::OrdinalIgnoreCase)) { throw 'Bootstrap path outside selected subscription' }
    $args = @('rest','--method',$Method,'--url',"$arm$Path",'--subscription',$SubscriptionId.ToString(),'--only-show-errors','--output','json')
    $temporaryFile = $null
    try {
        if ($null -ne $Body) {
            $temporaryFile = New-TemporaryFile
            $content = if ($Text) { [string]$Body } else { ConvertTo-Json -InputObject $Body -Depth 30 -Compress }
            [IO.File]::WriteAllText($temporaryFile.FullName, $content, [Text.UTF8Encoding]::new($false))
            $args += @('--body',"@$($temporaryFile.FullName)")
            if ($Text) { $args += @('--headers','Content-Type=text/powershell') }
        }
        $output = & $azureCli @args 2>&1 | Out-String
        if ($LASTEXITCODE) { throw "Bootstrap $Method $Path failed: $output" }
        if (-not [string]::IsNullOrWhiteSpace($output)) { return $output | ConvertFrom-Json }
    } finally {
        if ($temporaryFile) { Remove-Item -LiteralPath $temporaryFile.FullName -Force }
    }
}
$groupPath = "/subscriptions/$SubscriptionId/resourceGroups/$ControllerResourceGroup"
$accounts = Invoke-GuardBootstrapRest 'GET' "$groupPath/providers/Microsoft.Automation/automationAccounts?api-version=2023-11-01"
if (@($accounts.value).Count -ne 1) { throw 'Expected exactly one guard Automation account in controller RG' }
$account = $accounts.value[0]
$accountPath = $account.id
$variable = Invoke-GuardBootstrapRest 'GET' "$accountPath/variables/GuardConfig?api-version=2023-11-01"
$encoded = $variable.properties.value | ConvertFrom-Json
$configObject = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded)) | ConvertFrom-Json
$config = @{}
$configObject.psobject.Properties | ForEach-Object {
    $config[$_.Name] = if ($_.Value -is [datetime]) { $_.Value.ToUniversalTime().ToString('o') } else { $_.Value }
}
Assert-GuardConfig $config
if ($config.SubscriptionId -ne $SubscriptionId.ToString() -or $config.ControllerResourceGroup -ne $ControllerResourceGroup) { throw 'Deployed configuration does not match bootstrap target' }
$stateStore = Invoke-GuardBootstrapRest 'GET' "$groupPath/providers/Microsoft.Storage/storageAccounts/$($config.StorageAccount)?api-version=2023-05-01"
Assert-GuardStateNetwork $stateStore
$source = (Get-Content "$root\src\Guard.Runbook.ps1" -Raw).Replace('__CORE__', (Get-Content "$root\src\Guard.Core.ps1" -Raw))
[void](Invoke-GuardBootstrapRest 'PUT' "$accountPath/runbooks/SpendingGuard?api-version=2023-11-01" @{
    location = $account.location
    properties = @{ runbookType = 'PowerShell'; logProgress = $false; logVerbose = $false; description = 'Versioned module-free spending guard' }
})
[void](Invoke-GuardBootstrapRest 'PUT' "$accountPath/runbooks/SpendingGuard/draft/content?api-version=2023-11-01" $source -Text)
[void](Invoke-GuardBootstrapRest 'POST' "$accountPath/runbooks/SpendingGuard/publish?api-version=2023-11-01")
$published = $false
for ($i = 0; $i -lt 40; $i++) {
    $runbook = Invoke-GuardBootstrapRest 'GET' "$accountPath/runbooks/SpendingGuard?api-version=2023-11-01"
    if ($runbook.properties.state -eq 'Published') { $published = $true; break }
    Start-Sleep -Seconds 5
}
if (-not $published) { throw 'Runbook publication timed out' }
$schedules = Invoke-GuardBootstrapRest 'GET' "$accountPath/schedules?api-version=2023-11-01"
if ('HourlyGuard' -notin @($schedules.value | ForEach-Object name)) {
    [void](Invoke-GuardBootstrapRest 'PUT' "$accountPath/schedules/HourlyGuard?api-version=2023-11-01" @{
        properties = @{ startTime = [datetime]::UtcNow.AddHours(1).ToString('o'); frequency = 'Hour'; interval = 1; timeZone = 'UTC'; isEnabled = $true }
    })
} elseif (-not ($schedules.value | Where-Object name -eq 'HourlyGuard').properties.isEnabled) {
    throw 'Existing HourlyGuard schedule is disabled. Enable it deliberately before declaring the guard operational.'
}
$jobs = Invoke-GuardBootstrapRest 'GET' "$accountPath/jobSchedules?api-version=2023-11-01"
if (-not @($jobs.value | Where-Object { $_.properties.schedule.name -eq 'HourlyGuard' -and $_.properties.runbook.name -eq 'SpendingGuard' }).Count) {
    $jobId = [guid]::NewGuid().ToString()
    [void](Invoke-GuardBootstrapRest 'PUT' "$accountPath/jobSchedules/${jobId}?api-version=2023-11-01" @{
        properties = @{ schedule = @{ name = 'HourlyGuard' }; runbook = @{ name = 'SpendingGuard' }; parameters = @{} }
    })
}
Write-Output 'Runbook published and hourly schedule verified. The ARM-deployed Logic App starts jobs using managed identity. No workload action executed.'
