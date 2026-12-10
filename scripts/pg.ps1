param(
    [Parameter(Position = 0)][string]$Command = 'help',
    [Parameter(Position = 1, ValueFromRemainingArguments = $true)][string[]]$Rest = @()
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
trap { Write-Host "error: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }

$Root = Split-Path -Parent $PSScriptRoot
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Read-EnvFile([string]$Path) {
    $h = @{}
    if (Test-Path $Path) {
        foreach ($line in Get-Content $Path) {
            if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$') { $h[$Matches[1]] = $Matches[2].Trim('"') }
        }
    }
    $h
}

if (-not (Test-Path "$Root\.env")) { Copy-Item "$Root\.env.example" "$Root\.env" }
$Cfg = Read-EnvFile "$Root\.env"
function Get-Cfg([string]$Key, [string]$Default) { if ($Cfg[$Key]) { $Cfg[$Key] } else { $Default } }

$PgVersion = Get-Cfg 'PG_VERSION' '14.12'
$PgMajor = $PgVersion.Split('.')[0]
$Port = Get-Cfg 'PG_PORT' '5432'
$SuperUser = Get-Cfg 'PG_SUPERUSER' 'postgres'
$Password = Get-Cfg 'PG_PASSWORD' 'postgres'
$AppDb = Get-Cfg 'APP_DB' 'app'
$PanelPort = Get-Cfg 'PANEL_PORT' '8432'

$Versions = Get-Content "$Root\config\versions.json" -Raw | ConvertFrom-Json
$PgInfo = $Versions.postgres.$PgVersion
if (-not $PgInfo) { throw "PG_VERSION $PgVersion is not listed in config\versions.json" }

$PgHome = "$Root\runtime\postgres\$PgVersion"
$PgBin = "$PgHome\bin"
$DataDir = "$Root\data\$PgMajor"
$LogDir = "$Root\logs"
$LogFile = "$LogDir\postgres-$PgMajor.log"
$PyHome = "$Root\runtime\python\$($Versions.python.version)"
$Python = "$PyHome\python.exe"
$Dbmate = "$Root\runtime\dbmate\$($Versions.dbmate.version)\dbmate.exe"
$PgAdminHome = "$Root\runtime\pgadmin\$($PgInfo.pgadmin)"
$PgAdminData = "$Root\pgadmin-data"
$MigrationsDir = "$Root\db\migrations"
$SchemaFile = "$Root\db\schema.sql"

$env:PGHOST = '127.0.0.1'
$env:PGPORT = $Port
$env:PGUSER = $SuperUser
$env:PGPASSWORD = $Password
$env:PATH = "$PgBin;$env:PATH"

function Invoke-Exe([string]$Exe, [string[]]$ArgList, [switch]$Capture, [switch]$AllowFail) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & $Exe @ArgList 2>&1 | ForEach-Object { "$_" } }
    finally { $ErrorActionPreference = $old }
    $code = $LASTEXITCODE
    if (-not $Capture) { $out | ForEach-Object { Write-Host $_ } }
    if ($code -ne 0 -and -not $AllowFail) {
        if ($Capture) { $out | ForEach-Object { Write-Host $_ } }
        throw "$(Split-Path -Leaf $Exe) exited with code $code"
    }
    if ($Capture) { , $out }
}

function New-Dir([string]$Path) { if (-not (Test-Path $Path)) { New-Item -ItemType Directory -Force $Path | Out-Null } }

function New-Zip([string]$Dir, [string]$Zip) {
    if (Test-Path $Zip) { Remove-Item $Zip -Force }
    $z = [IO.Compression.ZipFile]::Open($Zip, 'Create')
    try {
        Get-ChildItem $Dir -Recurse -File | ForEach-Object {
            $rel = $_.FullName.Substring($Dir.Length + 1) -replace '\\', '/'
            [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($z, $_.FullName, $rel, 'Optimal')
        }
    }
    finally { $z.Dispose() }
}

function Get-Artifact($Info) {
    New-Dir "$Root\downloads"
    $dest = "$Root\downloads\$($Info.file)"
    if (-not (Test-Path $dest)) {
        Write-Host "Downloading $($Info.file)"
        $part = "$dest.part"
        $done = $false
        if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
            # revocation servers are often blocked on corporate networks; the sha256 check covers integrity
            $null = Invoke-Exe 'curl.exe' @('-fsSL', '--retry', '3', '--ssl-revoke-best-effort', '-o', $part, $Info.url) -Capture -AllowFail
            $done = $LASTEXITCODE -eq 0
        }
        if (-not $done) {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -Uri $Info.url -OutFile $part -UseBasicParsing
        }
        Move-Item $part $dest -Force
    }
    $hash = (Get-FileHash $dest -Algorithm SHA256).Hash.ToLower()
    if ($hash -ne $Info.sha256) {
        Remove-Item $dest -Force
        throw "Checksum mismatch for $($Info.file). Deleted it, run setup again."
    }
    $dest
}

