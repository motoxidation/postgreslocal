$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
trap { Write-Host "error: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }

$Root = Split-Path -Parent $PSScriptRoot
$Lite = $args -contains '--lite'
Add-Type -AssemblyName System.IO.Compression.FileSystem

$pgVersion = '14.12'
if (Test-Path "$Root\.env") {
    $line = Get-Content "$Root\.env" | Where-Object { $_ -match '^\s*PG_VERSION\s*=' } | Select-Object -First 1
    if ($line) { $pgVersion = ($line -split '=', 2)[1].Trim() }
}
$v = Get-Content "$Root\config\versions.json" -Raw | ConvertFrom-Json
# same rules as pg.ps1: "18" means the newest 18.x, and versions without pgAdmin borrow the newest one that has it
$all = @($v.postgres.PSObject.Properties.Name | Sort-Object { [version]$_ } -Descending)
if ($all -notcontains $pgVersion) {
    $hit = $all | Where-Object { $_.Split('.')[0] -eq $pgVersion } | Select-Object -First 1
    if (-not $hit) { throw "PostgreSQL $pgVersion is not listed in config\versions.json" }
    $pgVersion = $hit
}
$pgadmin = $v.postgres.$pgVersion.pgadmin
if (-not $pgadmin) { $pgadmin = ($all | ForEach-Object { $v.postgres.$_.pgadmin } | Where-Object { $_ } | Select-Object -First 1) }

$parts = @("runtime\postgres\$pgVersion", "runtime\python\$($v.python.version)")
if (-not $Lite) { $parts += "runtime\pgadmin\$pgadmin" }
foreach ($p in $parts) { if (-not (Test-Path "$Root\$p")) { throw "$p is missing. Run: pg setup$(if ($Lite) { ' --lite' })" } }

$name = "postgreslocal-$pgVersion-win-x64$(if ($Lite) { '-lite' })"
$stage = "$Root\dist\$name"
$zip = "$stage.zip"
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
if (Test-Path $zip) { Remove-Item $zip -Force }

function Copy-Tree([string]$Src, [string]$Dst) {
    robocopy $Src $Dst /E /NFL /NDL /NJH /NJS /NP /XD __pycache__ | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed for $Src" }
}

foreach ($d in 'scripts', 'panel', 'config', 'db', 'tools', 'licenses') { Copy-Tree "$Root\$d" "$stage\$d" }
foreach ($f in 'pg.cmd', 'README.md', 'PLAN.md', 'LICENSE', 'THIRD_PARTY_NOTICES.md', '.env.example', '.env.preprod.example', '.gitignore') {
    if (Test-Path "$Root\$f") { Copy-Item "$Root\$f" "$stage\$f" }
}
foreach ($p in $parts) { Copy-Tree "$Root\$p" "$stage\$p" }

Write-Host "Compressing $name.zip"
$z = [IO.Compression.ZipFile]::Open($zip, 'Create')
try {
    Get-ChildItem $stage -Recurse -File | ForEach-Object {
        $rel = "$name/" + ($_.FullName.Substring($stage.Length + 1) -replace '\\', '/')
        [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($z, $_.FullName, $rel, 'Optimal')
    }
}
finally { $z.Dispose() }
Remove-Item $stage -Recurse -Force
$mb = [math]::Round((Get-Item $zip).Length / 1MB)
Write-Host "Bundle: dist\$name.zip ($mb MB)"
exit 0
