$ErrorActionPreference = 'Stop'
$source = (Get-Content "$PSScriptRoot\..\src\Guard.Runbook.ps1" -Raw).Replace('__CORE__', (Get-Content "$PSScriptRoot\..\src\Guard.Core.ps1" -Raw))
$runbook = [scriptblock]::Create($source)
$config = @{
    SubscriptionId = '11111111-1111-1111-1111-111111111111'
    ControllerResourceGroup = 'controller'; ScopeResourceGroup = 'test'
    BudgetName = 'budget'; StorageAccount = 'guardstate'; BudgetAmount = 100
    WarningPercent = 50; EscalationPercent = 70; StopPercent = 80; DeletePercent = 90
    DryRun = $true; DestructiveArmed = $false; CutoffUtc = ''
}
$env:IDENTITY_ENDPOINT = 'http://localhost/identity'
$env:IDENTITY_HEADER = 'synthetic-only'
function Get-AutomationVariable { param($Name) [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($config | ConvertTo-Json))) }
function Invoke-RestMethod { param($Uri, $Headers, $TimeoutSec) @{ access_token = 'synthetic-token-never-used-on-network' } }
function Invoke-WebRequest {
    param($Method, $Uri, $Headers, $UseBasicParsing, $ErrorAction, $Body, $ContentType, $TimeoutSec)
    if ($Body -is [byte[]]) { $Body = [Text.Encoding]::UTF8.GetString($Body) }
    $script:requests.Add("$Method $Uri")
    $content = '{}'
    $responseHeaders = @{}
    $code = 200
    if ($Uri -like '*blob.core.windows.net*') {
        if ($Uri -like '*comp=lease*') {
            if ($Headers['x-ms-lease-action'] -eq 'acquire' -and $script:conflict) { throw 'Lease held by another job' }
        } elseif ($Method -eq 'GET') { $content = $script:persisted }
        elseif ($Headers.ContainsKey('x-ms-lease-id')) { $script:persisted = $Body }
    } elseif ($Uri -like '*Microsoft.Consumption/budgets*') {
        $content = @{
            properties = @{
                category = 'Cost'; timeGrain = 'Monthly'; amount = 100
                currentSpend = @{ amount = $script:spend; unit = 'USD' }
                timePeriod = @{ startDate = '2020-01-01T00:00:00Z'; endDate = '2099-01-01T00:00:00Z' }
            }
        } | ConvertTo-Json -Depth 10
    } elseif ($Uri -like '*/operations/guard-op*') {
        $content = @{ status = $script:pollStatus } | ConvertTo-Json
    } elseif ($Uri -like '*resources?api-version*') {
        $inventory = @(@{ id = "/subscriptions/$($config.SubscriptionId)/resourceGroups/test/providers/Microsoft.Compute/virtualMachines/vm"; type = 'Microsoft.Compute/virtualMachines' })
        if ($script:vmssMode) { $inventory += @{ id = "/subscriptions/$($config.SubscriptionId)/resourceGroups/test/providers/Microsoft.Compute/virtualMachineScaleSets/set"; type = 'Microsoft.Compute/virtualMachineScaleSets' } }
        $content = @{ value = $inventory } | ConvertTo-Json -Depth 10
    } elseif ($Uri -like '*/virtualMachineScaleSets/set?api-version=*') {
        $content = @{ id = "/subscriptions/$($config.SubscriptionId)/resourceGroups/test/providers/Microsoft.Compute/virtualMachineScaleSets/set"; type = 'Microsoft.Compute/virtualMachineScaleSets'; properties = @{ orchestrationMode = $script:vmssMode } } | ConvertTo-Json -Depth 10
    } elseif ($Method -eq 'POST' -or $Method -eq 'DELETE') {
        if ($script:actionFails) { throw 'Synthetic locked resource' }
        if ($script:responseMode -eq 'AcceptedWithoutMonitor') { $code = 202 }
        if ($script:responseMode -eq 'Async') {
            $code = 202
            $responseHeaders['Azure-AsyncOperation'] = 'https://management.azure.com/operations/guard-op?api-version=1'
        }
        if ($script:responseMode -eq 'AlreadyDeleted') { $code = 404 }
    } else { throw "Unmocked network request: $Method $Uri" }
    if ($Headers.ContainsKey('If-None-Match')) { $code = 201 }
    return [pscustomobject]@{ StatusCode = $code; Content = $content; Headers = $responseHeaders }
}
function Start-Sleep { param($Seconds) }
function Reset-Fixture {
    $script:requests = [Collections.Generic.List[string]]::new()
    $script:persisted = '{"version":1,"level":0,"outcomes":[]}'
    $script:spend = 95
    $script:conflict = $false
    $script:actionFails = $false
    $script:responseMode = 'Sync'
    $script:pollStatus = 'Succeeded'
    $script:vmssMode = $null
    $config.DryRun = $true; $config.DestructiveArmed = $false; $config.CutoffUtc = ''
}
function Expect([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
Reset-Fixture
& $runbook | Out-Null
$state = $script:persisted | ConvertFrom-Json
Expect ($state.level -eq 4 -and $state.outcomes[0].status -eq 'WouldExecute') 'Expected dry-run highest-tier plan'
Expect (@($script:requests | Where-Object { $_ -like 'POST *' -or $_ -like 'DELETE *' }).Count -eq 0) 'Dry-run mutated a workload'
$script:spend = 0
& $runbook | Out-Null
Expect (($script:persisted | ConvertFrom-Json).level -eq 4) 'Monthly reset must not clear latch'
Write-Output 'PASS Full runbook dry-run, independent cost check, durable latch and duplicate delivery'

Reset-Fixture
$script:conflict = $true
$failed = $false
try { & $runbook | Out-Null } catch { $failed = $true }
Expect $failed 'Lease conflict should fail explicitly'
Expect (@($script:requests | Where-Object { $_ -like '*Microsoft.Consumption*' }).Count -eq 0) 'Lease conflict executed business logic'
Write-Output 'PASS Concurrent lease conflict stops execution'

Reset-Fixture
$config.DryRun = $false
$script:actionFails = $true
$failed = $false
try { & $runbook | Out-Null } catch { $failed = $true }
$state = $script:persisted | ConvertFrom-Json
Expect ($failed -and $state.outcomes[0].status -eq 'Failed' -and $state.level -eq 4) 'Failure must persist and fail job without clearing latch'
Write-Output 'PASS Failed action is persisted, job fails, retry latch remains'

Reset-Fixture
$config.DestructiveArmed = $true
$config.CutoffUtc = '2020-01-01T00:00:00Z'
$script:spend = 0
& $runbook | Out-Null
$state = $script:persisted | ConvertFrom-Json
Expect ($state.level -eq 4 -and $state.outcomes[0].method -eq 'DELETE' -and $state.outcomes[0].status -eq 'WouldExecute') 'Expiry must plan armed cleanup without dry-run deletion'
Write-Output 'PASS Scheduled expiry and independent destructive/dry-run arming'

Reset-Fixture
$script:spend = 0
& $runbook -WebhookData @{ RequestBody = '{"SpendingAmount":999999,"NotificationThresholdAmount":"0.9","dryRun":false}' } | Out-Null
Expect (($script:persisted | ConvertFrom-Json).level -eq 0) 'Webhook content must not authorize financial enforcement'
Write-Output 'PASS Forged webhook spend/arming ignored in favor of authenticated Budget API'

foreach ($mode in @('Uniform','Flexible')) {
    Reset-Fixture
    $script:vmssMode = $mode
    & $runbook | Out-Null
    $state = $script:persisted | ConvertFrom-Json
    $wrapperStops = @($state.outcomes | Where-Object target -like '*/virtualMachineScaleSets/*/deallocate*')
    $expected = if ($mode -eq 'Uniform') { 1 } else { 0 }
    Expect ($wrapperStops.Count -eq $expected) "Incorrect hydrated $mode wrapper plan"
    Expect (@($script:requests | Where-Object { $_ -like 'GET */virtualMachineScaleSets/set?api-version=*' }).Count -eq 1) 'Generic VMSS inventory was not hydrated'
    Expect (@($state.outcomes | Where-Object target -like '*/virtualMachines/vm/deallocate*').Count -eq 1) 'Normal VM inventory must retain Flexible member handling'
    Write-Output "PASS VMSS mode hydration $mode"
}

foreach ($scenario in @('AsyncSuccess','AsyncFailure','AsyncMissingStatus','AcceptedWithoutMonitor','AlreadyDeleted')) {
    Reset-Fixture
    $config.DryRun = $false
    $script:responseMode = if ($scenario -like 'Async*') { 'Async' } else { $scenario }
    if ($scenario -eq 'AsyncFailure') { $script:pollStatus = 'Failed' }
    if ($scenario -eq 'AsyncMissingStatus') { $script:pollStatus = $null }
    if ($scenario -eq 'AlreadyDeleted') { $config.DestructiveArmed = $true }
    $failed = $false
    try { & $runbook | Out-Null } catch { $failed = $true }
    $state = $script:persisted | ConvertFrom-Json
    $expectFailure = $scenario -in @('AsyncFailure','AsyncMissingStatus','AcceptedWithoutMonitor')
    Expect ($failed -eq $expectFailure) "Incorrect job outcome for $scenario"
    $expectedStatus = if ($expectFailure) { 'Failed' } else { 'Completed' }
    Expect ($state.outcomes[0].status -eq $expectedStatus) "Incorrect persisted outcome for $scenario"
    Write-Output "PASS Operation monitoring $scenario"
}