function Expand-ZipPart([string]$Zip, [string]$Prefix, [string]$Dest, [string[]]$Include = @('*'), [string[]]$Exclude = @()) {
    $tmp = "$Dest.partial"
    if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
    $z = [IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        foreach ($e in $z.Entries) {
            if (-not $e.FullName.StartsWith($Prefix) -or $e.FullName.EndsWith('/')) { continue }
            $rel = $e.FullName.Substring($Prefix.Length)
            $keep = $false
            foreach ($p in $Include) { if ($rel -like $p) { $keep = $true; break } }
            foreach ($p in $Exclude) { if ($rel -like $p) { $keep = $false; break } }
            if (-not $keep) { continue }
            $target = Join-Path $tmp ($rel -replace '/', '\')
            New-Dir (Split-Path -Parent $target)
            [IO.Compression.ZipFileExtensions]::ExtractToFile($e, $target, $true)
        }
    }
    finally { $z.Dispose() }
    New-Dir (Split-Path -Parent $Dest)
    Move-Item $tmp $Dest
}

function Install-Postgres {
    if (Test-Path "$PgBin\postgres.exe") { return }
    $zip = Get-Artifact $PgInfo
    Write-Host "Extracting PostgreSQL $PgVersion"
    Expand-ZipPart $zip 'pgsql/' $PgHome @('bin/*', 'lib/*', 'share/*') @('bin/stackbuilder.exe', 'bin/wx*.dll')
}

function Install-PgAdmin {
    if (Test-Path "$PgAdminHome\runtime\pgAdmin4.exe") { return }
    $zip = Get-Artifact $PgInfo
    Write-Host "Extracting pgAdmin $($PgInfo.pgadmin) (takes a minute)"
    Expand-ZipPart $zip 'pgsql/pgAdmin 4/' $PgAdminHome
}

function Install-Python {
    if (-not (Test-Path $Python)) {
        $zip = Get-Artifact $Versions.python
        Write-Host "Extracting Python $($Versions.python.version)"
        Expand-ZipPart $zip '' $PyHome
        $pth = Get-ChildItem $PyHome -Filter '*._pth' | Select-Object -First 1
        $stdlib = (Get-ChildItem $PyHome -Filter 'python3*.zip' | Select-Object -First 1).Name
        Set-Content -Path $pth.FullName -Value @($stdlib, '.', 'Lib\site-packages', 'import site') -Encoding ASCII
    }
    $stamp = "$PyHome\Lib\site-packages\.requirements"
    $req = Get-Content "$Root\panel\requirements.txt" -Raw
    if ((Test-Path $stamp) -and ((Get-Content $stamp -Raw) -eq $req)) { return }
    $pip = Get-Artifact $Versions.pip
    Write-Host 'Installing Control Panel packages'
    Invoke-Exe $Python @($pip, 'install', '--quiet', '--disable-pip-version-check', '--no-warn-script-location',
        '--target', "$PyHome\Lib\site-packages", '--upgrade', '-r', "$Root\panel\requirements.txt")
    Set-Content -Path $stamp -Value $req -NoNewline
}

function Install-Dbmate {
    if (Test-Path $Dbmate) { return }
    $exe = Get-Artifact $Versions.dbmate
    New-Dir (Split-Path -Parent $Dbmate)
    Copy-Item $exe $Dbmate
}

function Assert-Installed {
    if (-not (Test-Path "$PgBin\postgres.exe")) { throw 'PostgreSQL is not installed. Run: pg setup' }
}

function Assert-DataDir {
    if (-not (Test-Path "$DataDir\PG_VERSION")) { throw 'No cluster yet. Run: pg init' }
    $v = (Get-Content "$DataDir\PG_VERSION" -Raw).Trim()
    if ($v -ne $PgMajor) { throw "data\$PgMajor was created by PostgreSQL $v, not $PgMajor" }
}

function Test-Running {
    if (-not (Test-Path "$DataDir\PG_VERSION")) { return $false }
    $null = Invoke-Exe "$PgBin\pg_ctl.exe" @('status', '-D', $DataDir) -Capture -AllowFail
    $LASTEXITCODE -eq 0
}

function Initialize-Cluster {
    Assert-Installed
    if (Test-Path "$DataDir\PG_VERSION") { Write-Host "Cluster already exists in data\$PgMajor"; return }
    New-Dir (Split-Path -Parent $DataDir)
    $pwFile = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($pwFile, $Password)
        Invoke-Exe "$PgBin\initdb.exe" @('-D', $DataDir, '-U', $SuperUser, '-E', 'UTF8', '--locale=C',
            '--auth=scram-sha-256', "--pwfile=$pwFile") -Capture | Out-Null
    }
    finally { Remove-Item $pwFile -Force -ErrorAction SilentlyContinue }
    Copy-Item "$Root\config\postgresql.local.conf" "$DataDir\postgresql.local.conf"
    Copy-Item "$Root\config\pg_hba.conf" "$DataDir\pg_hba.conf" -Force
    Add-Content "$DataDir\postgresql.conf" "`ninclude_if_exists = 'postgresql.local.conf'"
    Write-Host "Initialized cluster in data\$PgMajor (superuser: $SuperUser)"
}

