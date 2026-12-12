# harness-check.ps1 - Validador del estado del arnés harness-core.
#
# Uso como CLI (desde la raíz del proyecto o con -Root):
#   powershell -NoProfile -ExecutionPolicy Bypass -File harness-check.ps1 [-Root <dir>] [-StateOnly] [-Summary] [-VerifyInstalled]
#
#   -StateOnly       : valida solo feature_list.json (no exige archivos del arnés ni docs/deps/).
#   -Summary         : imprime además una línea de resumen del estado.
#   -VerifyInstalled : además de validar docs/deps/ vs manifiesto, verifica versiones realmente
#                      instaladas en el entorno local (.venv / node_modules) con lista blanca cerrada.
#
# Códigos de salida: 0 = válido | 1 = inválido | 2 = no es un proyecto con arnés (sin feature_list.json).
#
# Uso como librería (dot-source): ". .\harness-check.ps1" expone las funciones sin ejecutar el main.
# Este archivo es autocontenido: bootstrapper lo copia a <proyecto>/.harness/harness-check.ps1.
# Compatible con Windows PowerShell 5.1.

[CmdletBinding()]
param(
    [string]$Root = (Get-Location).Path,
    [switch]$StateOnly,
    [switch]$Summary,
    [switch]$VerifyInstalled
)

$script:HarnessCheckVersion = '0.4.1'
$script:HarnessValidTypes = @('feature', 'bugfix', 'refactor', 'chore')
$script:HarnessValidStatus = @('pending', 'in_progress', 'done', 'blocked')
$script:HarnessValidVerifyModes = @('python-metadata', 'python-cli-version', 'node-package-json', 'external-cli-version')
$script:HarnessRequiredFiles = @(
    'PROJECT.md',
    'CHECKPOINTS.md',
    'docs/architecture.md',
    'docs/conventions.md',
    'progress/current.md',
    'progress/history.md'
)

function Get-HarnessCheckVersion {
    return $script:HarnessCheckVersion
}

