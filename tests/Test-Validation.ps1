$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\scripts\Guard.Validation.ps1"
foreach ($message in @(
    'ERROR: {"error":{"code":"ResourceNotFound","message":"Missing resource"}}',
    'ERROR: (RoleAssignmentDoesNotExist) Missing assignment',
    'ERROR: Not Found({"error":{"code":"RoleAssignmentNotFound","message":"Assignment missing"}})',
    'ERROR: {"code":"404","message":"Budget missing"}',
    'ERROR: Not Found({"error":{"code":"DeploymentNotFound","message":"Deployment missing"}})',
    'ERROR: Not Found',
    'Azure CLI failed (rest --method get): ERROR: Not Found'
)) {
    if (-not (Test-GuardArmAbsence $message)) { throw "Expected explicit ARM absence: $message" }
}
Write-Output 'PASS Explicit ARM not-found codes accepted'
foreach ($message in @(
    'ERROR: AADSTS700016: Application was not found in the directory',
    'ERROR: {"code":"SubscriptionNotFound","message":"Subscription not found"}',
    'ERROR: {"code":"404","innerError":{"code":"SubscriptionNotFound"}}',
    'ERROR: (AuthorizationFailed) User was not found',
    'ERROR: InvalidAuthenticationToken: Not Found'
)) {
    if (Test-GuardArmAbsence $message) { throw "Authentication/subscription failure counted as absence: $message" }
}
Write-Output 'PASS Authentication and subscription errors never prove cleanup'
foreach ($message in @('ERROR: InternalServerError', 'ERROR: user not found', 'ERROR: request timed out', 'ERROR: Not Found {"code":"InvalidApiVersionParameter"}', '')) {
    if (Test-GuardArmAbsence $message) { throw "Unknown error counted as absence: $message" }
}
Write-Output 'PASS Unknown failures do not prove cleanup'
