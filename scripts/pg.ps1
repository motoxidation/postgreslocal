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

$Port = Get-Cfg 'PG_PORT' '5432'
$SuperUser = Get-Cfg 'PG_SUPERUSER' 'postgres'
$Password = Get-Cfg 'PG_PASSWORD' 'postgres'
$AppDb = Get-Cfg 'APP_DB' 'app'
$PanelPort = Get-Cfg 'PANEL_PORT' '8432'

$Versions = Get-Content "$Root\config\versions.json" -Raw | ConvertFrom-Json
$LogDir = "$Root\logs"
$PyHome = "$Root\runtime\python\$($Versions.python.version)"
$Python = "$PyHome\python.exe"
$MigrationsDir = "$Root\db\migrations"
$SchemaFile = "$Root\db\schema.sql"
# pgAdmin is its own download, the same for every PostgreSQL version
$PgAdminVersion = $Versions.pgadmin.version
$PgAdminHome = "$Root\runtime\pgadmin\$PgAdminVersion"
# pgAdmin upgrades its settings db in place and can't go back, so each pgAdmin version keeps its own
$PgAdminData = "$Root\pgadmin-data\$PgAdminVersion"
$PgAdminPort = Get-Cfg 'PGADMIN_PORT' '8433'

# listed postgres versions, newest first
function Get-PgVersions { @($Versions.postgres.PSObject.Properties.Name | Sort-Object { [version]$_ } -Descending) }

# "18" picks the newest 18.x listed; "18.4" must be listed exactly
function Resolve-PgVersion([string]$Want) {
    $all = Get-PgVersions
    if ($all -contains $Want) { return $Want }
    $hit = $all | Where-Object { $_.Split('.')[0] -eq $Want } | Select-Object -First 1
    if ($hit) { return $hit }
    throw "PostgreSQL $Want is not listed in config\versions.json (listed: $($all -join ', '))"
}

function Set-PgVersion([string]$Ver) {
    $script:PgVersion = Resolve-PgVersion $Ver
    $script:PgMajor = $PgVersion.Split('.')[0]
    $script:PgInfo = $Versions.postgres.$PgVersion
    $script:PgHome = "$Root\runtime\postgres\$PgVersion"
    $script:PgBin = "$PgHome\bin"
    $script:DataDir = "$Root\data\$PgMajor"
    $script:LogFile = "$LogDir\postgres-$PgMajor.log"
    $env:PATH = "$PgBin;$env:PATH"
}

Set-PgVersion (Get-Cfg 'PG_VERSION' '14.12')

$env:PGHOST = '127.0.0.1'
$env:PGPORT = $Port
$env:PGUSER = $SuperUser
$env:PGPASSWORD = $Password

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
    if (Test-Path "$PgAdminHome\web\config_local.py") { return }
    Install-Python
    $whl = Get-Artifact $Versions.pgadmin
    # short temp name: pgAdmin's deepest files leave little room under the 260-character path limit
    $tmp = "$Root\runtime\pgadmin\new"
    if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
    $z = [IO.Compression.ZipFile]::OpenRead($whl)
    try {
        # test files nest deepest of all and aren't needed to run it, so they're skipped
        $longest = ($z.Entries | Where-Object { $_.FullName -like 'pgadmin4/*' -and $_.FullName -notlike '*/tests/*' } |
            ForEach-Object { $_.FullName.Length - 'pgadmin4/'.Length } | Measure-Object -Maximum).Maximum
        $meta = $z.Entries | Where-Object { $_.FullName -like '*.dist-info/METADATA' } | Select-Object -First 1
        $reader = New-Object IO.StreamReader($meta.Open())
        $lines = $reader.ReadToEnd() -split "`r?`n"
        $reader.Dispose()
    }
    finally { $z.Dispose() }
    $need = "$tmp\web.partial\".Length + $longest
    if ($need -gt 259) {
        throw "This folder's path is too long for pgAdmin by $($need - 259) characters. Move postgreslocal somewhere shorter, like C:\dev\postgreslocal"
    }
    Write-Host "Extracting pgAdmin $PgAdminVersion"
    Expand-ZipPart $whl 'pgadmin4/' "$tmp\web" @('*') @('*/tests/*')
    $reqs = $lines | Where-Object { $_ -match '^Requires-Dist: ' -and $_ -notmatch 'extra ==' } | ForEach-Object { $_.Substring(15) }
    Set-Content "$tmp\requirements.txt" $reqs -Encoding ASCII
    $pip = Get-Artifact $Versions.pip
    # a few dependencies only ship as source; the embeddable Python can't build them in pip's isolated env,
    # so setuptools goes next to the Control Panel packages and the build uses it directly
    if (-not (Test-Path "$PyHome\Lib\site-packages\setuptools")) {
        Invoke-Exe $Python @($pip, 'install', '--quiet', '--disable-pip-version-check', '--no-warn-script-location',
            '--target', "$PyHome\Lib\site-packages", 'setuptools')
    }
    Write-Host 'Installing pgAdmin packages (takes a few minutes)'
    Invoke-Exe $Python @($pip, 'install', '--quiet', '--disable-pip-version-check', '--no-warn-script-location',
        '--no-build-isolation', '--prefer-binary', '--target', "$tmp\lib", '-r', "$tmp\requirements.txt")
    Copy-Item "$Root\config\pgadmin_local.py" "$tmp\web\config_local.py"
    if (Test-Path $PgAdminHome) { Remove-Item $PgAdminHome -Recurse -Force }
    Move-Item $tmp $PgAdminHome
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

