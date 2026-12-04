# Run-AimRelabel66V.ps1  (2026-12-04)
#
# One-off: reprint the 66V shipping labels (same serial, corrected part barcode)
# through Lots.ShippingLabel_Reprint. See sql/scratch/2026-12-04_aim_relabel_66v.sql.
# The gateway's print sweep sends each new label row to its terminal's printer
# within ~5 minutes of the commit.
#
#   ONE label for the shipping-tablet test (rehearse, then commit):
#     .\sql\scratch\Run-AimRelabel66V.ps1 -Username Ignition -AdAccount <your AD login> -ContainerId 1206
#     .\sql\scratch\Run-AimRelabel66V.ps1 -Username Ignition -AdAccount <your AD login> -ContainerId 1206 -Commit
#
#   The batch, boxes completed 11/30 onward (rehearse, then commit):
#     .\sql\scratch\Run-AimRelabel66V.ps1 -Username Ignition -AdAccount <your AD login>
#     .\sql\scratch\Run-AimRelabel66V.ps1 -Username Ignition -AdAccount <your AD login> -Commit
#
# Options: -SinceEt 2026-11-01 (older boxes); -TerminalLocationId <id> (print at a
# different station than the one that printed each box); -AllowUnposted (also
# relabel boxes AIM has not accepted yet -- they will still scan "not on file").
# -Commit arms a TEMP copy of the SQL; the file in the repo stays @Commit = 0.

param(
    [string]$ServerInstance     = "172.17.10.148",
    [string]$DatabaseName       = "MPP_MES_Prod",
    [string]$Username           = "",
    [Parameter(Mandatory = $true)] [string]$AdAccount,
    [long]  $ContainerId        = 0,
    [string]$SinceEt            = "2026-11-30",
    [long]  $TerminalLocationId = 0,
    [string]$PartNumber         = "19321-66V -A100",
    [switch]$AllowUnposted,
    [switch]$Commit
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($AdAccount -notmatch '^[A-Za-z0-9._\\@-]{1,100}$') { throw "-AdAccount has unexpected characters." }
if ($PartNumber -notmatch '^[A-Za-z0-9 \-]{1,50}$') { throw "-PartNumber may contain only letters, digits, space and '-'." }
if ($SinceEt -notmatch '^\d{4}-\d{2}-\d{2}$') { throw "-SinceEt must be yyyy-mm-dd." }

$here    = Split-Path -Parent $MyInvocation.MyCommand.Path
$sqlFile = Join-Path $here "2026-12-04_aim_relabel_66v.sql"
$sql     = Get-Content -Raw -Path $sqlFile

function Set-Line([string]$text, [string]$pattern, [string]$value) {
    if (([regex]::Matches($text, $pattern)).Count -ne 1) { throw "Setting line not found: $pattern" }
    return [regex]::Replace($text, $pattern, $value)
}
$sql = Set-Line $sql "(?m)^DECLARE @AdAccount\s+NVARCHAR\(100\) = N'[^']*';"  "DECLARE @AdAccount          NVARCHAR(100) = N'$AdAccount';"
$sql = Set-Line $sql "(?m)^DECLARE @PartNumber\s+NVARCHAR\(50\)\s+= N'[^']*';" "DECLARE @PartNumber         NVARCHAR(50)  = N'$PartNumber';"
$sql = Set-Line $sql "(?m)^DECLARE @SinceEt\s+DATE\s+= '[^']*';"             "DECLARE @SinceEt            DATE          = '$SinceEt';"
if ($ContainerId -gt 0) {
    $sql = Set-Line $sql "(?m)^DECLARE @ContainerId\s+BIGINT\s+= NULL;" "DECLARE @ContainerId        BIGINT        = $ContainerId;"
}
if ($TerminalLocationId -gt 0) {
    $sql = Set-Line $sql "(?m)^DECLARE @TerminalLocationId\s+BIGINT\s+= NULL;" "DECLARE @TerminalLocationId BIGINT        = $TerminalLocationId;"
}
if ($AllowUnposted) {
    $sql = Set-Line $sql "(?m)^DECLARE @RequirePosted\s+BIT\s+= 1;" "DECLARE @RequirePosted      BIT           = 0;"
}
if ($Commit) {
    $sql = Set-Line $sql "(?m)^DECLARE @Commit\s+BIT\s+= 0;" "DECLARE @Commit             BIT           = 1;"
}

$tmp = Join-Path $env:TEMP ("aim_relabel_{0}.sql" -f [guid]::NewGuid().ToString("N"))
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

    $scope = if ($ContainerId -gt 0) { "container $ContainerId only" } else { "$PartNumber boxes completed since $SinceEt" }
    if ($Commit) {
        Write-Host "COMMIT run: reprint labels for $scope on $DatabaseName @ $ServerInstance as $AdAccount" -ForegroundColor Yellow
        $ok = Read-Host "Type COMMIT to proceed"
        if ($ok -ne "COMMIT") { Write-Host "Aborted, nothing run."; return }
    } else {
        Write-Host "REHEARSAL (rolls back): reprint labels for $scope on $DatabaseName @ $ServerInstance as $AdAccount" -ForegroundColor Cyan
    }

    $stamp  = Get-Date -Format "yyyyMMdd_HHmmss"
    $mode   = if ($Commit) { "commit" } else { "rehearsal" }
    $report = Join-Path $here ("2026-12-04_aim_relabel_66v_{0}_{1}.txt" -f $mode, $stamp)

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
