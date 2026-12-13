[CmdletBinding()]
param(
    [switch]$Reset,
    [switch]$Rebuild,
    [switch]$SkipSeed,
    [switch]$Tunnel,
    [switch]$Stop,
    [switch]$PrepareOnly,
    [string]$TlsDirectory = ''
)

$ErrorActionPreference = 'Stop'
$script:Root = $PSScriptRoot
Set-Location -LiteralPath $script:Root

$script:Repos = @(
    [pscustomobject]@{ Name = 'adminACB';        Compose = 'docker-compose.yml'; Tunnel = $false },
    [pscustomobject]@{ Name = 'geolocaACB';      Compose = 'docker-compose.yml'; Tunnel = $false },
    [pscustomobject]@{ Name = 'gatewayACB';      Compose = 'docker-compose.yml'; Tunnel = $false },
    [pscustomobject]@{ Name = 'webadminACB';     Compose = 'compose.yaml';       Tunnel = $true  },
    [pscustomobject]@{ Name = 'presentationACB'; Compose = 'docker-compose.yml'; Tunnel = $true  }
)

function Write-Step([string]$Message) {
    Write-Host ''
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Info([string]$Message) {
    Write-Host "    $Message"
}

function Write-Ok([string]$Message) {
    Write-Host "    OK  $Message" -ForegroundColor Green
}

function Fail([string]$Message) {
    throw "ACB: $Message"
}

function Invoke-Docker {
    param(
        [Parameter(Mandatory)][string]$WorkDir,
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$Quiet
    )
    $previous = $ErrorActionPreference
    Push-Location -LiteralPath $WorkDir
    try {
        $ErrorActionPreference = 'Continue'
        & docker @Arguments 2>&1 | ForEach-Object {
            $line = [string]$_
            if ($line -match 'deploy\.endpoint_mode only applies to Swarm') { return }
            if (-not $Quiet -and $line.Trim().Length -gt 0) {
                Write-Host "    $line"
            }
        }
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
        Pop-Location
    }
    return $code
}

function Invoke-DockerCapture {
    param(
        [Parameter(Mandatory)][string]$WorkDir,
        [Parameter(Mandatory)][string[]]$Arguments
    )
    $previous = $ErrorActionPreference
    Push-Location -LiteralPath $WorkDir
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& docker @Arguments 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
        Pop-Location
    }
    return [pscustomobject]@{ ExitCode = $code; Output = $output }
}

function Invoke-DockerLogged {
    param(
        [Parameter(Mandatory)][string]$WorkDir,
        [Parameter(Mandatory)][string[]]$Arguments
    )
    $previous = $ErrorActionPreference
    Push-Location -LiteralPath $WorkDir
    $lines = New-Object 'System.Collections.Generic.List[string]'
    try {
        $ErrorActionPreference = 'Continue'
        & docker @Arguments 2>&1 | ForEach-Object {
            $line = [string]$_
            $lines.Add($line)
            if ($line -match 'deploy\.endpoint_mode only applies to Swarm') { return }
            if ($line.Trim().Length -gt 0) { Write-Host "    $line" }
        }
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
        Pop-Location
    }
    return [pscustomobject]@{ ExitCode = $code; Output = ($lines -join "`n") }
}

function New-RandomUrlSafe {
    param([int]$Bytes = 32)
    $buffer = New-Object byte[] $Bytes
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($buffer) } finally { $rng.Dispose() }
    return [Convert]::ToBase64String($buffer).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Read-EnvValue {
    param([string]$Path, [string]$Name)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $values = @()
    foreach ($line in [IO.File]::ReadAllLines($Path)) {
        if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$' -and $Matches[1] -eq $Name) {
            $values += $Matches[2].Trim().Trim('"', "'")
        }
    }
    if ($values.Count -gt 0) { return $values[-1] }
    return ''
}

