[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][guid]$TenantId,
    [Parameter(Mandatory)][string]$NotificationEmail,
    [string]$Location = 'eastus',
    [Parameter(Mandatory)][string]$EvidenceDirectory,
    [switch]$ValidateDisposableStop
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Guard.Validation.ps1"
$azureCli = Get-Command az -CommandType Application | Select-Object -First 1 -ExpandProperty Source
$root = Split-Path $PSScriptRoot
$subscription = $SubscriptionId.ToString()
$scope = "/subscriptions/$subscription"
$prefix = "sgv-$([guid]::NewGuid().ToString('N').Substring(0,10))"
$controller = "$prefix-controller"
$workload = "$prefix-workload"
$arm = 'https://management.azure.com'
$manifest = [ordered]@{
    prefix = $prefix; startedUtc = [datetime]::UtcNow.ToString('o')
    subscription = $subscription; tenant = $TenantId.ToString()
    providers = @(); objects = @(); checks = @(); cleanup = @()
}
[void](New-Item -ItemType Directory -Force -Path $EvidenceDirectory)
$manifestPath = Join-Path $EvidenceDirectory 'manifest.local.json'
function Save-Manifest { $manifest | ConvertTo-Json -Depth 40 | Set-Content -LiteralPath $manifestPath -Encoding utf8 }
function Get-ArmGuid([string[]]$Parts) {
    # ARM guid() is RFC 4122 v5 using this fixed namespace and hyphen-joined arguments.
    $namespace = ([guid]'11fb06fb-712d-4ddd-98c7-e71bbd588830').ToByteArray()
    foreach ($pair in @(@(0,3),@(1,2),@(4,5),@(6,7))) {
        $temp = $namespace[$pair[0]]; $namespace[$pair[0]] = $namespace[$pair[1]]; $namespace[$pair[1]] = $temp
    }
    $sha = [Security.Cryptography.SHA1]::Create()
    try { $hash = $sha.ComputeHash([byte[]]($namespace + [Text.Encoding]::UTF8.GetBytes(($Parts -join '-')))) }
    finally { $sha.Dispose() }
    $bytes = [byte[]]$hash[0..15]
    $bytes[6] = ($bytes[6] -band 15) -bor 80
    $bytes[8] = ($bytes[8] -band 63) -bor 128
    foreach ($pair in @(@(0,3),@(1,2),@(4,5),@(6,7))) {
        $temp = $bytes[$pair[0]]; $bytes[$pair[0]] = $bytes[$pair[1]]; $bytes[$pair[1]] = $temp
    }
    return ([guid]::new($bytes)).ToString()
}
function Track([string]$Id, [string]$Kind) {
    if ($Id -notin @($manifest.objects.id)) {
        $manifest.objects += @{ id = $Id; kind = $Kind }
        Save-Manifest
    }
}
function Az {
    param([string[]]$Arguments)
    $output = & $azureCli @Arguments --subscription $subscription --only-show-errors 2>&1 | Out-String
    if ($LASTEXITCODE) { throw "Azure CLI failed ($($Arguments[0..([Math]::Min(2,$Arguments.Count-1))] -join ' ')): $output" }
    return $output
}
function Json([string[]]$Arguments) { (Az ($Arguments + @('--output','json'))) | ConvertFrom-Json }
function Rest([string]$Method, [string]$Path) { Az @('rest','--method',$Method,'--url',"$arm$Path",'--output','none') | Out-Null }
function Absent([string]$Path) {
    $result = & $azureCli rest --method get --url "$arm$Path" --subscription $subscription --only-show-errors --output none 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0) { return $false }
    if (Test-GuardArmAbsence $result) { return $true }
    throw "Unable to verify absence: $result"
}
function Snapshot {
    $allResources = @()
    foreach ($rg in @($controller, $workload)) {
        if ((Az @('group','exists','--name',$rg,'--output','tsv')).Trim() -eq 'true') {
            $resources = @(Json @('resource','list','--resource-group',$rg))
            $allResources += $resources
            foreach ($resource in $resources) { Track $resource.id 'Resource' }
            foreach ($deploymentRecord in @(Json @('deployment','group','list','--resource-group',$rg))) { Track $deploymentRecord.id 'GroupDeployment' }
        }
    }
    $roles = @(Json @('role','definition','list','--name',"$prefix workload guard"))
    foreach ($role in $roles) { Track $role.id 'RoleDefinition' }
    $account = @($allResources | Where-Object type -eq 'Microsoft.Automation/automationAccounts')
    $identities = @()
    if ((Az @('group','exists','--name',$controller,'--output','tsv')).Trim() -eq 'true') {
        $identities = @(Json @('identity','list','--resource-group',$controller))
    }
    $principals = @($identities | ForEach-Object principalId)
    foreach ($item in $account) {
        $detail = Json @('resource','show','--ids',$item.id)
        $principals += $detail.identity.principalId
    }
    foreach ($workflow in @($allResources | Where-Object type -eq 'Microsoft.Logic/workflows')) {
        $detail = Json @('resource','show','--ids',$workflow.id)
        $principals += $detail.identity.principalId
        Track "$($workflow.id)/triggers/manual" 'WorkflowChild'
        foreach ($child in @('versions','runs')) {
            $entries = Json @('rest','--method','get','--url',"$arm$($workflow.id)/${child}?api-version=2016-06-01")
            foreach ($entry in $entries.value) { Track $entry.id 'WorkflowChild' }
        }
    }
    foreach ($storage in @($allResources | Where-Object type -eq 'Microsoft.Storage/storageAccounts')) {
        Track "$($storage.id)/blobServices/default" 'StorageChild'
        Track "$($storage.id)/blobServices/default/containers/guard" 'StorageChild'
        Track "https://$($storage.name).blob.core.windows.net/guard/trip.json" 'StateBlob'
    }
    if ($principals.Count) {
        $manifest['principals'] = $principals
        Save-Manifest
        foreach ($assignment in @(Json @('role','assignment','list','--all'))) {
            if ($assignment.principalId -in $principals) { Track $assignment.id 'RoleAssignment' }
        }
        foreach ($item in $account) {
            foreach ($child in @('runbooks','variables','schedules','jobSchedules','jobs')) {
                try {
                    $children = Json @('rest','--method','get','--url',"$arm$($item.id)/${child}?api-version=2023-11-01")
                    foreach ($entry in $children.value) { Track $entry.id 'AutomationChild' }
                } catch {
                    if (-not (Test-GuardArmAbsence $_.Exception.Message)) { throw }
                    $manifest.checks += @{ name = 'InventoryCollectionNotFound'; id = "$($item.id)/$child" }
                }
            }
        }
    }
    Save-Manifest
}
$failure = $null
$cleanupEnabled = $false
try {
    $account = Json @('account','show')
    if ($account.id -ne $subscription -or $account.tenantId -ne $TenantId.ToString() -or $account.state -ne 'Enabled') { throw 'Target subscription/tenant mismatch' }
    foreach ($rg in @($controller, $workload)) {
        if ((Az @('group','exists','--name',$rg,'--output','tsv')).Trim() -ne 'false') { throw 'Disposable RG already exists; refusing reuse' }
        Track "$scope/resourceGroups/$rg" 'ResourceGroup'
    }
    Track "$scope/providers/Microsoft.Consumption/budgets/$prefix-monthly" 'Budget'
    foreach ($name in @($prefix, "$prefix-policies")) { Track "$scope/providers/Microsoft.Resources/deployments/$name" 'SubscriptionDeployment' }
    foreach ($name in @('vmss','app','sql','apim','aml')) { Track "$scope/providers/Microsoft.Authorization/policyDefinitions/$prefix-$name" 'PolicyDefinition' }
    Track "$scope/providers/Microsoft.Authorization/policySetDefinitions/$prefix-trial" 'PolicySet'
    Track "$scope/providers/Microsoft.Authorization/roleDefinitions/$(Get-ArmGuid @($scope,$prefix,'runtime-v1'))" 'RoleDefinition'
    Track "$scope/providers/Microsoft.Authorization/roleAssignments/$(Get-ArmGuid @($scope,$controller,'cost-reader'))" 'RoleAssignment'
    $preflightVersions = @{ Budget = '2024-08-01'; PolicySet = '2023-04-01'; PolicyDefinition = '2023-04-01'; SubscriptionDeployment = '2022-09-01'; RoleDefinition = '2022-04-01'; RoleAssignment = '2022-04-01' }
    foreach ($entry in $manifest.objects) {
        if ($preflightVersions.ContainsKey($entry.kind) -and -not (Absent "$($entry.id)?api-version=$($preflightVersions[$entry.kind])")) {
            throw "Planned validation object already exists: $($entry.id)"
        }
    }
    if (@(Json @('role','definition','list','--name',"$prefix workload guard")).Count) { throw 'Planned validation role already exists' }
    $cleanupEnabled = $true
    foreach ($provider in @('Microsoft.Automation','Microsoft.Storage','Microsoft.Web','Microsoft.Logic','Microsoft.Insights','Microsoft.Consumption','Microsoft.PolicyInsights','Microsoft.Compute','Microsoft.Network')) {
        $before = Json @('provider','show','--namespace',$provider)
        $manifest.providers += @{ namespace = $provider; before = $before.registrationState }
        Save-Manifest
    }
    foreach ($provider in $manifest.providers) {
        if ($provider.before -ne 'Registered') { Az @('provider','register','--namespace',$provider.namespace,'--wait','--output','none') | Out-Null }
    }
    Az @('group','create','--name',$workload,'--location',$Location,'--tags',"guardValidation=$prefix",'--output','none') | Out-Null
    $parameters = @{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = @{
            namePrefix = @{ value = $prefix }; location = @{ value = $Location }
            notificationEmail = @{ value = $NotificationEmail }
            budgetAmount = @{ value = 100 }
            workloadResourceGroup = @{ value = $workload }
            useDeploymentScript = @{ value = $false }
            dryRun = @{ value = $true }; destructiveArmed = @{ value = $false }
            cutoffUtc = @{ value = [datetime]::UtcNow.AddMinutes(-5).ToString('yyyy-MM-ddTHH:mm:ssZ') }
        }
    }
    $parameterPath = Join-Path $EvidenceDirectory 'parameters.local.json'
    $parameters | ConvertTo-Json -Depth 10 | Set-Content $parameterPath
    $deployment = Json @('deployment','sub','create','--name',$prefix,'--location',$Location,'--template-file',"$root\azuredeploy.json",'--parameters',"@$parameterPath")
    $manifest.checks += @{ name = 'SubscriptionDeployment'; status = $deployment.properties.provisioningState }
    Save-Manifest
    Snapshot
    & "$PSScriptRoot\Initialize-Guard.ps1" -SubscriptionId $SubscriptionId -ControllerResourceGroup $controller
    $manifest.checks += @{ name = 'LocalBootstrap'; status = 'Succeeded' }
    Save-Manifest
    $assignment = @(Json @('policy','assignment','list','--scope',"$scope/resourceGroups/$workload") | Where-Object displayName -eq "$prefix isolated validation")
    if ($assignment.Count -ne 1) { throw 'Expected exactly one isolated guard policy assignment' }
    $assignmentId = $assignment[0].id
    Track $assignmentId 'Resource'
    $password = "G!$([guid]::NewGuid().ToString('N'))a2"
    $probeFailures = @()
    foreach ($sku in @('Standard_NC6s_v3','Standard_B1s')) {
        for ($attempt = 0; $attempt -lt 12; $attempt++) {
            $output = & $azureCli deployment group validate --subscription $subscription --resource-group $workload --name "validate-$sku" --template-file "$root\tests\fixtures\vm-validation.bicep" --parameters "vmSize=$sku" "adminPassword=$password" --only-show-errors --output json 2>&1 | Out-String
            $ok = $LASTEXITCODE -eq 0
            $ourDenial = $output -match 'RequestDisallowedByPolicy' -and $output -match 'cccc23c7-8427-4f53-ad12-b6a63eb452b3' -and $output -match [regex]::Escape($assignmentId)
            if ($sku -eq 'Standard_B1s' -or $ourDenial) { break }
            Start-Sleep -Seconds 30
        }
        $output | Set-Content (Join-Path $EvidenceDirectory "sku-$sku.local.log")
        $manifest.checks += @{ name = "Validate-$sku"; validationSucceeded = $ok; ourPolicyDenied = $ourDenial }
        Save-Manifest
        if ($sku -like 'Standard_N*' -and -not $ourDenial) { $probeFailures += 'N-series validation did not prove denial by our exact isolated policy assignment' }
        if ($sku -eq 'Standard_B1s' -and -not $ok) { $probeFailures += 'Allowed VM configuration did not pass ARM validation; see exact error evidence' }
    }
    # Policy probes are complete. Remove OUR assignment only: a no-profile VMSS has no SKU to allowlist.
    Rest 'DELETE' "$assignmentId`?api-version=2024-04-01"
    if (-not (Absent "$assignmentId`?api-version=2024-04-01")) { throw 'Disposable policy assignment remains after policy probe phase' }
    $manifest.checks += @{ name = 'RuntimeFixturePolicyPhase'; status = 'OwnAssignmentRemoved'; inheritedPoliciesUnchanged = $true }
    $expectedStops = @()
    $scaleSetId = $null
    try {
        for ($i = 0; $i -lt 12; $i++) {
            try {
                $fixture = Json @('deployment','group','create','--resource-group',$workload,'--name','empty-scale-set','--template-file',"$root\tests\fixtures\empty-scale-set.bicep")
                break
            } catch {
                if ($i -eq 11 -or $_.Exception.Message -notmatch 'RequestDisallowedByPolicy' -or $_.Exception.Message -notmatch [regex]::Escape($assignmentId)) { throw }
                $manifest.checks += @{ name = 'DeletedAssignmentPropagation'; attempt = $i + 1 }
                Save-Manifest
                Start-Sleep -Seconds 30
            }
        }
        $scaleSetId = $fixture.properties.outputs.resourceId.value
        Track $scaleSetId 'Resource'
        $scaleSet = Json @('rest','--method','get','--url',"$arm$scaleSetId`?api-version=2024-07-01")
        $instances = Json @('rest','--method','get','--url',"$arm$scaleSetId/virtualMachines?api-version=2024-07-01")
        if ($scaleSet.properties.virtualMachineProfile -or ($null -ne $scaleSet.sku.capacity -and $scaleSet.sku.capacity -ne 0) -or @($instances.value).Count) { throw 'Fixture is not an empty, no-profile scale set' }
        if (@(Json @('resource','list','--resource-group',$workload) | Where-Object type -eq 'Microsoft.Insights/autoscaleSettings').Count) { throw 'Unexpected autoscale resource' }
        $manifest.checks += @{ name = 'SupportedStopTarget'; status = 'Blocked'; reason = 'Empty Flexible wrapper has no member VMs; it is not a stop target' }
        $manifest.checks += @{ name = 'EmptyScaleSetDeployment'; status = 'Succeeded'; instanceCount = 0; observedCapacity = $scaleSet.sku.capacity; scalingProfile = $false; autoscale = $false }
    } catch {
        if ($_.Exception.Message -notmatch 'RequestDisallowedByPolicy|SkuNotAvailable|OperationNotAllowed|QuotaExceeded') { throw }
        $manifest.checks += @{ name = 'EmptyScaleSetDeployment'; status = 'Blocked'; detail = $_.Exception.Message }
        $probeFailures += 'Supported-target planning blocked by empty scale-set deployment failure'
    }
    $siteId = $null
    if ($ValidateDisposableStop) {
        try {
            Az @('deployment','group','create','--resource-group',$workload,'--name','free-workload','--template-file',"$root\tests\fixtures\workload.bicep",'--output','none') | Out-Null
            $sites = @(Json @('resource','list','--resource-group',$workload,'--resource-type','Microsoft.Web/sites'))
            if ($sites.Count -ne 1) { throw 'Expected exactly one disposable Web App' }
            $siteId = $sites[0].id
            $expectedStops += "$siteId/stop?"
            $manifest.checks += @{ name = 'FreeAppServiceDeployment'; status = 'Succeeded' }
        } catch {
            if ($_.Exception.Message -notmatch 'InternalSubscriptionIsOverQuotaForSku') { throw }
            $manifest.checks += @{ name = 'FreeAppServiceDeployment'; status = 'Blocked'; detail = $_.Exception.Message }
            $probeFailures += 'Optional disposable Web App stop blocked by F1 quota'
        }
    } else { $manifest.checks += @{ name = 'DisposableWebAppStop'; status = 'Skipped'; reason = 'Optional probe not requested' } }
    Save-Manifest
    $automation = $deployment.properties.outputs.automationAccount.value
    $accountId = "$scope/resourceGroups/$controller/providers/Microsoft.Automation/automationAccounts/$automation"
    $job = [guid]::NewGuid().ToString()
    Track "$accountId/jobs/$job" 'AutomationChild'
    $jobBody = Join-Path $EvidenceDirectory 'job.local.json'
    '{"properties":{"runbook":{"name":"SpendingGuard"},"parameters":{}}}' | Set-Content $jobBody
    Az @('rest','--method','put','--url',"$arm$accountId/jobs/${job}?api-version=2023-11-01",'--body',"@$jobBody",'--output','none') | Out-Null
    $jobResult = $null
    for ($i = 0; $i -lt 80; $i++) {
        Start-Sleep -Seconds 15
        $jobResult = Json @('rest','--method','get','--url',"$arm$accountId/jobs/${job}?api-version=2023-11-01")
        if ($jobResult.properties.status -in @('Completed','Failed','Stopped','Suspended')) { break }
    }
    $manifest.checks += @{ name = 'ActualAutomationDryRun'; status = $jobResult.properties.status }
    $jobResult | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $EvidenceDirectory 'job-result.local.json')
    $streams = Json @('rest','--method','get','--url',"$arm$accountId/jobs/$job/streams?api-version=2023-11-01")
    $streams | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $EvidenceDirectory 'job-streams.local.json')
    Save-Manifest
    if ($jobResult.properties.status -ne 'Completed') { throw "Automation dry-run status: $($jobResult.properties.status)" }
    function Assert-DryRunOutput([string]$JobId) {
        $output = Az @('rest','--method','get','--url',"$arm$accountId/jobs/$JobId/output?api-version=2023-11-01",'--output','tsv')
        $output | Set-Content (Join-Path $EvidenceDirectory "job-$JobId-output.local.log")
        if ($output -notmatch '"level"\s*:\s*4' -or $output -notmatch '"dryRun"\s*:\s*true') { throw 'Completed job did not prove highest-tier dry-run evaluation' }
        foreach ($target in $expectedStops) {
            if ($output -notmatch [regex]::Escape("DryRun POST $target") -or $output -notmatch '"status"\s*:\s*"WouldExecute"') {
                throw 'Completed job did not prove dry-run stop planning for the disposable target'
            }
        }
    }
    Assert-DryRunOutput $job
    $planStatus = if ($expectedStops.Count) { 'ExpectedTier4StopObserved' } else { 'Tier4ObservedWithoutSupportedTarget' }
    $manifest.checks += @{ name = 'ManualDryRunPlan'; status = $planStatus }
    Save-Manifest
    if ($ValidateDisposableStop -and $siteId) { & "$PSScriptRoot\Test-DisposableStop.ps1" -SubscriptionId $SubscriptionId -ManifestPath $manifestPath }
    $actionGroup = Json @('rest','--method','get','--url',"$arm$scope/resourceGroups/$controller/providers/Microsoft.Insights/actionGroups/spending-guard?api-version=2023-01-01")
    $receiver = $actionGroup.properties.logicAppReceivers[0]
    $workflowId = "$scope/resourceGroups/$controller/providers/Microsoft.Logic/workflows/budget-trigger"
    if ($receiver.resourceId -ne $workflowId -or ([uri]$receiver.callbackUrl).DnsSafeHost -notlike '*.logic.azure.com') { throw 'Unexpected disposable callback target' }
    $invokedAt = [datetimeoffset]::UtcNow.AddSeconds(-5)
    try { [void](Invoke-WebRequest -Method Post -Uri $receiver.callbackUrl -ContentType 'application/json' -Body '{}' -TimeoutSec 60) }
    catch { throw 'Disposable Logic App callback request failed; callback URL intentionally omitted' }
    $bridgeRun = $null
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Seconds 15
        $runs = Json @('rest','--method','get','--url',"$arm$workflowId/runs?api-version=2016-06-01")
        $bridgeRun = @($runs.value | Where-Object { [datetimeoffset]$_.properties.startTime -ge $invokedAt }) | Select-Object -First 1
        if ($bridgeRun -and $bridgeRun.properties.status -in @('Succeeded','Failed','Cancelled','TimedOut')) { break }
    }
    $bridgeStatus = if ($bridgeRun) { $bridgeRun.properties.status } else { 'NoRunObserved' }
    $manifest.checks += @{ name = 'ActualLogicAppCallback'; status = $bridgeStatus }
    Save-Manifest
    if ($bridgeStatus -ne 'Succeeded') { throw "Logic App managed-identity job bridge: $bridgeStatus" }
    $bridgeJobId = [string]$bridgeRun.properties.outputs.jobName.value
    $parsedJobId = [guid]::Empty
    if (-not [guid]::TryParse($bridgeJobId, [ref]$parsedJobId)) { throw 'Workflow did not report the ARM job resource name' }
    Track "$accountId/jobs/$bridgeJobId" 'AutomationChild'
    $bridgeJob = $null
    for ($i = 0; $i -lt 80; $i++) {
        Start-Sleep -Seconds 15
        $bridgeJob = Json @('rest','--method','get','--url',"$arm$accountId/jobs/${bridgeJobId}?api-version=2023-11-01")
        if ($bridgeJob.properties.status -in @('Completed','Failed','Stopped','Suspended')) { break }
    }
    $manifest.checks += @{ name = 'LogicAppStartedAutomationJob'; status = $bridgeJob.properties.status }
    Save-Manifest
    if ($bridgeJob.properties.status -ne 'Completed') { throw "Bridge-started runbook job did not complete: $($bridgeJob.properties.status)" }
    Assert-DryRunOutput $bridgeJobId
    $manifest.checks += @{ name = 'BridgeDryRunPlan'; status = $planStatus }
    if ($scaleSetId) {
        $scaleSet = Json @('rest','--method','get','--url',"$arm$scaleSetId`?api-version=2024-07-01")
        $instances = Json @('rest','--method','get','--url',"$arm$scaleSetId/virtualMachines?api-version=2024-07-01")
        if ($scaleSet.properties.virtualMachineProfile -or ($null -ne $scaleSet.sku.capacity -and $scaleSet.sku.capacity -ne 0) -or @($instances.value).Count) { throw 'Scale-set fixture changed from zero instances' }
        if (@(Json @('resource','list','--resource-group',$workload) | Where-Object type -eq 'Microsoft.Insights/autoscaleSettings').Count) { throw 'Unexpected autoscale resource after jobs' }
        $manifest.checks += @{ name = 'FinalScaleSetInstanceCount'; count = 0; observedCapacity = $scaleSet.sku.capacity; autoscale = $false }
    }
    Save-Manifest
    if ($probeFailures.Count) { throw ($probeFailures -join '; ') }
} catch {
    $failure = $_
    $manifest.checks += @{ name = 'Failure'; detail = $_.Exception.Message }
    Save-Manifest
} finally {
    if ($cleanupEnabled) {
    # Snapshot partial creations before removing identities or their resource groups.
    $cleanupFailures = @()
    try { Snapshot } catch { $cleanupFailures += "Inventory incomplete: $($_.Exception.Message)"; Save-Manifest }
    foreach ($workflow in @($manifest.objects | Where-Object { $_.id -match '/Microsoft.Logic/workflows/[^/]+$' })) {
        try {
            Rest 'POST' "$($workflow.id)/disable?api-version=2016-06-01"
            $runs = Json @('rest','--method','get','--url',"$arm$($workflow.id)/runs?api-version=2016-06-01")
            foreach ($run in $runs.value) {
                Track $run.id 'WorkflowChild'
                if ($run.properties.status -notin @('Succeeded','Failed','Cancelled','TimedOut','Skipped')) {
                    Rest 'POST' "$($run.id)/cancel?api-version=2016-06-01"
                    for ($i = 0; $i -lt 40; $i++) {
                        $runState = Json @('rest','--method','get','--url',"$arm$($run.id)?api-version=2016-06-01")
                        if ($runState.properties.status -in @('Succeeded','Failed','Cancelled','TimedOut','Skipped')) { break }
                        Start-Sleep -Seconds 3
                    }
                    if ($runState.properties.status -notin @('Succeeded','Failed','Cancelled','TimedOut','Skipped')) { throw 'Disposable workflow run did not quiesce' }
                }
            }
        }
        catch { $cleanupFailures += "Disable disposable workflow: $($_.Exception.Message)" }
    }
    $disabledSchedule = Join-Path $EvidenceDirectory 'disabled-schedule.local.json'
    '{"properties":{"isEnabled":false}}' | Set-Content $disabledSchedule
    foreach ($entry in @($manifest.objects | Where-Object { $_.id -match '/automationAccounts/[^/]+/schedules/HourlyGuard$' })) {
        try {
            Az @('rest','--method','patch','--url',"$arm$($entry.id)?api-version=2023-11-01",'--body',"@$disabledSchedule",'--output','none') | Out-Null
            $schedule = Json @('rest','--method','get','--url',"$arm$($entry.id)?api-version=2023-11-01")
            if ($schedule.properties.isEnabled) { throw 'Disposable hourly schedule is still enabled' }
        } catch { $cleanupFailures += "Disable disposable schedule: $($_.Exception.Message)" }
    }
    foreach ($entry in @($manifest.objects | Where-Object { $_.id -match '/automationAccounts/[^/]+/jobSchedules/[^/]+$' })) {
        try { Rest 'DELETE' "$($entry.id)?api-version=2023-11-01" }
        catch { $cleanupFailures += "Remove disposable job schedule: $($_.Exception.Message)" }
    }
    foreach ($entry in @($manifest.objects | Where-Object { $_.id -match '/Microsoft.Automation/automationAccounts/[^/]+$' })) {
        try {
            $jobs = Json @('rest','--method','get','--url',"$arm$($entry.id)/jobs?api-version=2023-11-01")
            foreach ($job in $jobs.value) { Track $job.id 'AutomationChild' }
        } catch { $cleanupFailures += "Final job inventory: $($_.Exception.Message)" }
    }
    foreach ($jobEntry in @($manifest.objects | Where-Object { $_.id -match '/automationAccounts/[^/]+/jobs/[^/]+$' })) {
        try {
            $jobState = Json @('rest','--method','get','--url',"$arm$($jobEntry.id)?api-version=2023-11-01")
            if ($jobState.properties.status -notin @('Completed','Failed','Stopped')) {
                Rest 'POST' "$($jobEntry.id)/stop?api-version=2023-11-01"
                $manifest.cleanup += @{ id = $jobEntry.id; stopRequested = $true }
                for ($i = 0; $i -lt 40; $i++) {
                    Start-Sleep -Seconds 3
                    $jobState = Json @('rest','--method','get','--url',"$arm$($jobEntry.id)?api-version=2023-11-01")
                    if ($jobState.properties.status -in @('Completed','Failed','Stopped')) { break }
                }
                if ($jobState.properties.status -notin @('Completed','Failed','Stopped')) { throw 'Disposable job did not stop' }
            }
        } catch { $cleanupFailures += "Stop disposable job: $($_.Exception.Message)" }
    }
    foreach ($entry in @($manifest.objects | Where-Object kind -eq 'RoleAssignment')) {
        try {
            $path = "$($entry.id)?api-version=2022-04-01"
            if (-not (Absent $path)) { Rest 'DELETE' $path }
        } catch { $cleanupFailures += $_.Exception.Message }
    }
    foreach ($rg in @($workload, $controller)) {
        try {
            if ((Az @('group','exists','--name',$rg,'--output','tsv')).Trim() -eq 'true') { Az @('group','delete','--name',$rg,'--yes','--output','none') | Out-Null }
            $absent = (Az @('group','exists','--name',$rg,'--output','tsv')).Trim() -eq 'false'
            $manifest.cleanup += @{ id = "$scope/resourceGroups/$rg"; absent = $absent; childrenRemovedWithGroup = $true }
            if (-not $absent) { throw "RG remains: $rg" }
        } catch { $cleanupFailures += $_.Exception.Message }
    }
    $versions = @{ Budget = '2024-08-01'; PolicySet = '2023-04-01'; PolicyDefinition = '2023-04-01'; RoleDefinition = '2022-04-01'; SubscriptionDeployment = '2022-09-01'; RoleAssignment = '2022-04-01' }
    foreach ($kind in @('Budget','PolicySet','PolicyDefinition','RoleDefinition','RoleAssignment','SubscriptionDeployment')) {
        foreach ($entry in @($manifest.objects | Where-Object kind -eq $kind)) {
            try {
                $path = "$($entry.id)?api-version=$($versions[$kind])"
                if (-not (Absent $path)) { Rest 'DELETE' $path }
                $absent = $false
                for ($i = 0; $i -lt 20; $i++) {
                    $absent = Absent $path
                    if ($absent) { break }
                    Start-Sleep -Seconds 3
                }
                $manifest.cleanup += @{ id = $entry.id; absent = $absent }
                if (-not $absent) { throw "Object remains: $($entry.id)" }
            } catch { $cleanupFailures += $_.Exception.Message }
        }
    }
    # Registration is shared state. Restore only providers this test registered and only if no resources remain in the subscription.
    foreach ($provider in @($manifest.providers | Where-Object { $_.before -in @('NotRegistered','Unregistered') })) {
        try {
            $remaining = @(Json @('resource','list') | Where-Object { $_.type.StartsWith("$($provider.namespace)/", [StringComparison]::OrdinalIgnoreCase) })
            if ($remaining.Count -eq 0) {
                Az @('provider','unregister','--namespace',$provider.namespace,'--wait','--output','none') | Out-Null
                $state = (Json @('provider','show','--namespace',$provider.namespace)).registrationState
                $restored = $state -in @('NotRegistered','Unregistered')
                $manifest.cleanup += @{ provider = $provider.namespace; restored = $restored; state = $state }
                if (-not $restored) { throw "Provider registration not restored: $($provider.namespace)" }
            } else {
                $manifest.cleanup += @{ provider = $provider.namespace; sharedRegistrationRetained = $true; reason = 'Other resources present; unsafe to unregister' }
            }
        } catch { $cleanupFailures += $_.Exception.Message }
    }
    $manifest.cleanup += @{ errors = $cleanupFailures }
    $manifest.finishedUtc = [datetime]::UtcNow.ToString('o')
    Save-Manifest
    if ($cleanupFailures.Count) { throw "CLEANUP INCOMPLETE. Inspect $manifestPath : $($cleanupFailures -join '; ')" }
    } else {
        $manifest.cleanup += @{ skipped = 'Read-only preflight failed before any Azure write' }
        Save-Manifest
    }
}
if ($failure) { throw $failure }
Write-Output "Validation finished and cleanup verified. Private evidence: $manifestPath"