function Read-HarnessText {
    param([Parameter(Mandatory)][string]$Path)
    return [IO.File]::ReadAllText($Path, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-HarnessFileSha256 {
    param([Parameter(Mandatory)][string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [IO.File]::ReadAllBytes($Path)
        $hash = $sha.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($hash).Replace('-', '').ToLowerInvariant())
    }
    finally {
        $sha.Dispose()
    }
}

function Invoke-HarnessPythonFile {
    param(
        [Parameter(Mandatory)][string]$PythonExe,
        [Parameter(Mandatory)][string]$Code,
        [string[]]$ScriptArgs = @()
    )
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $tmpPy = Join-Path ([IO.Path]::GetTempPath()) ("harness_check_" + [guid]::NewGuid().ToString('N') + '.py')
    $prevEap = $ErrorActionPreference
    try {
        [IO.File]::WriteAllText($tmpPy, $Code, $utf8NoBom)
        $ErrorActionPreference = 'Continue'
        $out = & $PythonExe $tmpPy @ScriptArgs 2>&1
        $code = $LASTEXITCODE
        return @{ Code = $code; Lines = @($out | ForEach-Object { "$_" }) }
    }
    finally {
        $ErrorActionPreference = $prevEap
        if (Test-Path -LiteralPath $tmpPy) {
            Remove-Item -LiteralPath $tmpPy -Force -ErrorAction SilentlyContinue
        }
    }
}

function ConvertFrom-HarnessJson {
    # Devuelve @{ Data = <obj|null>; Error = <string|null> }
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return @{ Data = $null; Error = 'feature_list.json está vacío' } }
    try {
        return @{ Data = ($Text | ConvertFrom-Json); Error = $null }
    }
    catch {
        return @{ Data = $null; Error = "feature_list.json no es JSON válido: $($_.Exception.Message)" }
    }
}

function Test-HarnessHasProp {
    param($Object, [string]$Name)
    return ($null -ne $Object) -and ($null -ne $Object.PSObject.Properties[$Name])
}

function Resolve-HarnessChildPath {
    # Resuelve una ruta relativa verificando que permanezca estrictamente dentro de $Root.
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$RelativePath)
    if ([string]::IsNullOrWhiteSpace($RelativePath)) { return $null }
    if ([IO.Path]::IsPathRooted($RelativePath)) { return $null }
    $normRoot = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
    $full = [IO.Path]::GetFullPath((Join-Path $normRoot $RelativePath))
    if ($full.StartsWith($normRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
        return $full
    }
    return $null
}

function ConvertTo-Pep503Regex {
    param([Parameter(Mandatory)][string]$PackageName)
    $parts = [regex]::Split($PackageName.Trim(), '[-_.]+') | Where-Object { $_ -ne '' }
    return (($parts | ForEach-Object { [regex]::Escape($_) }) -join '[-_.]+')
}

function Test-HarnessFeatureList {
    # Valida el objeto deserializado. Devuelve @{ Errors = string[]; Warnings = string[] }
    param($Data)
    $errors = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]

    if ($null -eq $Data -or $Data -isnot [System.Management.Automation.PSCustomObject]) {
        $errors.Add('La raíz de feature_list.json debe ser un objeto')
        return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
    }
    if (-not (Test-HarnessHasProp $Data 'project') -or [string]::IsNullOrWhiteSpace([string]$Data.project)) {
        $errors.Add("Falta el campo 'project'")
    }
    if (-not (Test-HarnessHasProp $Data 'features') -or $Data.features -isnot [System.Array]) {
        $errors.Add("El campo 'features' debe ser un array")
        return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
    }

    $ids = @{}
    $inProgress = New-Object System.Collections.Generic.List[string]
    $index = 0
    foreach ($f in $Data.features) {
        $index++
        $label = "features[$index]"
        if ($f -isnot [System.Management.Automation.PSCustomObject]) { $errors.Add("${label}: debe ser un objeto"); continue }

        $id = $f.id
        if (-not (Test-HarnessHasProp $f 'id') -or -not ($id -is [int] -or $id -is [long]) -or $id -lt 1) {
            $errors.Add("${label}: 'id' debe ser un entero >= 1")
        }
        else {
            $label = "#$id"
            if ($ids.ContainsKey([string]$id)) { $errors.Add("${label}: 'id' duplicado") } else { $ids[[string]$id] = $true }
        }

        if ($script:HarnessValidTypes -notcontains [string]$f.type) {
            $errors.Add("${label}: 'type' inválido ('$($f.type)'); válidos: $($script:HarnessValidTypes -join ', ')")
        }
        if ($script:HarnessValidStatus -notcontains [string]$f.status) {
            $errors.Add("${label}: 'status' inválido ('$($f.status)'); válidos: $($script:HarnessValidStatus -join ', ')")
        }
        if ([string]$f.name -notmatch '^[a-z0-9_]+$') {
            $errors.Add("${label}: 'name' debe ser snake_case ([a-z0-9_]+)")
        }
        if ([string]::IsNullOrWhiteSpace([string]$f.title)) {
            $errors.Add("${label}: falta 'title'")
        }
        $acc = $f.acceptance
        if (-not (Test-HarnessHasProp $f 'acceptance') -or $acc -isnot [System.Array] -or $acc.Count -eq 0) {
            $errors.Add("${label}: 'acceptance' debe ser un array con al menos un criterio")
        }
        elseif (@($acc | Where-Object { [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0) {
            $errors.Add("${label}: 'acceptance' contiene criterios vacíos")
        }

        if ((Test-HarnessHasProp $f 'deps') -and $null -ne $f.deps) {
            if ($f.deps -isnot [System.Array]) {
                $errors.Add("${label}: 'deps' debe ser un array de slugs")
            }
            else {
                foreach ($d in $f.deps) {
                    if ([string]$d -notmatch '^[a-z0-9][a-z0-9._-]*$') {
                        $errors.Add("${label}: slug de dependencia inválido en 'deps': '$d'")
                    }
                }
            }
        }

        if ([string]$f.status -eq 'in_progress') { $inProgress.Add($label) }
        if ([string]$f.status -eq 'blocked' -and [string]::IsNullOrWhiteSpace([string]$f.blocked_reason)) {
            $warnings.Add("${label}: está 'blocked' sin 'blocked_reason'")
        }
    }

    if ($inProgress.Count -gt 1) {
        $errors.Add("Hay $($inProgress.Count) tareas in_progress ($($inProgress -join ', ')); el máximo es 1")
    }
    return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
}

function Test-HarnessFiles {
    # Devuelve @{ Errors = string[]; Warnings = string[] } sobre los archivos obligatorios del arnés.
    param([Parameter(Mandatory)][string]$Root)
    $errors = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]
    foreach ($rel in $script:HarnessRequiredFiles) {
        if (-not (Test-Path -LiteralPath (Join-Path $Root $rel))) { $errors.Add("Falta el archivo obligatorio $rel") }
    }
    $hasPs1 = Test-Path -LiteralPath (Join-Path $Root 'init.ps1')
    $hasSh = Test-Path -LiteralPath (Join-Path $Root 'init.sh')
    if (-not $hasPs1 -and -not $hasSh) { $errors.Add('Falta el gatekeeper init.ps1') }
    elseif (-not $hasPs1) { $warnings.Add('Proyecto legado: solo existe init.sh; migra a init.ps1 con bootstrapper (modo Adopt)') }
    return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
}

function Get-HarnessDepHeader {
    # Lee únicamente el bloque de cabecera (antes del primer encabezado '## ') de docs/deps/<slug>.md.
    param([Parameter(Mandatory)][string]$Text)
    $fields = [ordered]@{}
    $hasPlaceholder = $false
    $lines = $Text -split "\r?\n"
    foreach ($line in $lines) {
        if ($line -match '^\s*##\s+') { break }
        if ($line -match '<<PENDIENTE>>') { $hasPlaceholder = $true }
        $m = [regex]::Match($line, '^\s*-\s*\*\*([^*:]+?):\*\*\s*`([^`]*)`\s*$')
        if ($m.Success) {
            $k = $m.Groups[1].Value.Trim()
            $v = $m.Groups[2].Value.Trim()
            $fields[$k] = $v
        }
    }
    return @{ Fields = $fields; HasPlaceholder = $hasPlaceholder }
}

function Test-ManifestDependencyVersion {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$ManifestRel,
        [Parameter(Mandatory)][string]$Ecosystem,
        [Parameter(Mandatory)][string]$Package,
        [Parameter(Mandatory)][string]$PinnedVersion,
        [Parameter(Mandatory)][string]$ContractRel
    )
    $errors = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]

    if ($ManifestRel -ieq 'NO_APLICA' -or $ManifestRel -ieq '<<NO_APLICA>>') {
        $warnings.Add("${ContractRel}: sin manifiesto asociado (NO_APLICA); verificación estática de manifiesto no verificable")
        return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
    }

    $manifestFull = Resolve-HarnessChildPath -Root $Root -RelativePath $ManifestRel
    if (-not $manifestFull -or -not (Test-Path -LiteralPath $manifestFull)) {
        $errors.Add("${ContractRel}: no existe el manifiesto '$ManifestRel'")
        return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
    }

    $eco = $Ecosystem.ToLowerInvariant()
    $leaf = [IO.Path]::GetFileName($manifestFull)
    $verEsc = [regex]::Escape($PinnedVersion)

    if ($eco -eq 'python') {
        $pkgPattern = ConvertTo-Pep503Regex $Package
        if ($leaf -imatch '^(requirements|constraints)[^/\\]*\.txt$') {
            $lines = (Read-HarnessText $manifestFull) -split "\r?\n"
            $exactRx = "(?i)^\s*${pkgPattern}\s*(\[[a-zA-Z0-9_,\s-]+\])?\s*===?\s*${verEsc}(?=\s*(?:;|#|\\|$))"
            $anyRx = "(?i)^\s*${pkgPattern}\s*(\[[a-zA-Z0-9_,\s-]+\])?\s*(===|==|!=|<=|>=|~=|<|>)"
            $matchedExact = $false
            $otherLine = $null
            foreach ($rawLine in $lines) {
                $trimmed = $rawLine.Trim()
                if (-not $trimmed -or $trimmed.StartsWith('#') -or $trimmed.StartsWith('-')) { continue }
                if ($trimmed -match $exactRx) { $matchedExact = $true; break }
                if (-not $otherLine -and ($trimmed -match $anyRx)) { $otherLine = $trimmed }
            }
            if (-not $matchedExact) {
                if ($otherLine) {
                    $errors.Add("Desfase de versión en ${ContractRel}: '$ManifestRel' no fija '${Package}==${PinnedVersion}' (encontrado: '$otherLine')")
                }
                else {
                    $errors.Add("Desfase de versión en ${ContractRel}: '${Package}==${PinnedVersion}' no figura en '$ManifestRel'")
                }
            }
        }
        elseif ($leaf -ieq 'pyproject.toml') {
            $text = Read-HarnessText $manifestFull
            $pep621Exact = "(?i)['""]\s*${pkgPattern}\s*(\[[^\]]+\])?\s*===?\s*${verEsc}(?=\s*(?:;|['""]))"
            $tableExact = "(?im)^\s*${pkgPattern}\s*=\s*(?:['""](?:==)?${verEsc}['""]|\{[^\r\n]*\bversion\s*=\s*['""](?:==)?${verEsc}['""])"
            if (-not ($text -match $pep621Exact) -and -not ($text -match $tableExact)) {
                $errors.Add("Desfase de versión en ${ContractRel}: '$ManifestRel' no fija '${Package}' en versión exacta '${PinnedVersion}'")
            }
        }
        else {
            $warnings.Add("${ContractRel}: verificación estática de manifiesto no soportada para '${ManifestRel}' (ecosistema python); no verificable")
        }
    }
    elseif ($eco -eq 'node') {
        if ($leaf -ieq 'package.json') {
            try { $pkgJson = (Read-HarnessText $manifestFull) | ConvertFrom-Json }
            catch {
                $errors.Add("${ContractRel}: '$ManifestRel' no es JSON válido: $($_.Exception.Message)")
                return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
            }
            $foundSpec = $null
            foreach ($sec in 'dependencies', 'devDependencies', 'optionalDependencies', 'peerDependencies') {
                if ((Test-HarnessHasProp $pkgJson $sec) -and $null -ne $pkgJson.$sec -and (Test-HarnessHasProp $pkgJson.$sec $Package)) {
                    $foundSpec = [string]$pkgJson.$sec.$Package
                    break
                }
            }
            if ($null -eq $foundSpec) {
                $errors.Add("Desfase de versión en ${ContractRel}: '${Package}' no figura en '$ManifestRel'")
            }
            else {
                $specTrim = $foundSpec.Trim()
                if ($specTrim -eq $PinnedVersion) {
                    # Coincidencia exacta
                }
                elseif ($specTrim -match "^[\^~]\s*${verEsc}$") {
                    $warnings.Add("${ContractRel}: '$ManifestRel' declara rango '$specTrim' para '${Package}' (en lugar de '${PinnedVersion}' exacto); la verificación real depende de -VerifyInstalled")
                }
                else {
                    $errors.Add("Desfase de versión en ${ContractRel}: '$ManifestRel' declara '${Package}: ${specTrim}', no '${PinnedVersion}'")
                }
            }
        }
        else {
            $warnings.Add("${ContractRel}: verificación estática de manifiesto no soportada para '${ManifestRel}' (ecosistema node); no verificable")
        }
    }
    else {
        $warnings.Add("${ContractRel}: verificación estática de manifiesto no soportada para ecosistema '${Ecosystem}' ('${ManifestRel}'); no verificable")
    }

    return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
}