function Set-EnvValue {
    param([string]$Path, [string]$Name, [string]$Value)
    if ($Value -match '[\r\n]') { Fail "Valor no valido para $Name." }
    $lines = New-Object 'System.Collections.Generic.List[string]'
    if (Test-Path -LiteralPath $Path) { $lines.AddRange([string[]][IO.File]::ReadAllLines($Path)) }

    $existing = @($lines | Where-Object { $_ -match ('^\s*' + [regex]::Escape($Name) + '=') })
    if ($existing.Count -eq 1 -and $existing[0] -ceq "$Name=$Value") { return }

    $seen = $false
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        if ($lines[$i] -match ('^\s*' + [regex]::Escape($Name) + '=')) {
            if ($seen) { $lines.RemoveAt($i) }
            else { $lines[$i] = "$Name=$Value"; $seen = $true }
        }
    }
    if (-not $seen) { $lines.Add("$Name=$Value") }
    [IO.File]::WriteAllText($Path, (($lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
}

function Protect-File {
    param([string]$Path)
    if ($env:OS -ne 'Windows_NT') { return }
    $principal = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & icacls.exe $Path '/inheritance:r' '/grant:r' "$($principal):(F)" 'SYSTEM:(R)' 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-Warning "No se pudieron restringir permisos de $Path" }
    }
    finally {
        $ErrorActionPreference = $previous
    }
}

function Initialize-EnvFiles {
    foreach ($repo in $script:Repos) {
        $dir = Join-Path $script:Root $repo.Name
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            Fail "Falta la carpeta $($repo.Name) en $($script:Root)."
        }
        $envPath = Join-Path $dir '.env'
        if (-not (Test-Path -LiteralPath $envPath)) {
            $example = Join-Path $dir '.env.example'
            if (Test-Path -LiteralPath $example) {
                Copy-Item -LiteralPath $example -Destination $envPath
                Write-Info "Creado $($repo.Name)/.env desde .env.example"
            }
            else {
                [IO.File]::WriteAllText($envPath, "# ACB local environment`n", [Text.UTF8Encoding]::new($false))
            }
        }
    }
}

