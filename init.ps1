# init.ps1 - Gatekeeper ejecutable del proyecto yt_kids_video_pipeline (harness-core, Windows PowerShell 5.1).
#
# Uso:
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\init.ps1
#   $env:COVERAGE_THRESHOLD=85; $env:DOMAIN_COVERAGE_THRESHOLD=100; powershell -NoProfile -ExecutionPolicy Bypass -File .\init.ps1
#
# Regla de oro: exit 0 SOLO si pasan el estado del arnés, formato, lint, arquitectura y suite de pruebas.

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }

$Root = $PSScriptRoot
$CoverageThreshold = if ($env:COVERAGE_THRESHOLD) { [int]$env:COVERAGE_THRESHOLD } else { 85 }
$DomainCoverageThreshold = if ($env:DOMAIN_COVERAGE_THRESHOLD) { [int]$env:DOMAIN_COVERAGE_THRESHOLD } else { 100 }

function Resolve-PythonExecutable {
    if ($env:PYTHON) { return $env:PYTHON }
    $venvPy = Join-Path $Root '.venv\Scripts\python.exe'
    if (Test-Path -LiteralPath $venvPy) { return $venvPy }
    $cmd = Get-Command python -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and ($cmd.Source -notmatch 'WindowsApps')) { return $cmd.Source }
    if (Test-Path -LiteralPath 'C:\Python311\python.exe') { return 'C:\Python311\python.exe' }
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    Write-Host 'FAIL: Python no encontrado en el entorno.' -ForegroundColor Red
    exit 1
}

function Invoke-Step {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Action
    )
    Write-Host "`n==> $Name" -ForegroundColor Cyan
    $global:LASTEXITCODE = 0
    & $Action
    if ($LASTEXITCODE -ne 0) {
        Write-Host "FAIL: '$Name' (código $LASTEXITCODE)" -ForegroundColor Red
        exit $LASTEXITCODE
    }
    Write-Host "OK: $Name" -ForegroundColor Green
}

function Test-ForbiddenImports {
    param(
        [Parameter(Mandatory)][string]$RelativeDir,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string]$Label
    )
    $fullDir = Join-Path $Root $RelativeDir
    if (-not (Test-Path -LiteralPath $fullDir)) { return $false }

    $regex = "^\s*(import|from)\s+($Pattern)([\s.]|$)"
    $violated = $false
    $files = Get-ChildItem -LiteralPath $fullDir -Recurse -File -Filter '*.py'
    foreach ($file in $files) {
        $matches = Select-String -LiteralPath $file.FullName -Pattern $regex
        if ($matches) {
            Write-Host "Violación en $RelativeDir ($Label):" -ForegroundColor Red
            foreach ($m in $matches) {
                $relPath = $file.FullName.Substring($Root.Length).TrimStart('\', '/')
                Write-Host "  ${relPath}:$($m.LineNumber): $($m.Line.Trim())" -ForegroundColor Red
            }
            $violated = $true
        }
    }
    return $violated
}

Push-Location -LiteralPath $Root
try {
    # 1. Estado del arnés (obligatorio: valida feature_list.json, <=1 in_progress, docs/deps/ y versiones instaladas)
    Invoke-Step '1/7 Estado del arnés (.harness/harness-check.ps1)' {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root '.harness\harness-check.ps1') -Root $Root -VerifyInstalled
    }

    $Python = Resolve-PythonExecutable

    # 2. Entorno Python
    Invoke-Step '2/7 Verificando entorno Python' {
        & $Python -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)'
        if ($LASTEXITCODE -ne 0) {
            Write-Host 'Se requiere Python >= 3.11' -ForegroundColor Red
            return
        }
        & $Python -m ruff --version
        if ($LASTEXITCODE -ne 0) { return }
        & $Python -m pytest --version
        if ($LASTEXITCODE -ne 0) { return }
        & $Python -c 'import pytest_cov'
    }

    # 3. Formato
    Invoke-Step '3/7 ruff format --check' {
        & $Python -m ruff format --check .
    }

    # 4. Lint
    Invoke-Step '4/7 ruff check' {
        & $Python -m ruff check .
    }

    # 5. Arquitectura hexagonal
    Invoke-Step '5/7 Chequeo de dependencias hexagonales' {
        $v1 = Test-ForbiddenImports -RelativeDir 'src\domain' -Pattern 'subprocess|os|shutil|pathlib|google|PIL|requests|src\.application|src\.infrastructure|application|infrastructure' -Label 'domain debe ser puro'
        $v2 = Test-ForbiddenImports -RelativeDir 'src\application' -Pattern 'subprocess|google|PIL|requests|src\.infrastructure|infrastructure' -Label 'application no depende de infraestructura'
        if ($v1 -or $v2) {
            $global:LASTEXITCODE = 1
        }
        else {
            $global:LASTEXITCODE = 0
        }
    }

    # 6. Tests + cobertura global
    Invoke-Step "6/7 pytest (cobertura global >= $CoverageThreshold%)" {
        & $Python -m pytest tests/ --cov=src --cov-report=term-missing "--cov-fail-under=$CoverageThreshold"
        if ($LASTEXITCODE -eq 5) {
            Write-Host 'WARN: no se recolectaron tests. Se omite cobertura.' -ForegroundColor Yellow
            $global:LASTEXITCODE = 0
        }
    }

    # 7. Cobertura de dominio
    Invoke-Step "7/7 Cobertura src/domain >= $DomainCoverageThreshold%" {
        & $Python -m coverage report '--include=src/domain/*,src\domain\*' "--fail-under=$DomainCoverageThreshold"
    }

    Write-Host "`ninit.ps1: todos los checkpoints superados" -ForegroundColor Green
    exit 0
}
finally {
    Pop-Location
}
