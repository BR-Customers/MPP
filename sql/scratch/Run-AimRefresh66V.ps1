# Run-AimRefresh66V.ps1  (2026-12-04)
#
# One-off: refresh the stored AIM customer part on the 66V boxes AIM refused, through
# Lots.AimShipperIdPool_RefreshCustomerPart. See sql/scratch/2026-12-04_aim_refresh_66v.sql
# for the why. Needs that proc on the target (the 2026-12-04 AIM fix release).
#
#   1. Rehearse ONE box (runs the proc inside a transaction, then ROLLS BACK):
#        .\sql\scratch\Run-AimRefresh66V.ps1 -Username Ignition -AdAccount <your AD login> -ContainerId 1206
#   2. Commit that one box, then watch it post (Run-AimStoredSerials.ps1 -Serial <8 digits>):
#        .\sql\scratch\Run-AimRefresh66V.ps1 -Username Ignition -AdAccount <your AD login> -ContainerId 1206 -Commit
#   3. Rehearse, then commit, the rest (no -ContainerId):
#        .\sql\scratch\Run-AimRefresh66V.ps1 -Username Ignition -AdAccount <your AD login>
#        .\sql\scratch\Run-AimRefresh66V.ps1 -Username Ignition -AdAccount <your AD login> -Commit
#
# -Commit arms a TEMP copy of the SQL; the file in the repo stays @Commit = 0.
# A commit run refuses to commit unless EVERY row refreshed (else it rolls back).

param(
    [string]$ServerInstance = "172.17.10.148",
    [string]$DatabaseName   = "MPP_MES_Prod",
    [string]$Username       = "",
    [Parameter(Mandatory = $true)] [string]$AdAccount,
    [long]  $ContainerId    = 0,
    [string]$PartNumber     = "19321-66V -A100",
    [switch]$Commit
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($AdAccount -notmatch '^[A-Za-z0-9._\\@-]{1,100}$') { throw "-AdAccount has unexpected characters." }
if ($PartNumber -notmatch '^[A-Za-z0-9 \-]{1,50}$') { throw "-PartNumber may contain only letters, digits, space and '-'." }

$here    = Split-Path -Parent $MyInvocation.MyCommand.Path
$sqlFile = Join-Path $here "2026-12-04_aim_refresh_66v.sql"
$sql     = Get-Content -Raw -Path $sqlFile

function Set-Line([string]$text, [string]$pattern, [string]$value) {
    if (([regex]::Matches($text, $pattern)).Count -ne 1) { throw "Setting line not found: $pattern" }
    return [regex]::Replace($text, $pattern, $value)
}
$sql = Set-Line $sql "(?m)^DECLARE @AdAccount\s+NVARCHAR\(100\) = N'[^']*';"  "DECLARE @AdAccount    NVARCHAR(100) = N'$AdAccount';"
$sql = Set-Line $sql "(?m)^DECLARE @PartNumber\s+NVARCHAR\(50\)\s+= N'[^']*';" "DECLARE @PartNumber   NVARCHAR(50)  = N'$PartNumber';"
if ($ContainerId -gt 0) {
    $sql = Set-Line $sql "(?m)^DECLARE @ContainerId\s+BIGINT\s+= NULL;" "DECLARE @ContainerId  BIGINT        = $ContainerId;"
}
if ($Commit) {
    $sql = Set-Line $sql "(?m)^DECLARE @Commit\s+BIT\s+= 0;" "DECLARE @Commit       BIT           = 1;"
}

$tmp = Join-Path $env:TEMP ("aim_refresh_{0}.sql" -f [guid]::NewGuid().ToString("N"))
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
    } else { $auth = @("-E") }

    $scope = if ($ContainerId -gt 0) { "container $ContainerId only" } else { "every refused box of $PartNumber" }
    if ($Commit) {
        Write-Host "COMMIT run: $scope on $DatabaseName @ $ServerInstance as $AdAccount" -ForegroundColor Yellow
        $ok = Read-Host "Type COMMIT to proceed"
        if ($ok -ne "COMMIT") { Write-Host "Aborted, nothing run."; return }
    } else {
        Write-Host "REHEARSAL (rolls back): $scope on $DatabaseName @ $ServerInstance as $AdAccount" -ForegroundColor Cyan
    }

    $stamp  = Get-Date -Format "yyyyMMdd_HHmmss"
    $mode   = if ($Commit) { "commit" } else { "rehearsal" }
    $report = Join-Path $here ("2026-12-04_aim_refresh_66v_{0}_{1}.txt" -f $mode, $stamp)

    # -I = QUOTED_IDENTIFIER ON (as Deploy-ProdRelease does): writes to a table with a
    # filtered index fail with Msg 1934 without it. Output is shown as it arrives.
    $ErrorActionPreference = "Continue"
    & sqlcmd -S $ServerInstance @auth -d $DatabaseName -i $tmp -b -I -C -W -s "|" -t 300 2>&1 |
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