function Initialize-SharedSecrets {
    $webadminEnv = Join-Path $script:Root 'webadminACB\.env'
    foreach ($pair in @(@('SESSION_SIGNING_SECRET', 48), @('SESSION_ENCRYPTION_KEY', 32))) {
        $name = [string]$pair[0]
        if (-not (Read-EnvValue $webadminEnv $name)) {
            Set-EnvValue $webadminEnv $name (New-RandomUrlSafe ([int]$pair[1]))
            Write-Info "Generado $name en webadminACB/.env"
        }
    }

    $gatewayEnv = Join-Path $script:Root 'gatewayACB\.env'
    $gpsEnv = Join-Path $script:Root 'geolocaACB\.env'
    $gatewayToken = Read-EnvValue $gatewayEnv 'GPS_INTERNAL_TOKEN'
    $gpsToken = Read-EnvValue $gpsEnv 'GPS_GATEWAY_INTERNAL_TOKEN'
    if ($gatewayToken -and $gpsToken -and $gatewayToken -cne $gpsToken) {
        Fail 'GPS_INTERNAL_TOKEN de gatewayACB y GPS_GATEWAY_INTERNAL_TOKEN de geolocaACB no coinciden.'
    }
    $token = if ($gatewayToken) { $gatewayToken } elseif ($gpsToken) { $gpsToken } else { New-RandomUrlSafe 32 }
    Set-EnvValue $gatewayEnv 'GPS_INTERNAL_TOKEN' $token
    Set-EnvValue $gpsEnv 'GPS_GATEWAY_INTERNAL_TOKEN' $token

    $credentialKey = Read-EnvValue $gpsEnv 'GPS_CONTROL_CREDENTIAL_KEY'
    if (-not $credentialKey) {
        $credentialKey = New-RandomUrlSafe 32
        Set-EnvValue $gpsEnv 'GPS_CONTROL_CREDENTIAL_KEY' $credentialKey
        Write-Info 'Generado GPS_CONTROL_CREDENTIAL_KEY en geolocaACB/.env'
    }
    if ($credentialKey -ceq $token) {
        Fail 'GPS_CONTROL_CREDENTIAL_KEY debe ser distinto del token interno de Gateway.'
    }

    $javaCompose = Join-Path $script:Root 'adminACB\docker-compose.yml'
    $javaSecret = ''
    if (Test-Path -LiteralPath $javaCompose) {
        $content = [IO.File]::ReadAllText($javaCompose)
        $found = @([regex]::Matches($content, '(?m)^\s*- ACB_JWT_SECRET=([^\s#]+)') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
        if ($found.Count -eq 1) { $javaSecret = $found[0] }
    }
    if ($javaSecret) {
        $gatewaySecret = Read-EnvValue $gatewayEnv 'ACB_JWT_SECRET'
        if (-not $gatewaySecret) {
            Set-EnvValue $gatewayEnv 'ACB_JWT_SECRET' $javaSecret
            Write-Info 'Sincronizado ACB_JWT_SECRET con adminACB'
        }
        elseif ($gatewaySecret -cne $javaSecret) {
            Fail 'ACB_JWT_SECRET de gatewayACB no coincide con el valor de adminACB.'
        }
    }
}

function Initialize-BffEnv {
    $bffDir = Join-Path $script:Root 'webadminACB\apps\bff'
    $bffEnv = Join-Path $bffDir '.env'
    $bffExample = Join-Path $bffDir '.env.example'
    if (-not (Test-Path -LiteralPath $bffDir -PathType Container)) {
        Write-Warning 'No se encontro webadminACB\apps\bff; se omite su .env.'
        return
    }

    if (-not (Test-Path -LiteralPath $bffEnv)) {
        if (-not (Test-Path -LiteralPath $bffExample)) {
            Write-Warning 'No se encontro webadminACB\apps\bff\.env.example; se omite su .env.'
            return
        }
        Copy-Item -LiteralPath $bffExample -Destination $bffEnv
        Set-EnvValue $bffEnv 'AUTH_BASE_URL' 'https://localhost:5062'
        Set-EnvValue $bffEnv 'ADMIN_USERS_BASE_URL' 'https://localhost:5062'
        Set-EnvValue $bffEnv 'GEO_BASE_URL' 'https://localhost:5062'
        Set-EnvValue $bffEnv 'REDIS_URL' 'rediss://localhost:6380'
        Write-Info 'Creado webadminACB/apps/bff/.env desde .env.example'
    }

    $rootEnv = Join-Path $script:Root 'webadminACB\.env'
    foreach ($name in @('SESSION_SIGNING_SECRET', 'SESSION_ENCRYPTION_KEY', 'SESSION_TTL_SECONDS', 'UPSTREAM_TIMEOUT_MS')) {
        $value = Read-EnvValue $rootEnv $name
        if (-not $value) { continue }
        if ((Read-EnvValue $bffEnv $name) -cne $value) {
            Set-EnvValue $bffEnv $name $value
            Write-Info "Sincronizado $name en webadminACB/apps/bff/.env"
        }
    }
    Protect-File $bffEnv
}

function Resolve-TlsDirectory {
    $declared = @()
    foreach ($repo in $script:Repos) {
        $value = Read-EnvValue (Join-Path $script:Root "$($repo.Name)\.env") 'ACB_TLS_DIR'
        if ($value) { $declared += $value }
    }
    $unique = @($declared | Select-Object -Unique)

    if ($TlsDirectory) { $candidate = $TlsDirectory }
    elseif ($env:ACB_TLS_DIR) { $candidate = $env:ACB_TLS_DIR }
    elseif ($unique.Count -eq 1) { $candidate = $unique[0] }
    elseif ($unique.Count -gt 1) {
        Fail ("Los .env usan directorios TLS distintos: " + ($unique -join ', ') + ". Ejecuta con -TlsDirectory <ruta>.")
    }
    else { $candidate = Join-Path $env:LOCALAPPDATA 'ACB\tls-dev' }

    $full = [IO.Path]::GetFullPath($candidate).TrimEnd('\', '/')
    $rootEdge = $script:Root.TrimEnd('\', '/')
    if ($full.Equals($rootEdge, [StringComparison]::OrdinalIgnoreCase) -or
        $full.StartsWith($rootEdge + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        Fail 'ACB_TLS_DIR debe estar fuera de la carpeta del proyecto.'
    }
    [IO.Directory]::CreateDirectory($full) | Out-Null

    $composePath = $full.Replace('\', '/')
    foreach ($repo in $script:Repos) {
        Set-EnvValue (Join-Path $script:Root "$($repo.Name)\.env") 'ACB_TLS_DIR' $composePath
    }
    $env:ACB_TLS_DIR = $full
    return $full
}

function Resolve-TruststorePassword {
    param([string]$TlsDir)
    $passwordFile = Join-Path $TlsDir '.truststore-password'
    $truststore = Join-Path $TlsDir 'truststore.p12'

    $stored = if (Test-Path -LiteralPath $passwordFile) { ([IO.File]::ReadAllText($passwordFile)).Trim() } else { '' }
    $configuredUrl = Read-EnvValue (Join-Path $script:Root 'adminACB\.env') 'ACB_TLS_TRUSTSTORE_PASSWORD_URL'
    $configured = if ($configuredUrl) { [Uri]::UnescapeDataString($configuredUrl) } else { '' }
    $fromEnv = if ($env:ACB_TLS_TRUSTSTORE_PASSWORD) { $env:ACB_TLS_TRUSTSTORE_PASSWORD } else { '' }
    $fromEnvUrl = if ($env:ACB_TLS_TRUSTSTORE_PASSWORD_URL) { [Uri]::UnescapeDataString($env:ACB_TLS_TRUSTSTORE_PASSWORD_URL) } else { '' }

    $candidates = @($stored, $configured, $fromEnv, $fromEnvUrl) | Where-Object { $_ }
    $unique = @($candidates | Select-Object -Unique)
    if ($unique.Count -gt 1) {
        Fail 'Hay contrasenas del truststore distintas en .truststore-password, adminACB/.env o el entorno. Deja un solo valor.'
    }

    if ($stored) { $password = $stored }
    elseif ($configured) { $password = $configured }
    elseif ($fromEnv) { $password = $fromEnv }
    elseif ($fromEnvUrl) { $password = $fromEnvUrl }
    elseif (Test-Path -LiteralPath $truststore) {
        Fail "Existe $truststore pero falta su contrasena (.truststore-password)."
    }
    else { $password = New-RandomUrlSafe 32 }

    if ($password.Length -lt 12) { Fail 'La contrasena del truststore debe tener al menos 12 caracteres.' }

    $env:ACB_TLS_TRUSTSTORE_PASSWORD = $password
    if (-not (Test-Path -LiteralPath $passwordFile)) {
        [IO.File]::WriteAllText($passwordFile, $password + "`n", [Text.UTF8Encoding]::new($false))
        Protect-File $passwordFile
    }
    $encoded = [Uri]::EscapeDataString($password)
    Set-EnvValue (Join-Path $script:Root 'adminACB\.env') 'ACB_TLS_TRUSTSTORE_PASSWORD_URL' $encoded
    return $password
}

function Initialize-Certificates {
    param([string]$TlsDir, [string]$Password)
    $certScript = Join-Path $script:Root 'gatewayACB\scripts\New-AcbTlsDevCertificates.ps1'
    if (-not (Test-Path -LiteralPath $certScript)) {
        Fail 'No se encontro gatewayACB\scripts\New-AcbTlsDevCertificates.ps1.'
    }
    $env:ACB_TLS_TRUSTSTORE_PASSWORD = $Password
    Write-Info 'Validando certificados TLS (se reutilizan si son validos)...'
    try {
        & $certScript -OutputDirectory $TlsDir
    }
    catch {
        Fail "Fallo la preparacion de certificados TLS: $($_.Exception.Message)"
    }
}

function Initialize-Network {
    $inspect = Invoke-DockerCapture -WorkDir $script:Root -Arguments @('network', 'inspect', 'acb-net')
    if ($inspect.ExitCode -eq 0) { return }
    Write-Info 'Creando red acb-net...'
    $code = Invoke-Docker -WorkDir $script:Root -Arguments @('network', 'create', 'acb-net')
    if ($code -ne 0) { Fail 'No se pudo crear la red acb-net.' }
}

function Test-ImagesPresent {
    param([string]$Dir, [string]$ComposeFile)
    $result = Invoke-DockerCapture -WorkDir $Dir -Arguments @('compose', '-f', $ComposeFile, 'config', '--images')
    if ($result.ExitCode -ne 0) { return $false }
    $images = @($result.Output | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -ne '<no value>' -and $_ -notmatch '\s' } | Select-Object -Unique)
    if ($images.Count -eq 0) { return $false }
    foreach ($image in $images) {
        $inspect = Invoke-DockerCapture -WorkDir $Dir -Arguments @('image', 'inspect', $image)
        if ($inspect.ExitCode -ne 0) {
            Write-Info "Imagen no encontrada: $image"
            return $false
        }
    }
    return $true
}

function Show-AdminBootstrapDiagnostics {
    $dir = Join-Path $script:Root 'adminACB'
    Write-Host ''
    Write-Host 'Estado de adminACB:' -ForegroundColor Yellow
    $null = Invoke-Docker -WorkDir $dir -Arguments @('compose', '-f', 'docker-compose.yml', 'ps', '-a')
    Write-Host ''
    Write-Host 'Logs del bootstrap MySQL (ultimas lineas):' -ForegroundColor Yellow
    $null = Invoke-Docker -WorkDir $dir -Arguments @('compose', '-f', 'docker-compose.yml', 'logs', '--tail', '120', 'acb_mysql_replication_bootstrap')
}

function Start-Repo {
    param($Repo)
    $dir = Join-Path $script:Root $Repo.Name
    $needsBuild = $Rebuild -or (-not (Test-ImagesPresent -Dir $dir -ComposeFile $Repo.Compose))

    $arguments = @('compose', '-f', $Repo.Compose)
    if ($Tunnel -and $Repo.Tunnel) { $arguments += @('--profile', 'tunnel') }
    $arguments += @('up', '-d', '--remove-orphans', '--quiet-pull')
    if ($needsBuild) { $arguments += @('--build', '--quiet-build') }

    if ($needsBuild) { Write-Step "$($Repo.Name): compilando y levantando" }
    else { Write-Step "$($Repo.Name): levantando" }

    $result = Invoke-DockerLogged -WorkDir $dir -Arguments $arguments
    if ($result.ExitCode -eq 0) { return }

    if ($result.Output -match 'already in use by container|Conflict\. The container name') {
        Write-Host ''
        Write-Info 'Detectado un contenedor huerfano con el mismo nombre; limpiando este stack sin borrar volumenes...'
        $downArgs = @('compose', '-f', $Repo.Compose, '--profile', 'tunnel', 'down', '--remove-orphans')
        $null = Invoke-Docker -WorkDir $dir -Arguments $downArgs
        $retry = Invoke-DockerLogged -WorkDir $dir -Arguments $arguments
        if ($retry.ExitCode -eq 0) { return }
    }

    if ($Repo.Name -eq 'adminACB') { Show-AdminBootstrapDiagnostics }
    Fail "No se pudo levantar $($Repo.Name). Revisa el error anterior."
}

function Stop-All {
    param([switch]$RemoveVolumes)
    $action = if ($RemoveVolumes) { 'Deteniendo y borrando volumenes' } else { 'Deteniendo contenedores (los datos se conservan)' }
    Write-Step $action
    for ($i = $script:Repos.Count - 1; $i -ge 0; $i--) {
        $repo = $script:Repos[$i]
        $dir = Join-Path $script:Root $repo.Name
        $arguments = @('compose', '-f', $repo.Compose, '--profile', 'tunnel', 'down', '--remove-orphans')
        if ($RemoveVolumes) { $arguments += '-v' }
        Write-Info $repo.Name
        $code = Invoke-Docker -WorkDir $dir -Arguments $arguments
        if ($code -ne 0) { Write-Warning "No se pudo detener $($repo.Name) por completo." }
    }
}

function Test-RepoReady {
    param($Repo)
    $dir = Join-Path $script:Root $Repo.Name

    $expectedResult = Invoke-DockerCapture -WorkDir $dir -Arguments @('compose', '-f', $Repo.Compose, 'config', '--services')
    if ($expectedResult.ExitCode -ne 0) { return $false }
    $expected = @($expectedResult.Output | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[A-Za-z0-9][A-Za-z0-9._-]*$' })
    if ($expected.Count -eq 0) { return $false }

    $psResult = Invoke-DockerCapture -WorkDir $dir -Arguments @('compose', '-f', $Repo.Compose, 'ps', '-a', '--format', 'json')
    if ($psResult.ExitCode -ne 0) { return $false }

    $objects = @()
    foreach ($line in $psResult.Output) {
        $trim = $line.Trim()
        if (-not $trim.StartsWith('{')) { continue }
        try { $objects += ($trim | ConvertFrom-Json) }
        catch { return $false }
    }

    $oneShotServices = @('acb_mongo_replica_set_init', 'acb_mysql_replication_bootstrap')
    foreach ($service in $expected) {
        $object = @($objects | Where-Object { $_.Service -eq $service } | Select-Object -First 1)
        if ($object.Count -eq 0) { return $false }
        $item = $object[0]
        if ($oneShotServices -contains $service) {
            if ($item.State -eq 'exited') {
                if ([int]$item.ExitCode -eq 0) { continue }
                Fail "El servicio $service termino con error (codigo $($item.ExitCode)). Revisa: docker compose -f $($Repo.Name)/$($Repo.Compose) logs $service"
            }
            return $false
        }
        if ($item.State -ne 'running') { return $false }
        if ($item.Health -and $item.Health -ne 'healthy') { return $false }
    }
    return $true
}

function Wait-ForContainers {
    param([int]$TimeoutMinutes = 15)
    Write-Step 'Esperando contenedores'
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    foreach ($repo in $script:Repos) {
        Write-Info $repo.Name
        $repoStart = Get-Date
        $attempt = 0
        while ($true) {
            $attempt++
            if (Test-RepoReady -Repo $repo) { break }
            if ((Get-Date) -gt $deadline) {
                Fail "Timeout esperando los contenedores de $($repo.Name). Revisa: docker compose -f $($repo.Name)/$($repo.Compose) ps -a"
            }
            if ($attempt % 10 -eq 0) {
                $elapsed = [int]((Get-Date) - $repoStart).TotalSeconds
                Write-Info "  esperando $($repo.Name)... (${elapsed}s)"
            }
            Start-Sleep -Seconds 3
        }
        Write-Ok "$($repo.Name) arriba"
    }
}

function Wait-HttpStatus {
    param(
        [string]$Url,
        [string]$CaFile,
        [string]$Label,
        [int]$TimeoutSeconds = 600
    )
    $start = Get-Date
    $deadline = $start.AddSeconds($TimeoutSeconds)
    $attempt = 0
    while ((Get-Date) -lt $deadline) {
        $attempt++
        $previous = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $status = & curl.exe --silent --show-error --ssl-revoke-best-effort --max-time 10 --cacert $CaFile --output NUL --write-out '%{http_code}' $Url 2>$null
            $code = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $previous
        }
        $statusText = [string]($status | Select-Object -Last 1)
        if ($code -eq 0 -and [int]$statusText -ge 200 -and [int]$statusText -lt 500) {
            Write-Ok "$Label responde ($statusText)"
            return
        }
        if ($attempt % 10 -eq 0) {
            $elapsed = [int]((Get-Date) - $start).TotalSeconds
            Write-Info "Esperando $Label... (${elapsed}s)"
        }
        Start-Sleep -Seconds 3
    }
    Fail "Timeout esperando $Label ($Url)."
}

function Wait-ForHttp {
    param([string]$TlsDir)
    Write-Step 'Esperando endpoints HTTPS'
    $ca = Join-Path $TlsDir 'ca.crt'
    $presentationPort = Read-EnvValue (Join-Path $script:Root 'presentationACB\.env') 'HTTPS_PORT'
    if (-not $presentationPort) { $presentationPort = '8443' }
    $webPort = Read-EnvValue (Join-Path $script:Root 'webadminACB\.env') 'WEB_PORT'
    if (-not $webPort) { $webPort = '8280' }

    Wait-HttpStatus -Url 'https://localhost:5062/api/v1/health' -CaFile $ca -Label 'API Gateway' -TimeoutSeconds 600
    Wait-HttpStatus -Url 'https://localhost:8081/actuator/health' -CaFile $ca -Label 'admin_operation' -TimeoutSeconds 300
    Wait-HttpStatus -Url 'https://localhost:8082/actuator/health' -CaFile $ca -Label 'admin_routes' -TimeoutSeconds 300
    Wait-HttpStatus -Url 'https://localhost:8083/actuator/health' -CaFile $ca -Label 'admin_users' -TimeoutSeconds 300
    Wait-HttpStatus -Url 'https://localhost:8084/actuator/health' -CaFile $ca -Label 'auth' -TimeoutSeconds 300
    Wait-HttpStatus -Url "https://localhost:$presentationPort/" -CaFile $ca -Label 'app de guias' -TimeoutSeconds 300
    Wait-HttpStatus -Url "https://localhost:$presentationPort/api/geo/routes" -CaFile $ca -Label 'app de guias -> Gateway -> geoloca' -TimeoutSeconds 300
    Wait-HttpStatus -Url "https://localhost:$webPort/api/health" -CaFile $ca -Label 'web admin' -TimeoutSeconds 300
}

function Show-Summary {
    param([string]$TlsDir, [string]$SeedStatus)
    $presentationPort = Read-EnvValue (Join-Path $script:Root 'presentationACB\.env') 'HTTPS_PORT'
    if (-not $presentationPort) { $presentationPort = '8443' }
    $webPort = Read-EnvValue (Join-Path $script:Root 'webadminACB\.env') 'WEB_PORT'
    if (-not $webPort) { $webPort = '8280' }

    Write-Host ''
    Write-Host 'ACB listo' -ForegroundColor Green
    Write-Host "  App guias:    https://localhost:$presentationPort"
    Write-Host "  Web admin:    https://localhost:$webPort"
    Write-Host "  API Gateway:  https://localhost:5062/api/v1/health"
    Write-Host '  Usuario demo: jbeltrano / guia2026'
    Write-Host "  CA local:     $(Join-Path $TlsDir 'ca.crt')"
    Write-Host '                (confiar manualmente en el navegador la primera vez)'
    Write-Host "  Datos demo:   $SeedStatus"
    Write-Host ''
    Write-Host 'Detener:        .\Start-ACB.ps1 -Stop'
    Write-Host 'Reiniciar:      .\Start-ACB.ps1'
    Write-Host 'Solo preparar:  .\Start-ACB.ps1 -PrepareOnly'
    Write-Host 'Borrar datos:   .\Start-ACB.ps1 -Reset'
    Write-Host 'Recompilar:     .\Start-ACB.ps1 -Rebuild'
    Write-Host 'Con tunnel:     .\Start-ACB.ps1 -Tunnel'
    Write-Host ''
}

$seedStatus = 'omitidos'
try {
    Write-Step 'Comprobando Docker'
    $dockerInfo = Invoke-DockerCapture -WorkDir $script:Root -Arguments @('info')
    if ($dockerInfo.ExitCode -ne 0) {
        Fail 'Docker no responde. Inicia Docker Desktop y vuelve a ejecutar el script.'
    }
    Write-Ok 'Docker disponible'

    if ($Stop) {
        Stop-All
        Write-Host ''
        Write-Host 'Stacks detenidos. Los datos se conservaron.' -ForegroundColor Green
        exit 0
    }

    Initialize-EnvFiles
    Initialize-SharedSecrets
    Initialize-BffEnv

    $tls = Resolve-TlsDirectory
    Write-Ok "Directorio TLS: $tls"

    $truststorePassword = Resolve-TruststorePassword -TlsDir $tls
    Initialize-Certificates -TlsDir $tls -Password $truststorePassword

    foreach ($repo in $script:Repos) {
        Protect-File (Join-Path $script:Root "$($repo.Name)\.env")
        $configCheck = Invoke-DockerCapture -WorkDir (Join-Path $script:Root $repo.Name) -Arguments @('compose', '-f', $repo.Compose, 'config', '--quiet')
        if ($configCheck.ExitCode -ne 0) { Fail "Compose invalido: $($repo.Name)" }
    }

    if ($PrepareOnly) {
        Write-Output "Preparacion TLS y cinco Compose: OK. Directorio: $tls"
        exit 0
    }

    Initialize-Network

    if ($Reset) {
        Write-Host ''
        Write-Host 'ATENCION: -Reset elimina contenedores y volumenes de los 5 stacks.' -ForegroundColor Yellow
        Stop-All -RemoveVolumes
    }

    foreach ($repo in $script:Repos) {
        Start-Repo -Repo $repo
    }

    Wait-ForContainers
    Wait-ForHttp -TlsDir $tls

    if (-not $SkipSeed) {
        Write-Step 'Cargando datos demo'
        $seedScript = Join-Path $script:Root 'Seed-Demo.ps1'
        if (-not (Test-Path -LiteralPath $seedScript)) { Fail 'No se encontro Seed-Demo.ps1.' }
        try {
            & $seedScript
            $seedStatus = 'cargados'
            Write-Ok 'Datos demo cargados'
        }
        catch {
            $seedStatus = 'fallaron'
            Write-Host ''
            Write-Host "ERROR al cargar datos demo: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host 'El stack sigue arriba; puedes reintentar con: .\Seed-Demo.cmd' -ForegroundColor Yellow
        }
    }

    Show-Summary -TlsDir $tls -SeedStatus $seedStatus
    if ($seedStatus -eq 'fallaron') { exit 1 }
    exit 0
}
catch {
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