function Get-PortOwner {
    $c = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { (Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue).ProcessName }
}

function Start-Server {
    Assert-Installed
    Assert-DataDir
    if (Test-Running) { Write-Host "Already running on port $Port"; return }
    $owner = Get-PortOwner
    if ($owner) { throw "Port $Port is already in use by '$owner'. Change PG_PORT in .env" }
    New-Dir $LogDir
    # ShellExecute so postgres doesn't inherit our stdout/stderr handles
    $p = Start-Process -FilePath "$PgBin\pg_ctl.exe" -WindowStyle Hidden -PassThru `
        -ArgumentList @('start', '-w', '-t', '60', '-D', "`"$DataDir`"", '-l', "`"$LogFile`"", '-o', "`"-p $Port`"")
    $null = $p.Handle
    $p.WaitForExit()
    if ($p.ExitCode -ne 0) {
        Get-Content $LogFile -Tail 15 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ }
        throw 'Server failed to start (log above)'
    }
    Write-Host "PostgreSQL $PgVersion running on 127.0.0.1:$Port"
    Confirm-AppDb
}

function Confirm-AppDb {
    $exists = Invoke-Exe "$PgBin\psql.exe" @('-d', 'postgres', '-Atc', "select 1 from pg_database where datname = '$AppDb'") -Capture
    if (-not ($exists -join '')) {
        Invoke-Exe "$PgBin\createdb.exe" @($AppDb)
        Write-Host "Created database '$AppDb'"
    }
}

function Stop-Server {
    if (-not (Test-Running)) { Write-Host 'Not running'; return }
    Invoke-Exe "$PgBin\pg_ctl.exe" @('stop', '-D', $DataDir, '-m', 'fast', '-w') -Capture | Out-Null
    Write-Host 'Stopped'
}

function Show-Status {
    Write-Host "Version : $PgVersion"
    Write-Host "Port    : $Port"
    Write-Host "Data    : data\$PgMajor"
    if (-not (Test-Path "$PgBin\postgres.exe")) { Write-Host 'State   : not installed'; return }
    if (-not (Test-Path "$DataDir\PG_VERSION")) { Write-Host 'State   : not initialized'; return }
    if (Test-Running) { Write-Host 'State   : running' } else { Write-Host 'State   : stopped' }
}

function Assert-Running { if (-not (Test-Running)) { throw 'Server is not running. Run: pg start' } }

function Get-DbUrl([string]$Db) {
    $u = [uri]::EscapeDataString($SuperUser); $p = [uri]::EscapeDataString($Password)
    "postgres://${u}:${p}@127.0.0.1:${Port}/${Db}?sslmode=disable"
}

function Get-PreprodUrl {
    $pp = Read-EnvFile "$Root\.env.preprod"
    if (-not $pp['DATABASE_URL']) { throw 'Set DATABASE_URL in .env.preprod (see .env.preprod.example)' }
    $pp['DATABASE_URL']
}

function Invoke-Dbmate([string]$Url, [string[]]$ArgList, [switch]$NoDump, [string]$Schema = $SchemaFile, [switch]$Capture, [switch]$AllowFail) {
    Install-Dbmate
    $env:DATABASE_URL = $Url
    $base = @('--migrations-dir', $MigrationsDir, '--schema-file', $Schema)
    if ($NoDump) { $base += '--no-dump-schema' }
    try { Invoke-Exe $Dbmate ($base + $ArgList) -Capture:$Capture -AllowFail:$AllowFail }
    finally { Remove-Item Env:\DATABASE_URL -ErrorAction SilentlyContinue }
}

function Get-Opt([string]$Name) {
    $i = [array]::IndexOf($Rest, $Name)
    if ($i -ge 0 -and $i + 1 -lt $Rest.Count) { $Rest[$i + 1] }
}
function Test-Flag([string]$Name) { $Rest -contains $Name }

function Get-MigrationFiles { @(Get-ChildItem $MigrationsDir -Filter '*.sql' -ErrorAction SilentlyContinue | Sort-Object Name) }

function Test-HasDown([string]$Path) {
    $text = [IO.File]::ReadAllText($Path)
    $i = $text.IndexOf('-- migrate:down')
    if ($i -lt 0) { return $false }
    $body = $text.Substring($i).Split("`n") | Select-Object -Skip 1 |
        Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('--') }
    [bool]$body
}