function Test-InstalledDependency {
    # Ejecuta verificación contra el entorno local usando exclusivamente la lista blanca cerrada.
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)]$Fields,
        [Parameter(Mandatory)][string]$ContractRel,
        [string]$RawPathFull
    )
    $errors = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]

    $mode = [string]$Fields['Modo de verificación']
    $pkg = [string]$Fields['Paquete']
    $pinnedVer = [string]$Fields['Versión fijada']
    $envRel = [string]$Fields['Entorno']
    $cliBin = if ($Fields.Contains('Binario CLI')) { [string]$Fields['Binario CLI'] } else { '' }

    if ($script:HarnessValidVerifyModes -notcontains $mode) {
        $errors.Add("${ContractRel}: 'Modo de verificación' fuera de la lista permitida ('$mode'); válidos: $($script:HarnessValidVerifyModes -join ', ')")
        return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
    }
    if ($pkg -notmatch '^[@a-zA-Z0-9][a-zA-Z0-9._/-]*$') {
        $errors.Add("${ContractRel}: 'Paquete' contiene caracteres no permitidos ('$pkg')")
        return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
    }

    $verTokenRx = "(?<![0-9.])$([regex]::Escape($pinnedVer))(?![0-9.])"

    if ($mode -eq 'python-metadata') {
        $envFull = Resolve-HarnessChildPath -Root $Root -RelativePath $envRel
        if (-not $envFull) {
            $errors.Add("${ContractRel}: 'Entorno' debe ser una ruta relativa dentro del proyecto ('$envRel')")
            return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
        }
        $pyExe = Join-Path (Join-Path $envFull 'Scripts') 'python.exe'
        if (-not (Test-Path -LiteralPath $pyExe)) {
            $errors.Add("${ContractRel}: no existe el intérprete local '$envRel\Scripts\python.exe' (prohibido usar Python global)")
            return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
        }
        $verCode = 'import importlib.metadata, sys
print(importlib.metadata.version(sys.argv[1]))'
        $res = Invoke-HarnessPythonFile -PythonExe $pyExe -Code $verCode -ScriptArgs @($pkg)
        $instVer = ($res.Lines -join "`n").Trim()
        if ($res.Code -ne 0) {
            $errors.Add("${ContractRel}: '${pkg}' no está instalado en '$envRel' ($instVer)")
        }
        elseif ($instVer -ne $pinnedVer) {
            $errors.Add("Desfase con entorno instalado en ${ContractRel}: '${pkg}' tiene '${instVer}' en '$envRel', esperado '${pinnedVer}'")
        }
    }
    elseif ($mode -eq 'python-cli-version') {
        if ($cliBin -notmatch '^[a-zA-Z0-9._-]+$') {
            $errors.Add("${ContractRel}: 'Binario CLI' inválido para python-cli-version ('$cliBin')")
            return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
        }
        $envFull = Resolve-HarnessChildPath -Root $Root -RelativePath $envRel
        if (-not $envFull) {
            $errors.Add("${ContractRel}: 'Entorno' debe ser una ruta relativa dentro del proyecto ('$envRel')")
            return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
        }
        $scriptsDir = Join-Path $envFull 'Scripts'
        $cliExe = $null
        foreach ($cand in $cliBin, "$cliBin.exe", "$cliBin.cmd", "$cliBin.bat") {
            $p = Join-Path $scriptsDir $cand
            if (Test-Path -LiteralPath $p) { $cliExe = $p; break }
        }
        if (-not $cliExe) {
            $errors.Add("${ContractRel}: no existe el binario '$cliBin' en '$envRel\Scripts'")
            return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
        }
        $out = & $cliExe --version 2>&1
        $code = $LASTEXITCODE
        $verText = (($out | ForEach-Object { "$_" }) -join "`n").Trim()
        if ($code -ne 0 -or ($verText -notmatch $verTokenRx)) {
            $errors.Add("Desfase con entorno instalado en ${ContractRel}: '$envRel\Scripts\$cliBin --version' devolvió '$verText' (código $code), esperado '${pinnedVer}'")
        }
        elseif ($RawPathFull -and (Test-Path -LiteralPath $RawPathFull)) {
            $helpOut = & $cliExe --help 2>&1
            if ($LASTEXITCODE -eq 0) {
                $helpNorm = ((($helpOut | ForEach-Object { "$_" }) -join "`n") -replace "\r\n", "`n").Trim()
                $rawText = (Read-HarnessText $RawPathFull) -replace "\r\n", "`n"
                if ($helpNorm -and -not $rawText.Contains($helpNorm)) {
                    $warnings.Add("${ContractRel}: la salida actual de '--help' difiere de la captura en '$($Fields['Archivo de captura íntegra'])'")
                }
            }
        }
    }
    elseif ($mode -eq 'node-package-json') {
        $nmFull = if ($envRel -ieq 'NO_APLICA' -or $envRel -ieq '<<NO_APLICA>>') {
            Join-Path $Root 'node_modules'
        }
        else {
            Resolve-HarnessChildPath -Root $Root -RelativePath $envRel
        }
        if (-not $nmFull) {
            $errors.Add("${ContractRel}: 'Entorno' inválido para node-package-json ('$envRel')")
            return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
        }
        $pkgJsonPath = Join-Path (Join-Path $nmFull ($pkg.Replace('/', '\'))) 'package.json'
        if (-not (Test-Path -LiteralPath $pkgJsonPath)) {
            $errors.Add("${ContractRel}: no existe '$pkgJsonPath' (dependencia no instalada en el entorno local)")
            return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
        }
        try { $instObj = (Read-HarnessText $pkgJsonPath) | ConvertFrom-Json }
        catch {
            $errors.Add("${ContractRel}: '$pkgJsonPath' no es JSON válido")
            return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
        }
        $instVer = [string]$instObj.version
        if ($instVer -ne $pinnedVer) {
            $errors.Add("Desfase con entorno instalado en ${ContractRel}: '${pkg}' tiene '${instVer}' en node_modules, esperado '${pinnedVer}'")
        }
    }
    elseif ($mode -eq 'external-cli-version') {
        if ($cliBin -notmatch '^[a-zA-Z0-9_-]+$') {
            $errors.Add("${ContractRel}: 'Binario CLI' inválido para external-cli-version ('$cliBin'); solo nombre simple [a-zA-Z0-9_-]+")
            return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
        }
        $cmdInfo = Get-Command -Name $cliBin -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmdInfo) {
            $errors.Add("${ContractRel}: no se encontró el binario externo '$cliBin' en PATH")
            return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
        }
        $out = & $cmdInfo.Source --version 2>&1
        $code = $LASTEXITCODE
        $verText = (($out | ForEach-Object { "$_" }) -join "`n").Trim()
        if ($code -ne 0 -or ($verText -notmatch $verTokenRx)) {
            $errors.Add("Desfase con entorno instalado en ${ContractRel}: '$cliBin --version' devolvió '$verText' (código $code), esperado '${pinnedVer}'")
        }
    }

    return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
}

function Test-ManifestInstalledSweep {
    # Barrido anti-bypass por shell: compara versiones exactas en requirements*.txt / package.json
    # contra .venv / node_modules cuando ambos existen en la raíz del proyecto.
    param([Parameter(Mandatory)][string]$Root)
    $errors = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]

    $pyExe = Join-Path $Root '.venv\Scripts\python.exe'
    if (Test-Path -LiteralPath $pyExe) {
        $reqFiles = @(Get-ChildItem -LiteralPath $Root -File -Filter 'requirements*.txt' -ErrorAction SilentlyContinue)
        $pairs = New-Object System.Collections.Generic.List[string]
        foreach ($rf in $reqFiles) {
            foreach ($rawLine in ((Read-HarnessText $rf.FullName) -split "\r?\n")) {
                $t = $rawLine.Trim()
                if (-not $t -or $t.StartsWith('#') -or $t.StartsWith('-')) { continue }
                $m = [regex]::Match($t, '^(?i)([a-z0-9][a-z0-9._-]*)\s*(?:\[[a-z0-9_,\s-]+\])?\s*===?\s*([^\s;#\\]+)(?=\s*(?:;|#|\\|$))')
                if ($m.Success) {
                    $pairs.Add("$($rf.Name)|$($m.Groups[1].Value)|$($m.Groups[2].Value)")
                }
            }
        }
        if ($pairs.Count -gt 0) {
            $pyCode = 'import importlib.metadata, sys
if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
for item in sys.argv[1:]:
    fn, pkg, exp = item.split("|", 2)
    try:
        got = importlib.metadata.version(pkg)
    except Exception:
        print(f"MISSING|{fn}|{pkg}|{exp}")
        continue
    if got != exp:
        print(f"MISMATCH|{fn}|{pkg}|{exp}|{got}")'
            $res = Invoke-HarnessPythonFile -PythonExe $pyExe -Code $pyCode -ScriptArgs @($pairs.ToArray())
            if ($res.Code -eq 0) {
                foreach ($line in $res.Lines) {
                    if ($line -match '^MISSING\|([^|]+)\|([^|]+)\|(.+)$') {
                        $errors.Add("Desfase .venv vs $($Matches[1]): '$($Matches[2])==$($Matches[3])' no está instalado en .venv")
                    }
                    elseif ($line -match '^MISMATCH\|([^|]+)\|([^|]+)\|([^|]+)\|(.+)$') {
                        $errors.Add("Desfase .venv vs $($Matches[1]): '$($Matches[2])' instalado='$($Matches[4])', manifiesto='$($Matches[3])'")
                    }
                }
            }
            else {
                $detail = ($res.Lines -join ' ').Trim()
                $warnings.Add("No se pudo completar el barrido .venv vs requirements*.txt (código $($res.Code)): $detail")
            }
        }
    }

    $pkgJsonPath = Join-Path $Root 'package.json'
    $nmDir = Join-Path $Root 'node_modules'
    if ((Test-Path -LiteralPath $pkgJsonPath) -and (Test-Path -LiteralPath $nmDir)) {
        try {
            $pkgObj = (Read-HarnessText $pkgJsonPath) | ConvertFrom-Json
            foreach ($sec in 'dependencies', 'devDependencies') {
                if (-not (Test-HarnessHasProp $pkgObj $sec) -or $null -eq $pkgObj.$sec) { continue }
                foreach ($prop in $pkgObj.$sec.PSObject.Properties) {
                    $spec = ([string]$prop.Value).Trim()
                    if ($spec -match '^[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.-]+)?$') {
                        $instPath = Join-Path (Join-Path $nmDir ($prop.Name.Replace('/', '\'))) 'package.json'
                        if (-not (Test-Path -LiteralPath $instPath)) {
                            $errors.Add("Desfase node_modules vs package.json: '$($prop.Name)@$spec' no está instalado en node_modules")
                        }
                        else {
                            try {
                                $instVer = [string]((Read-HarnessText $instPath) | ConvertFrom-Json).version
                                if ($instVer -ne $spec) {
                                    $errors.Add("Desfase node_modules vs package.json: '$($prop.Name)' instalado='$instVer', manifiesto='$spec'")
                                }
                            }
                            catch { }
                        }
                    }
                }
            }
        }
        catch { }
    }

    return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
}

function Test-HarnessDeps {
    param(
        [Parameter(Mandatory)][string]$Root,
        $Data,
        [switch]$VerifyInstalled
    )
    $errors = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]

    $depsDir = Join-Path $Root 'docs\deps'

    # 1. Toda tarea pending o in_progress que declare 'deps' debe tener su contrato en docs/deps/<slug>.md
    if ($null -ne $Data -and (Test-HarnessHasProp $Data 'features') -and $Data.features -is [System.Array]) {
        foreach ($f in $Data.features) {
            if ($f -isnot [System.Management.Automation.PSCustomObject]) { continue }
            if ([string]$f.status -notin @('pending', 'in_progress')) { continue }
            if (-not (Test-HarnessHasProp $f 'deps') -or $f.deps -isnot [System.Array]) { continue }
            foreach ($slug in $f.deps) {
                $s = [string]$slug
                if ($s -notmatch '^[a-z0-9][a-z0-9._-]*$') { continue }
                $contractPath = Join-Path $depsDir "$s.md"
                if (-not (Test-Path -LiteralPath $contractPath)) {
                    $errors.Add("#$($f.id): declara dependencia '$s' en 'deps', pero falta docs/deps/$s.md")
                }
            }
        }
    }

    # 2. Si existe docs/deps/, validar todos los contratos *.md (excluyendo README.md e INDEX.md)
    if (Test-Path -LiteralPath $depsDir) {
        $contractFiles = @(Get-ChildItem -LiteralPath $depsDir -File -Filter '*.md' -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -inotmatch '^(README|INDEX)\.md$' })

        $requiredKeys = @(
            'Paquete',
            'Versión fijada',
            'Ecosistema',
            'Manifiesto',
            'Entorno',
            'Modo de verificación',
            'Archivo de captura íntegra',
            'SHA256 de captura',
            'Capturado'
        )

        foreach ($cf in $contractFiles) {
            $rel = "docs/deps/$($cf.Name)"
            $text = Read-HarnessText $cf.FullName
            $hdr = Get-HarnessDepHeader $text
            $fields = $hdr.Fields

            if ($hdr.HasPlaceholder) {
                $errors.Add("${rel}: la cabecera contiene marcadores <<PENDIENTE>> sin completar")
                continue
            }

            $missing = @($requiredKeys | Where-Object { -not $fields.Contains($_) -or [string]::IsNullOrWhiteSpace([string]$fields[$_]) })
            if ($missing.Count -gt 0) {
                $errors.Add("${rel}: faltan campos obligatorios en cabecera: $($missing -join ', ')")
                continue
            }

            $rawRel = ([string]$fields['Archivo de captura íntegra']).Replace('\', '/')
            $rawFull = $null
            if (-not $rawRel.StartsWith('docs/deps/raw/', [StringComparison]::OrdinalIgnoreCase)) {
                $errors.Add("${rel}: 'Archivo de captura íntegra' debe apuntar dentro de docs/deps/raw/ ('$rawRel')")
            }
            else {
                $rawFull = Resolve-HarnessChildPath -Root $Root -RelativePath $rawRel
                if (-not $rawFull -or -not (Test-Path -LiteralPath $rawFull)) {
                    $errors.Add("${rel}: falta el archivo de captura íntegra '$rawRel'")
                }
                elseif ((Get-Item -LiteralPath $rawFull).Length -eq 0) {
                    $errors.Add("${rel}: el archivo de captura íntegra '$rawRel' está vacío")
                }
                else {
                    $actualSha = Get-HarnessFileSha256 $rawFull
                    $expectedSha = ([string]$fields['SHA256 de captura']).ToLowerInvariant()
                    if ($actualSha -ne $expectedSha) {
                        $errors.Add("${rel}: SHA256 de '$rawRel' no coincide (contrato='$expectedSha', disco='$actualSha'); regenera con spec-deps")
                    }
                }
            }

            $mv = Test-ManifestDependencyVersion -Root $Root -ManifestRel $fields['Manifiesto'] -Ecosystem $fields['Ecosistema'] -Package $fields['Paquete'] -PinnedVersion $fields['Versión fijada'] -ContractRel $rel
            foreach ($e in $mv.Errors) { $errors.Add($e) }
            foreach ($w in $mv.Warnings) { $warnings.Add($w) }

            if ($VerifyInstalled) {
                $iv = Test-InstalledDependency -Root $Root -Fields $fields -ContractRel $rel -RawPathFull $rawFull
                foreach ($e in $iv.Errors) { $errors.Add($e) }
                foreach ($w in $iv.Warnings) { $warnings.Add($w) }
            }
        }
    }

    if ($VerifyInstalled) {
        $sw = Test-ManifestInstalledSweep -Root $Root
        foreach ($e in $sw.Errors) { $errors.Add($e) }
        foreach ($w in $sw.Warnings) { $warnings.Add($w) }
    }

    return @{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
}

function Get-HarnessSummary {
    # Resume el estado. $Data puede ser $null (feature_list inválido).
    param($Data, [Parameter(Mandatory)][string]$Root)
    $s = [ordered]@{
        Project = $null; Active = $null; Next = $null; Blocked = @(); Done = 0; Total = 0
        MaxIterations = 3; CurrentState = $null; LastEvent = $null
    }
    if ($null -ne $Data -and (Test-HarnessHasProp $Data 'features') -and $Data.features -is [System.Array]) {
        $s.Project = [string]$Data.project
        if ((Test-HarnessHasProp $Data 'rules') -and (Test-HarnessHasProp $Data.rules 'max_review_iterations')) {
            $s.MaxIterations = [int]$Data.rules.max_review_iterations
        }
        $features = @($Data.features | Where-Object { $_ -is [System.Management.Automation.PSCustomObject] })
        $s.Total = $features.Count
        $s.Done = @($features | Where-Object { $_.status -eq 'done' }).Count
        $s.Active = @($features | Where-Object { $_.status -eq 'in_progress' }) | Select-Object -First 1
        $s.Next = @($features | Where-Object { $_.status -eq 'pending' } | Sort-Object { $n = 0L; if ([long]::TryParse([string]$_.id, [ref]$n)) { $n } else { [long]::MaxValue } }) | Select-Object -First 1
        $s.Blocked = @($features | Where-Object { $_.status -eq 'blocked' })
    }
    $current = Join-Path $Root 'progress/current.md'
    if (Test-Path -LiteralPath $current) {
        $m = [regex]::Match((Read-HarnessText $current), '(?im)^\s*\**Estado:?\**\s*:?\s*(idle|active|blocked)\b')
        if ($m.Success) { $s.CurrentState = $m.Groups[1].Value.ToLower() }
    }
    $history = Join-Path $Root 'progress/history.md'
    if (Test-Path -LiteralPath $history) {
        $heads = [regex]::Matches((Read-HarnessText $history), '(?m)^##\s+(.+?)\s*$')
        if ($heads.Count -gt 0) { $s.LastEvent = $heads[$heads.Count - 1].Groups[1].Value }
    }
    return $s
}

function Format-HarnessTask {
    param($Task)
    if ($null -eq $Task) { return '-' }
    return "#$($Task.id) $($Task.name)"
}

function Format-HarnessSummaryLine {
    param([Parameter(Mandatory)]$Summary)
    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add('HARNESS ACTIVO')
    if ($Summary.Project) { $parts.Add("proyecto: $($Summary.Project)") }
    if ($Summary.Active) {
        $iter = 0
        if (Test-HarnessHasProp $Summary.Active 'review_iterations') { $iter = [int]$Summary.Active.review_iterations }
        $parts.Add("en curso: $(Format-HarnessTask $Summary.Active) (review $iter/$($Summary.MaxIterations))")
    }
    else { $parts.Add('en curso: ninguna') }
    $parts.Add("siguiente: $(Format-HarnessTask $Summary.Next)")
    if ($Summary.Blocked.Count -gt 0) { $parts.Add("bloqueadas: $(($Summary.Blocked | ForEach-Object { "#$($_.id)" }) -join ', ')") }
    $parts.Add("progreso: $($Summary.Done)/$($Summary.Total) done")
    if ($Summary.CurrentState) { $parts.Add("current.md: $($Summary.CurrentState)") }
    if ($Summary.LastEvent) { $parts.Add("último evento: $($Summary.LastEvent)") }
    return ($parts -join ' | ')
}

function Invoke-HarnessCheck {
    # Ejecuta la validación completa. Devuelve @{ Code; Errors; Warnings; Summary; Data }
    param(
        [Parameter(Mandatory)][string]$Root,
        [switch]$StateOnly,
        [switch]$VerifyInstalled
    )
    $flPath = Join-Path $Root 'feature_list.json'
    if (-not (Test-Path -LiteralPath $flPath)) {
        return @{ Code = 2; Errors = @('No existe feature_list.json: no es un proyecto con arnés'); Warnings = @(); Summary = $null; Data = $null }
    }
    $parsed = ConvertFrom-HarnessJson (Read-HarnessText $flPath)
    $errors = @(); $warnings = @()
    if ($parsed.Error) { $errors += $parsed.Error }
    else {
        $r = Test-HarnessFeatureList $parsed.Data
        $errors += $r.Errors; $warnings += $r.Warnings
    }
    if (-not $StateOnly) {
        $rf = Test-HarnessFiles -Root $Root
        $errors += $rf.Errors; $warnings += $rf.Warnings

        $rd = Test-HarnessDeps -Root $Root -Data $parsed.Data -VerifyInstalled:$VerifyInstalled
        $errors += $rd.Errors; $warnings += $rd.Warnings
    }
    $code = 0
    if ($errors.Count -gt 0) { $code = 1 }
    return @{ Code = $code; Errors = $errors; Warnings = $warnings; Summary = (Get-HarnessSummary -Data $parsed.Data -Root $Root); Data = $parsed.Data }
}

# --- main (solo cuando se ejecuta como script, no al hacer dot-source) ---
if ($MyInvocation.InvocationName -ne '.') {
    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
    $Root = (Resolve-Path -LiteralPath $Root).Path
    $result = Invoke-HarnessCheck -Root $Root -StateOnly:$StateOnly -VerifyInstalled:$VerifyInstalled
    foreach ($w in $result.Warnings) { Write-Output "WARN: $w" }
    foreach ($e in $result.Errors) { Write-Output "ERROR: $e" }
    if ($Summary -and $result.Summary) { Write-Output (Format-HarnessSummaryLine $result.Summary) }
    if ($result.Code -eq 0) { Write-Output "harness-check v$($script:HarnessCheckVersion): OK" } else { Write-Output "harness-check v$($script:HarnessCheckVersion): FALLÓ (código $($result.Code))" }
    exit $result.Code
}
