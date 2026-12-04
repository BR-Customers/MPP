# Run-AimStoredSerials.ps1  (2026-12-04)
#
# READ-ONLY. Runs sql/scratch/2026-12-04_aim_stored_serials.sql against prod
# and saves the output beside it: each completed box's stored AIM serial, the
# AIM part number stored on it vs today's part number, whether AIM accepted it,
# and what AIM answered. For "Serial Number not on file" at the shipping tablet.
#
#   .\sql\scratch\Run-AimStoredSerials.ps1 -Username Ignition -PartLike '%6MA%'
#   .\sql\scratch\Run-AimStoredSerials.ps1 -Username Ignition -Serial 113906404
#   .\sql\scratch\Run-AimStoredSerials.ps1 -Username Ignition -Days 30
#   .\sql\scratch\Run-AimStoredSerials.ps1            # Windows auth instead
#
# Password: taken from $env:SQLCMDPASSWORD if set, otherwise a masked prompt.
# It is passed to sqlcmd through that environment variable (never on the
# command line) and the variable is restored afterwards.

param(
    [string]$ServerInstance = "172.17.10.148",
    [string]$DatabaseName   = "MPP_MES_Prod",
    [string]$Username       = "",
    [int]   $Days           = 14,
    [string]$PartLike       = "%",
    [string]$Serial         = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($Days -lt 1) { throw "-Days must be 1 or more." }
# The two text settings go into the query as N'...' literals: allow only the
# characters a part number or serial can contain, so nothing can break out.
if ($PartLike -notmatch '^[A-Za-z0-9 %_\-]{1,60}$') { throw "-PartLike may contain only letters, digits, space, - % _ (got '$PartLike')." }
if ($Serial -ne "" -and $Serial -notmatch '^\d{8,9}$') { throw "-Serial must be 8 or 9 digits (got '$Serial')." }

$here    = Split-Path -Parent $MyInvocation.MyCommand.Path
$sqlFile = Join-Path $here "2026-12-04_aim_stored_serials.sql"
$sql     = Get-Content -Raw -Path $sqlFile

# Read-only guard: strip comments and the query's own temp-table housekeeping,
# then refuse any write/EXEC keyword, or a SELECT ... INTO a non-temp table.
$code = ($sql -replace '(?m)--.*$', '') -replace '(?i)DROP\s+TABLE\s+#\w+', ''
if ($code -match '(?i)\b(INSERT|UPDATE|DELETE|MERGE|TRUNCATE|DROP|ALTER|CREATE|EXEC|EXECUTE|GRANT|REVOKE)\b') {
    throw "Refusing to run: '$($Matches[1])' found in $sqlFile -- this runner is read-only."
}
if ($code -match '(?i)\bINTO\s+(?!#)') {
    throw "Refusing to run: SELECT ... INTO a non-temp table found in $sqlFile -- this runner is read-only."
}

# Point the query at the requested settings (each DECLARE must be found once).
$serialLit = if ($Serial -eq "") { "NULL" } else { "N'$Serial'" }
$subs = @(
    @{ Pattern = '(?m)^DECLARE @Days\s+INT\s*=\s*\d+;';                 Value = "DECLARE @Days     INT           = $Days;" },
    @{ Pattern = "(?m)^DECLARE @PartLike\s+NVARCHAR\(60\)\s*=\s*N'[^']*';"; Value = "DECLARE @PartLike NVARCHAR(60)  = N'$PartLike';" },
    @{ Pattern = '(?m)^DECLARE @Serial\s+NVARCHAR\(50\)\s*=\s*NULL;';      Value = "DECLARE @Serial   NVARCHAR(50)  = $serialLit;" }
)
foreach ($s in $subs) {
    if (([regex]::Matches($sql, $s.Pattern)).Count -ne 1) { throw "Setting line not found in $sqlFile : $($s.Pattern)" }
    $sql = [regex]::Replace($sql, $s.Pattern, $s.Value)
}

$tmp = Join-Path $env:TEMP ("aim_serials_{0}.sql" -f [guid]::NewGuid().ToString("N"))
Set-Content -Path $tmp -Value $sql -Encoding UTF8

$savedPw = $env:SQLCMDPASSWORD
try {
    if ($Username -ne "") {
        if (-not $env:SQLCMDPASSWORD) {
            $sec  = Read-Host "SQL password for '$Username' on $ServerInstance" -AsSecureString
            $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
            try { $env:SQLCMDPASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) }
            finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        }
        $auth = @("-U", $Username)
    } else {
        $auth = @("-E")
    }

    $stamp  = Get-Date -Format "yyyyMMdd_HHmmss"
    $report = Join-Path $here ("2026-12-04_aim_stored_serials_{0}.txt" -f $stamp)

    $what = "last $Days days, part like '$PartLike'"
    if ($Serial -ne "") { $what += ", serial $Serial" }
    Write-Host "AIM stored serials on $DatabaseName @ $ServerInstance ($what, read-only)" -ForegroundColor Cyan
    # -C trust server cert (as Deploy-ProdRelease does); -I QUOTED_IDENTIFIER on;
    # -W trims padding (the query caps its long text columns itself); -K ReadOnly
    # declares read intent. PowerShell 5.1 turns native stderr into errors under
    # "Stop", so relax it for this one call and judge by the exit code.
    # Lines are shown AS THEY ARRIVE (the query's "-- [N s]" markers say which
    # step it is on) and written to the report at the same time. -t 180 stops
    # the query after 3 minutes rather than leaving it running.
    $ErrorActionPreference = "Continue"
    & sqlcmd -S $ServerInstance @auth -d $DatabaseName -i $tmp -b -C -I -W -s "|" -K ReadOnly -t 180 2>&1 |
        ForEach-Object { "$_" } |
        Tee-Object -FilePath $report |
        ForEach-Object { Write-Host $_ }
    $rc  = $LASTEXITCODE
    $ErrorActionPreference = "Stop"
    Write-Host ""
    if ($rc -ne 0) { Write-Host "sqlcmd exited $rc -- see output above." -ForegroundColor Red }
    Write-Host "Saved: $report" -ForegroundColor Green
}
finally {
    $env:SQLCMDPASSWORD = $savedPw
    Remove-Item -Path $tmp -ErrorAction SilentlyContinue
}