function Get-Opt([string]$Name) {
    $i = [array]::IndexOf($Rest, $Name)
    if ($i -ge 0 -and $i + 1 -lt $Rest.Count) { $Rest[$i + 1] }
}
function Test-Flag([string]$Name) { $Rest -contains $Name }

function Get-MigrationFiles {
    $natural = { [regex]::Replace($_.Name, '\d+', { param($m) $m.Value.PadLeft(20, '0') }) }
    @(Get-ChildItem $MigrationsDir -Filter '*.sql' -ErrorAction SilentlyContinue | Sort-Object $natural)
}

function Invoke-Psql([string]$Conn, [string[]]$ArgList, [switch]$Capture, [switch]$AllowFail) {
    Invoke-Exe "$PgBin\psql.exe" (@('-X', '-q', '-v', 'ON_ERROR_STOP=1', '-d', $Conn) + $ArgList) -Capture:$Capture -AllowFail:$AllowFail
}

function Get-Sha([string]$Path) { (Get-FileHash $Path -Algorithm SHA256).Hash.ToLower() }

function Get-Applied([string]$Conn) {
    $h = @{}
    $exists = (Invoke-Psql $Conn @('-Atc', "select to_regclass('sql_migrations') is not null") -Capture) -join ''
    if ($exists -ne 't') { return $h }
    foreach ($line in (Invoke-Psql $Conn @('-Atc', 'select filename, checksum from sql_migrations') -Capture)) {
        if ($line) { $p = $line.Split('|'); $h[$p[0]] = $p[1] }
    }
    $h
}

function Invoke-MigrateUp([string]$Conn, [switch]$Quiet) {
    $files = Get-MigrationFiles
    Invoke-Psql $Conn @('-c', 'create table if not exists sql_migrations (filename text primary key, checksum text not null, applied_at timestamptz not null default now())') -Capture | Out-Null
    $applied = Get-Applied $Conn
    $pending = @($files | Where-Object { -not $applied.ContainsKey($_.Name) })
    $env:PGCLIENTENCODING = 'UTF8'
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "pgl-migration-$PID.sql"
    Push-Location $MigrationsDir
    try {
        foreach ($f in $pending) {
            if (-not $Quiet) { Write-Host "applying $($f.Name)" }
            $file = $f.FullName
            $bytes = [IO.File]::ReadAllBytes($file)
            if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
                [IO.File]::WriteAllBytes($tmp, $bytes[3..($bytes.Length - 1)])
                $file = $tmp
            }
            $text = [Text.Encoding]::UTF8.GetString($bytes)
            $record = "insert into sql_migrations (filename, checksum) values ('$($f.Name -replace "'", "''")', '$(Get-Sha $f.FullName)')"
            $psqlArgs = @('-f', $file, '-c', $record)
            if ($text -notmatch '(?i)\bconcurrently\b|\bcreate\s+database\b|\bvacuum\b') { $psqlArgs = @('--single-transaction') + $psqlArgs }
            try { Invoke-Psql $Conn $psqlArgs -Capture | Out-Null }
            catch { throw "$($f.Name) failed (output above). Fix it and run pg migrate up again; earlier files stay applied." }
        }
    }
    finally {
        Pop-Location
        Remove-Item $tmp -ErrorAction SilentlyContinue
    }
    if ($Quiet) { return }
    if ($pending.Count) { Write-Host "Applied $($pending.Count) file(s)" } else { Write-Host 'Up to date' }
}