function Import-Migrations([string]$Src) {
    if (-not (Test-Path $Src -PathType Container)) { throw "Folder not found: $Src" }
    New-Dir $MigrationsDir
    $src = (Resolve-Path $Src).Path.TrimEnd('\')
    $inPlace = $src -eq (Resolve-Path $MigrationsDir).Path.TrimEnd('\')
    $natural = { [regex]::Replace($_.Name, '\d+', { param($m) $m.Value.PadLeft(10, '0') }) }
    $files = @(Get-ChildItem $src -Filter '*.sql' | Sort-Object $natural)
    if ($inPlace) { $files = @($files | Where-Object { $_.Name -notmatch '^\d{14}_' }) }
    if ($files.Count -eq 0) { Write-Host 'Nothing to import'; return }
    $existing = @(Get-MigrationFiles | Where-Object { $_.Name -match '^\d{14}_' })
    $next = 1
    if ($existing.Count) { $next = [int64]($existing[-1].Name.Substring(0, 14)) + 1 }
    $utf8 = New-Object Text.UTF8Encoding($false)
    foreach ($f in $files) {
        $text = (Get-Content $f.FullName -Raw -Encoding UTF8)
        if ($null -eq $text) { $text = '' }
        if ($text -match '(?m)^\s*\\') { Write-Host "  warning: $($f.Name) has psql meta-commands (\...), which dbmate can't run" -ForegroundColor Yellow }
        if ($text -notmatch '--\s*migrate:up') {
            $opts = if ($text -match '(?i)\bconcurrently\b|\bcreate\s+database\b|\bvacuum\b') { ' transaction:false' } else { '' }
            $text = "-- migrate:up$opts`n" + $text.TrimEnd() + "`n`n-- migrate:down`n"
        }
        $base = [IO.Path]::GetFileNameWithoutExtension($f.Name) -replace '[^A-Za-z0-9_]+', '_'
        $name = '{0:D14}_{1}.sql' -f $next, $base
        [IO.File]::WriteAllText((Join-Path $MigrationsDir $name), ($text -replace "`r`n", "`n"), $utf8)
        if ($inPlace) { Remove-Item $f.FullName }
        Write-Host "  $($f.Name) -> $name"
        $next++
    }
    Write-Host "Imported $($files.Count) file(s). Check the order above, then run: pg migrate up"
}

function Invoke-Verify {
    Assert-Running
    $files = Get-MigrationFiles
    if ($files.Count -eq 0) { Write-Host 'No migrations to verify'; return $true }
    $vdb = "${AppDb}_verify"
    $url = Get-DbUrl $vdb
    $tmpSchema = Join-Path ([IO.Path]::GetTempPath()) "schema-verify-$PID.sql"
    $ok = $true
    try {
        Invoke-Exe "$PgBin\dropdb.exe" @('--if-exists', '--force', $vdb) -Capture | Out-Null
        Invoke-Exe "$PgBin\createdb.exe" @($vdb) -Capture | Out-Null
        Write-Host "1/3 apply all $($files.Count) migrations from scratch"
        Invoke-Dbmate $url @('up') -NoDump -Capture | Out-Null
        if (Test-HasDown $files[-1].FullName) {
            Write-Host "2/3 rollback + reapply $($files[-1].Name)"
            Invoke-Dbmate $url @('rollback') -NoDump -Capture | Out-Null
            Invoke-Dbmate $url @('up') -NoDump -Capture | Out-Null
        }
        else {
            Write-Host "2/3 skipped: $($files[-1].Name) has no migrate:down" -ForegroundColor Yellow
        }
        Write-Host '3/3 compare schema with db\schema.sql'
        Invoke-Dbmate $url @('dump') -Schema $tmpSchema -Capture | Out-Null
        if (-not (Test-Path $SchemaFile)) {
            Write-Host '  db\schema.sql missing, run: pg migrate up' -ForegroundColor Yellow
            $ok = $false
        }
        else {
            $diff = Compare-Object (Get-Content $SchemaFile) (Get-Content $tmpSchema)
            if ($diff) {
                $ok = $false
                Write-Host '  schema drift: db\schema.sql does not match a fresh build' -ForegroundColor Yellow
                $diff | Select-Object -First 20 | ForEach-Object {
                    $side = if ($_.SideIndicator -eq '<=') { '  schema.sql ' } else { '  fresh      ' }
                    Write-Host "$side $($_.InputObject)"
                }
                Write-Host '  If you edited the local db by hand, write a migration for it. If migrations are not applied locally, run: pg migrate up'
            }
        }
    }
    catch { $ok = $false; Write-Host "  $($_.Exception.Message)" -ForegroundColor Yellow }
    finally {
        Invoke-Exe "$PgBin\dropdb.exe" @('--if-exists', '--force', $vdb) -Capture -AllowFail | Out-Null
        Remove-Item $tmpSchema -ErrorAction SilentlyContinue
    }
    if ($ok) { Write-Host 'verify: PASS' -ForegroundColor Green } else { Write-Host 'verify: FAIL' -ForegroundColor Red }
    $ok
}

function Invoke-Migrate {
    $sub = if ($Rest.Count -gt 0) { $Rest[0] } else { 'status' }
    $target = Get-Opt '--target'
    if ($target -and $target -ne 'preprod') { throw "Unknown target '$target'" }
    if ($sub -eq 'new') {
        if ($Rest.Count -lt 2) { throw 'Usage: pg migrate new <name>' }
        New-Dir $MigrationsDir
        Invoke-Dbmate (Get-DbUrl $AppDb) @('new', $Rest[1]) -NoDump
        return
    }
    if ($sub -eq 'import') {
        $from = if ($Rest.Count -gt 1) { $Rest[1] } else { $MigrationsDir }
        Import-Migrations $from
        return
    }
    if ($sub -eq 'verify') { if (-not (Invoke-Verify)) { exit 1 }; return }
    if ($target) {
        $url = Get-PreprodUrl
        if ($sub -in 'up', 'rollback', 'down') {
            $answer = Read-Host "Type 'preprod' to run '$sub' against preprod"
            if ($answer -ne 'preprod') { throw 'Cancelled' }
        }
        $dbArgs = if ($sub -eq 'down') { @('rollback') } else { @($sub) }
        Invoke-Dbmate $url $dbArgs -NoDump
        return
    }
    Assert-Running
    switch ($sub) {
        'up' { Invoke-Dbmate (Get-DbUrl $AppDb) @('up') }
        { $_ -in 'down', 'rollback' } { Invoke-Dbmate (Get-DbUrl $AppDb) @('rollback') }
        'status' { Invoke-Dbmate (Get-DbUrl $AppDb) @('status') -NoDump -AllowFail }
        'dump' { Invoke-Dbmate (Get-DbUrl $AppDb) @('dump') }
        default { throw "Unknown migrate command '$sub'. Use: new, up, down, status, verify, dump" }
    }
}

function New-Release {
    if (-not (Test-Flag '--skip-verify')) {
        if (-not (Invoke-Verify)) { throw 'verify failed, release not built (use --skip-verify to force)' }
    }
    $files = Get-MigrationFiles
    $name = 'release-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
    $out = "$Root\dist\$name"
    New-Dir "$out\db\migrations"
    $files | Copy-Item -Destination "$out\db\migrations"
    if (Test-Path $SchemaFile) { Copy-Item $SchemaFile "$out\db\schema.sql" }
    if (Test-Path "$Root\db\access\roles.sql") { Copy-Item "$Root\db\access\roles.sql" "$out\db\roles.sql" }
    if (Test-Path "$Root\.env.preprod") {
        $pending = Invoke-Dbmate (Get-PreprodUrl) @('status') -NoDump -Capture -AllowFail
        Set-Content "$out\preprod-status.txt" $pending
    }
    $apply = @(
        "# $name",
        '',
        "Built from $($files.Count) migration(s), tested on PostgreSQL $PgVersion.",
        '',
        '## Apply',
        '',
        '```',
        'dbmate --url "$DATABASE_URL" --migrations-dir db/migrations --no-dump-schema status',
        'dbmate --url "$DATABASE_URL" --migrations-dir db/migrations --no-dump-schema up',
        '```',
        '',
        'Only pending migrations are applied; dbmate tracks versions in `schema_migrations`.',
        ''
    )
    if (Test-Path "$out\db\roles.sql") {
        $apply += @('## Access', '', 'Run as a superuser or CREATEROLE user, then set passwords per environment:', '',
            '```', 'psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f db/roles.sql', '```', '')
    }
    Set-Content "$out\APPLY.md" $apply
    Get-ChildItem $out -Recurse -File | Where-Object { $_.Name -ne 'SHA256SUMS' } | ForEach-Object {
        $rel = $_.FullName.Substring($out.Length + 1) -replace '\\', '/'
        "$((Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLower())  $rel"
    } | Set-Content "$out\SHA256SUMS"
    New-Zip $out "$out.zip"
    Write-Host "Release: dist\$name.zip"
}

function Write-PgAdminServers {
    New-Dir $PgAdminData
    $pass = "$PgAdminData\pgpass"
    Set-Content $pass "127.0.0.1:${Port}:*:${SuperUser}:$($Password -replace '([:\\])', '\$1')" -NoNewline -Encoding ASCII
    $servers = @{ Servers = @{ '1' = @{
                Name = "local $PgVersion :$Port"; Group = 'postgreslocal'; Host = '127.0.0.1'; Port = [int]$Port
                MaintenanceDB = 'postgres'; Username = $SuperUser; SSLMode = 'disable'
            }
        }
    }
    $json = "$PgAdminData\servers.json"
    $servers | ConvertTo-Json -Depth 5 | Set-Content $json -Encoding ASCII
    $json
}

function Start-PgAdmin {
    Install-PgAdmin
    New-Dir "$PgAdminData\roaming"; New-Dir "$PgAdminData\local"
    $env:APPDATA = "$PgAdminData\roaming"
    $env:LOCALAPPDATA = "$PgAdminData\local"
    $env:PATH = "$PgAdminHome\runtime;$env:PATH"
    'PGHOST', 'PGPORT', 'PGUSER', 'PGPASSWORD' | ForEach-Object { Remove-Item "Env:\$_" -ErrorAction SilentlyContinue }
    $json = Write-PgAdminServers
    $env:PGPASSFILE = "$PgAdminData\pgpass"
    $marker = "$PgAdminData\.servers-$Port"
    if (-not (Test-Path $marker)) {
        Push-Location "$PgAdminHome\web"
        try {
            if (-not (Test-Path "$PgAdminData\roaming\pgAdmin\pgadmin4.db")) {
                Invoke-Exe "$PgAdminHome\python\python.exe" @('setup.py', 'setup-db') -Capture | Out-Null
            }
            Invoke-Exe "$PgAdminHome\python\python.exe" @('setup.py', 'load-servers', $json) -Capture | Out-Null
        }
        finally { Pop-Location }
        Set-Content $marker '' -NoNewline
    }
    Start-Process -FilePath "$PgAdminHome\runtime\pgAdmin4.exe" -WorkingDirectory "$PgAdminHome\runtime" `
        -ArgumentList "`"--user-data-dir=$PgAdminData\local\pgadmin4\User Data`""
    Write-Host 'pgAdmin starting'
}

function Start-Panel {
    Install-Python
    Write-Host "Control Panel on http://127.0.0.1:$PanelPort (Ctrl+C to stop)"
    $panelArgs = @("$Root\panel\app.py")
    if (-not (Test-Flag '--no-browser')) { $panelArgs += '--open' }
    & $Python @panelArgs
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
}

function Invoke-Dump {
    Assert-Running
    $db = if (Get-Opt '--db') { Get-Opt '--db' } else { $AppDb }
    New-Dir "$Root\backups"
    $file = "$Root\backups\$db-$(Get-Date -Format 'yyyyMMdd-HHmmss').dump"
    Invoke-Exe "$PgBin\pg_dump.exe" @('-Fc', '-d', $db, '-f', $file)
    Write-Host "Saved backups\$(Split-Path -Leaf $file)"
}

function Invoke-Restore {
    Assert-Running
    $file = if ($Rest.Count -gt 0) { $Rest[0] } else { $null }
    if (-not $file) { throw 'Usage: pg restore <file.dump> [--db name]' }
    if (-not (Test-Path $file) -and (Test-Path "$Root\backups\$file")) { $file = "$Root\backups\$file" }
    $db = if (Get-Opt '--db') { Get-Opt '--db' } else { $AppDb }
    Invoke-Exe "$PgBin\pg_restore.exe" @('--clean', '--if-exists', '--no-owner', '-d', $db, $file)
    Write-Host "Restored into '$db'"
}

function Reset-Cluster {
    if (-not (Test-Flag '--force')) {
        $answer = Read-Host "This deletes data\$PgMajor. Type 'reset' to continue"
        if ($answer -ne 'reset') { throw 'Cancelled' }
    }
    Stop-Server
    if (Test-Path $DataDir) { Remove-Item $DataDir -Recurse -Force }
    Initialize-Cluster
    Start-Server
}

function Invoke-Setup {
    if ($Root -match 'OneDrive') { Write-Host 'warning: this folder is synced by OneDrive, which can lock database files' -ForegroundColor Yellow }
    Install-Postgres
    Install-Dbmate
    Install-Python
    if (-not (Test-Flag '--lite')) { Install-PgAdmin }
    Initialize-Cluster
    Write-Host 'Setup done. Next: pg start'
}

function Show-Env {
    Write-Host "`$env:PATH = `"$PgBin;`$env:PATH`""
    Write-Host "`$env:PGHOST = '127.0.0.1'; `$env:PGPORT = '$Port'; `$env:PGUSER = '$SuperUser'; `$env:PGPASSWORD = '$Password'"
    Write-Host "# $(Get-DbUrl $AppDb)"
}

function Show-Help {
    @'
usage: pg <command>

  setup [--lite]          download, verify and extract everything, init cluster
  init                    create the cluster (data dir)
  start | stop | restart | status
  psql [db]               open psql
  ui [--no-browser]       Control Panel
  pgadmin                 launch pgAdmin
  migrate new <name>      new migration file
  migrate import [folder] number plain .sql files and add migrate headers
  migrate up | down | status | dump
  migrate verify          rebuild from scratch in a scratch db and check drift
  migrate status --target preprod
  release [--skip-verify] verify + package migrations for preprod
  dump [--db name]        pg_dump to backups\
  restore <file> [--db]   pg_restore
  reset [--force]         delete and re-create the cluster
  env                     print shell variables for the local server
  bundle [--lite]         build a portable zip in dist\
'@ | Write-Host
}

switch ($Command) {
    'setup' { Invoke-Setup }
    'init' { Initialize-Cluster }
    'start' { Start-Server }
    'stop' { Stop-Server }
    'restart' { Stop-Server; Start-Server }
    'status' { Show-Status }
    'psql' {
        Assert-Running
        $db = if ($Rest.Count -gt 0) { $Rest[0] } else { $AppDb }
        & "$PgBin\psql.exe" -d $db
    }
    'ui' { Start-Panel }
    'pgadmin' { Start-PgAdmin }
    'migrate' { Invoke-Migrate }
    'release' { New-Release }
    'dump' { Invoke-Dump }
    'restore' { Invoke-Restore }
    'reset' { Reset-Cluster }
    'env' { Show-Env }
    'bundle' { & "$Root\tools\bundle.ps1" @Rest; exit $LASTEXITCODE }
    { $_ -in 'help', '-h', '--help' } { Show-Help }
    default { Show-Help; exit 1 }
}
