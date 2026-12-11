$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
Push-Location $root
try {
    & az bicep build --file infra\main.bicep --outfile azuredeploy.json
    if ($LASTEXITCODE) { throw 'Bicep build failed' }
    & "$root\tests\Test-Guard.ps1"
    & "$root\tests\Test-Runbook.ps1"
    & "$root\tests\Test-Validation.ps1"
    $source = (Get-Content "$root\src\Guard.Runbook.ps1" -Raw).Replace('__CORE__', (Get-Content "$root\src\Guard.Core.ps1" -Raw))
    $tokens = $null; $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
    foreach ($file in Get-ChildItem "$root\scripts" -Filter '*.ps1') {
        [void][Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
        if ($errors.Count) { throw ($errors | Out-String) }
    }
    $bash = 'C:\Program Files\Git\bin\bash.exe'
    if (Test-Path $bash) {
        & $bash -n "$root\infra\bootstrap.sh"
        if ($LASTEXITCODE) { throw 'Bash bootstrap syntax invalid' }
    }
    Write-Output 'ARM compiled, runbook parsed, focused behavior tests passed.'
} finally { Pop-Location }