function Show-MigrateStatus([string]$Conn) {
    $files = Get-MigrationFiles
    $applied = Get-Applied $Conn
    $done = 0
    foreach ($f in $files) {
        if ($applied.ContainsKey($f.Name)) {
            $done++
            $note = if ($applied[$f.Name] -ne (Get-Sha $f.FullName)) { '  (changed since it was applied)' } else { '' }
            Write-Host "[X] $($f.Name)$note"
        }
        else { Write-Host "[ ] $($f.Name)" }
    }
    foreach ($name in $applied.Keys) {
        if (-not ($files | Where-Object { $_.Name -eq $name })) { Write-Host "[?] $name  (applied, file missing)" }
    }
    Write-Host ''
    Write-Host "Applied: $done"
    Write-Host "Pending: $($files.Count - $done)"
}

function Save-Schema([string]$Db, [string]$Path) {
    Invoke-Exe "$PgBin\pg_dump.exe" @('--schema-only', '--no-owner', '--no-privileges', '--encoding=UTF8', '-d', $Db, '-f', $Path) -Capture | Out-Null
    # newer pg_dump writes a random \restrict key on every run, and the version lines change with each switch;
    # drop both so the file only changes when the schema does
    $lines = [IO.File]::ReadAllLines($Path) | Where-Object { $_ -notmatch '^\\(un)?restrict |^-- Dumped (from database|by pg_dump) version' }
    [IO.File]::WriteAllLines($Path, [string[]]$lines)
}

function Invoke-Verify {
    Assert-Running
    $files = Get-MigrationFiles
    if ($files.Count -eq 0) { Write-Host 'No migrations to verify'; return $true }
    $vdb = "${AppDb}_verify"
    $tmpSchema = Join-Path ([IO.Path]::GetTempPath()) "schema-verify-$PID.sql"
    $ok = $true
    try {
        Invoke-Exe "$PgBin\dropdb.exe" @('--if-exists', '--force', $vdb) -Capture | Out-Null
        Invoke-Exe "$PgBin\createdb.exe" @($vdb) -Capture | Out-Null
        Write-Host "1/2 apply all $($files.Count) file(s) to a fresh database"
        Invoke-MigrateUp $vdb -Quiet | Out-Null
        Write-Host '2/2 compare schema with db\schema.sql'
        Save-Schema $vdb $tmpSchema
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
                Write-Host '  If you edited the local db by hand, add a migration for it. If files are not applied locally, run: pg migrate up'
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
        $file = "$(Get-Date -Format 'yyyyMMddHHmmss')_$($Rest[1]).sql"
        Set-Content "$MigrationsDir\$file" "-- $($Rest[1])" -Encoding ASCII
        Write-Host "Created db\migrations\$file"
        return
    }
    if ($sub -in 'down', 'rollback') {
        throw "Plain SQL files can't be rolled back automatically. Restore a backup (pg restore) or add a new file that undoes the change."
    }
    if ($sub -eq 'verify') { if (-not (Invoke-Verify)) { exit 1 }; return }
    if ($target) {
        $conn = Get-PreprodUrl
        'PGHOST', 'PGPORT', 'PGUSER', 'PGPASSWORD' | ForEach-Object { Remove-Item "Env:\$_" -ErrorAction SilentlyContinue }
        switch ($sub) {
            'status' { Show-MigrateStatus $conn }
            'up' {
                $answer = Read-Host "Type 'preprod' to apply pending files to preprod"
                if ($answer -ne 'preprod') { throw 'Cancelled' }
                Invoke-MigrateUp $conn
            }
            default { throw "Use status or up with --target preprod" }
        }
        return
    }
    Assert-Running
    switch ($sub) {
        'up' { Invoke-MigrateUp $AppDb; Save-Schema $AppDb $SchemaFile }
        'status' { Show-MigrateStatus $AppDb }
        'dump' { Save-Schema $AppDb $SchemaFile; Write-Host 'Wrote db\schema.sql' }
        default { throw "Unknown migrate command '$sub'. Use: new, up, status, verify, dump" }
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
    Copy-Item "$Root\tools\apply.sh" "$out\apply.sh"
    $apply = @(
        "# $name",
        '',
        "$($files.Count) migration file(s), tested on PostgreSQL $PgVersion.",
        '',
        '## Apply',
        '',
        'Needs psql. Each file in db/migrations runs once, in natural filename order, and is recorded in `sql_migrations`.',
        '',
        '```',
        'DATABASE_URL="postgres://user:pass@host:5432/db" ./apply.sh',
        '```',
        '',
        'Or from postgreslocal with `.env.preprod` set: `pg migrate up --target preprod`.',
        ''
    )
    if (Test-Path "$out\db\roles.sql") {
        $apply += @('## Access', '', 'Run after migrations as a superuser or CREATEROLE user, then set passwords per environment:', '',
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
                Name = "local :$Port"; Group = 'postgreslocal'; Host = '127.0.0.1'; Port = [int]$Port
                MaintenanceDB = 'postgres'; Username = $SuperUser
                ConnectionParameters = @{ sslmode = 'disable'; passfile = $pass }
            }
        }
    }
    $json = "$PgAdminData\servers.json"
    $servers | ConvertTo-Json -Depth 5 | Set-Content $json -Encoding ASCII
    $json
}

function Get-PgAdminProcess {
    $c = Get-NetTCPConnection -LocalPort $PgAdminPort -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue }
}

function Start-PgAdmin([switch]$NoBrowser) {
    if ($Rest -contains 'stop') { Stop-PgAdmin; return }
    Install-PgAdmin
    Copy-Item "$Root\config\pgadmin_local.py" "$PgAdminHome\web\config_local.py" -Force
    New-Dir $PgAdminData
    'PGHOST', 'PGPORT', 'PGUSER', 'PGPASSWORD' | ForEach-Object { Remove-Item "Env:\$_" -ErrorAction SilentlyContinue }
    $json = Write-PgAdminServers
    $env:PGPASSFILE = "$PgAdminData\pgpass"
    $env:PGL_PGADMIN_DATA = $PgAdminData
    $env:PGL_PG_BIN = $PgBin
    $env:PGADMIN_SERVER_MODE = 'OFF'
    $env:PGADMIN_INT_PORT = $PgAdminPort
    $launch = @("$Root\scripts\pgadmin.py", $PgAdminHome)
    $marker = "$PgAdminData\.servers-$Port"
    if (-not (Test-Path $marker)) {
        if (-not (Test-Path "$PgAdminData\pgadmin4.db")) { Invoke-Exe $Python ($launch + @('setup.py', 'setup-db')) -Capture | Out-Null }
        Invoke-Exe $Python ($launch + @('setup.py', 'load-servers', $json)) -Capture | Out-Null
        Set-Content $marker '' -NoNewline
    }
    $url = "http://127.0.0.1:$PgAdminPort/"
    $p = Get-PgAdminProcess
    if ($p -and $p.Path -ne (Get-Item $Python).FullName) { throw "Port $PgAdminPort is already in use by '$($p.ProcessName)'. Change PGADMIN_PORT in .env" }
    if (-not $p) {
        # ShellExecute and a hidden window: it keeps running after this script ends
        Start-Process -FilePath $Python -ArgumentList ($launch + 'pgAdmin4.py' | ForEach-Object { "`"$_`"" }) -WindowStyle Hidden
        Write-Host 'Starting pgAdmin'
        $up = $false
        foreach ($i in 1..120) {
            try { $up = (Invoke-WebRequest "${url}misc/ping" -UseBasicParsing -TimeoutSec 2).StatusCode -eq 200 } catch {}
            if ($up) { break }
            Start-Sleep -Milliseconds 500
        }
        if (-not $up) { throw "pgAdmin didn't start, see pgadmin-data\$PgAdminVersion\pgadmin4.log" }
    }
    if ($NoBrowser -or (Test-Flag '--no-browser')) { Write-Host "pgAdmin on $url"; return }
    # an Edge app window looks like the old desktop app; any browser works
    $edge = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") |
        Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($edge) { Start-Process $edge "--app=$url" } else { Start-Process $url }
    Write-Host "pgAdmin on $url (stop it with: pg pgadmin stop)"
}

function Stop-PgAdmin {
    $p = Get-PgAdminProcess
    if (-not $p -or $p.Path -ne (Get-Item $Python).FullName) { Write-Host 'pgAdmin is not running'; return }
    Stop-Process -Id $p.Id -Force
    Write-Host 'pgAdmin stopped'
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
    Install-Python
    if (-not (Test-Flag '--lite')) { Install-PgAdmin }
    Initialize-Cluster
    Write-Host 'Setup done. Next: pg start'
}

function Show-Versions {
    foreach ($v in Get-PgVersions) {
        $mark = if ($v -eq $PgVersion) { '*' } else { ' ' }
        $installed = if (Test-Path "$Root\runtime\postgres\$v\bin\postgres.exe") { 'installed' } else { 'not installed' }
        $cluster = if (Test-Path "$Root\data\$($v.Split('.')[0])\PG_VERSION") { "data\$($v.Split('.')[0])" } else { 'no cluster' }
        Write-Host ("{0} {1,-7} {2,-14} {3}" -f $mark, $v, $installed, $cluster)
    }
    Write-Host ''
    Write-Host '* = selected. Switch with: pg use <version>'
}

function Set-EnvValue([string]$Key, [string]$Value) {
    $path = "$Root\.env"
    $lines = @(Get-Content $path)
    $found = $false
    $lines = @($lines | ForEach-Object {
            if ($_ -match "^\s*$Key\s*=") { $found = $true; "$Key=$Value" } else { $_ }
        })
    if (-not $found) { $lines += "$Key=$Value" }
    Set-Content $path $lines -Encoding ASCII
}

function Use-Version {
    if ($Rest.Count -lt 1) { Show-Versions; throw 'Usage: pg use <version>, for example: pg use 18' }
    $target = Resolve-PgVersion $Rest[0]
    if ($target -eq $PgVersion) { Write-Host "Already on PostgreSQL $PgVersion"; return }
    $wasRunning = (Test-Path "$PgBin\pg_ctl.exe") -and (Test-Running)
    if ($wasRunning) { Write-Host "Stopping PostgreSQL $PgVersion"; Stop-Server }
    Set-PgVersion $target
    Set-EnvValue 'PG_VERSION' $PgVersion
    Write-Host "Selected PostgreSQL $PgVersion (data\$PgMajor)"
    $isNew = -not (Test-Path "$PgBin\postgres.exe")
    Install-Postgres
    Initialize-Cluster
    if ($wasRunning) { Start-Server }
    # pgAdmin learns which PostgreSQL tools exist when it starts
    $pga = Get-PgAdminProcess
    if ($isNew -and $pga -and $pga.Path -eq (Get-Item $Python).FullName) {
        Write-Host 'Restarting pgAdmin so it can use the new version''s tools'
        Stop-PgAdmin
        Start-PgAdmin -NoBrowser
    }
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
  versions                list the PostgreSQL versions you can use
  use <version>           switch version (pg use 18), installs it if needed
  psql [db]               open psql
  ui [--no-browser]       Control Panel
  pgadmin [--no-browser]  start pgAdmin and open it
  pgadmin stop            stop pgAdmin
  migrate up              run pending db\migrations\*.sql files, each once, in filename order
  migrate status          list applied / pending files
  migrate new <name>      new empty .sql file
  migrate verify          apply everything to a fresh db and check drift
  migrate status | up --target preprod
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
    'versions' { Show-Versions }
    'use' { Use-Version }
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
