# Prod release runbook -- AIM: refresh the refused 66V serials, relabel, and cut off endless retries

**Release branch:** `release/2026-12-04-aim-refresh-retry` (worktree `.claude/worktrees/release-1204`), cut from
`release/2026-11-20-sp-review-scale-packout-cal` (`b495269e`, what prod runs) + PR #40 + PR #41.
**Prod is expected at:** 131 migrations, highest `0136_named_pack_outs` (the 2026-11-20 release, executed).
**Rehearsed against:** `MPP_MES_ProdSim1204` (built from `b495269e`: 131 migrations, highest `0136`,
`Lots.AimShipperIdPool_RefreshCustomerPart` absent). A real Execute ran on `MPP_MES_ProdSim1204X`.
**SQL suite:** 5,971 base; 5,990 / 5,990 with #40; 5,979 / 5,979 with #41; 0 failures.

> **Nothing may be committed between the preview you read and the Execute.** The plan fingerprint hashes HEAD.
> Re-preview after any commit and use the new fingerprint.

---

## 1. What this ships, and why

**The incident.** Part `19321-66V -A100` was entered as `19321-66V-A100` (no space before the last dash).
`Container_Complete` stores the AIM customer part on each box's AIM serial row, so 44 boxes stored `1932166VA100`.
AIM wants `1932166V A100` and refused every post: 337,931 refusals in 14 days, none accepted. The serials were
never filed, so the shipping tablet says **"Serial Number not on file"**. Correcting the part number did not
reach those boxes: every retry re-sends the stored value. The retry timer kept re-sending all 44 every minute.

| Piece | What it does |
|---|---|
| **#40** `Lots.AimShipperIdPool_RefreshCustomerPart` v1.0 (NEW proc) | Re-derives one owed serial's customer part from today's part number and re-arms it. Audited. |
| **#41** `Lots.AimShipperIdPool_ListUnposted` v1.6 (CHANGED proc) + Core `AimPool`, `AimPost`, NQ `lots/AimShipperIdPool_ListUnposted` | The retry sweep only takes rows that are due: a serial **AIM refused is parked** (never retried automatically); other failures retry every minute for 10 tries, then hourly. The owed-to-AIM screen, tile and alarm still show every owed row. |
| `sql/scratch/Run-AimRefresh66V.ps1` + `2026-12-04_aim_refresh_66v.sql` | One-off: runs the refresh proc on the 66V boxes. Rehearsal by default. |
| `sql/scratch/Run-AimRelabel66V.ps1` + `2026-12-04_aim_relabel_66v.sql` | One-off: reprints their labels (same serial, corrected part barcode) through `ShippingLabel_Reprint`. Rehearsal by default. |
| `sql/scratch/Run-AimStoredSerials.ps1` + `2026-12-04_aim_stored_serials.sql` | Read-only check: per box, stored vs current part, post state, AIM's replies. |

## 2. What the database change is

No migrations. 2 repeatables (1 changed, 1 new), one transaction, sim lock window 0.1 s. No table, column or
index changes. The data changes happen afterwards, through the remediation scripts (section 6), one proc call
per row, each audited.

## 3. Risk

1. **Refuses what it used to allow?** Yes, deliberately: the retry timer no longer re-sends a serial AIM refused.
   It waits on the owed-to-AIM screen until someone fixes the cause and re-arms it (the refresh proc). Timeouts
   and connection errors still retry, every minute for the first 10 tries, then hourly.
2. **Shared code?** Yes. `ListUnposted` is the one query behind the retry timer, the owed-to-AIM screen, the
   tile and the age alarm. Only the timer passes the new parameter; the others get exactly the rows they got.
   Result set unchanged (same columns, same order).
3. **Old Ignition on new SQL?** Fine: the old named query does not pass the new parameter, so the default
   applies and the timer behaves as before until the Core import. **New Ignition on old SQL fails** (the
   timer would pass a parameter the old proc does not have), so **SQL first, then the import.**
4. **The fix itself is a guess until AIM accepts one.** The corrected part `1932166V A100` follows the rule that
   works for every other part (`1223A6MA J000`), but nothing has posted it yet. Section 6 does ONE box first.
   If AIM refuses it too, the box parks (no retry storm) and you stop there.

---

## 4. Deploy (SQL)

```powershell
cd C:\Users\JacquesPotgieter\Documents\Dev\MPP\.claude\worktrees\release-1204
git status -sb
```

Expect `## release/2026-12-04-aim-refresh-retry...origin/release/2026-12-04-aim-refresh-retry` and nothing
under `sql/migrations`.

```powershell
$env:SQLCMDPASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR((Read-Host 'Ignition SQL password' -AsSecureString)))
```

### Step 1 -- Preview (read-only)

```powershell
.\sql\scripts\Deploy-ProdRelease.ps1 -ServerInstance 172.17.10.148 -Username Ignition -DatabaseName MPP_MES_Prod
```

Expect (from the sim):

```
[3] Versioned migrations
  Database: 131 applied, highest 0136. ...
  No pending migrations.
[4] Repeatables -- target definitions vs this checkout
  624 identical, 1 changed, 1 new on the target.
    CHANGED  R__Lots_AimShipperIdPool_ListUnposted.sql
    NEW      R__Lots_AimShipperIdPool_RefreshCustomerPart.sql
[5] Pre-flight gates (read-only, against live data)
[8] Plan
  0 migration(s), 2 repeatable(s) in one transaction; then R__Descriptions_ExtendedProperties.sql after commit.
  Plan fingerprint: <12 hex>
Verdict
  Clear to deploy. 0 warning(s) to read above.
```

The sim printed `9e97b0bcbdf6` at `98f083c9`. The commit that wrote this sentence moved HEAD, so prod's
preview prints a different value -- that is expected, not an error. **Use the fingerprint YOUR preview printed.**

**If it differs:**
- *Not 131 applied / highest not `0136`* -- prod is not where this assumes (the 11-20 release not executed, or
  something newer). Stop and reconcile.
- *More than 1 changed / 1 new* -- prod has drifted from git (a hand-patched proc), or a release after 11-20
  is on prod. Read the report's `diffs` folder before continuing.
- *Any pending migration* -- wrong branch. Run from `release/2026-12-04-aim-refresh-retry`.

### Step 2 -- Rehearse (applies, verifies, rolls back)

```powershell
.\sql\scripts\Deploy-ProdRelease.ps1 -ServerInstance 172.17.10.148 -Username Ignition -DatabaseName MPP_MES_Prod -Mode Rehearse -ExpectedPlan <fingerprint>
```

Type `REHEARSE`. Expect:

```
    == transaction open
    == [1] R__Lots_AimShipperIdPool_ListUnposted.sql
    == [2] R__Lots_AimShipperIdPool_RefreshCustomerPart.sql
    == verifying inside the transaction
    == checks passed
    == ROLLED BACK (rehearsal / preview script) -- nothing was kept
  REHEARSAL PASSED and was rolled back. Lock window: <n>s.
```

Sim: 0.1 s. If it fails, stop.

### Step 3 -- Execute

```powershell
.\sql\scripts\Deploy-ProdRelease.ps1 -ServerInstance 172.17.10.148 -Username Ignition -DatabaseName MPP_MES_Prod -Mode Execute -ExpectedPlan <fingerprint>
```

Type `MPP_MES_Prod`. Expect `[9] ... Backup written and verified.`, the same two step markers, `== COMMITTED`,
then (as on `MPP_MES_ProdSim1204X`):

```
[11] After commit
  R__Descriptions_ExtendedProperties.sql applied.
  Every repo migration is recorded.
  All 2 applied repeatable(s) now match the repo byte-for-byte.
DONE
```

Note the backup path in section 9. **Go straight to section 5.**

## 5. Ignition import -- right after the SQL; Core only

Designer -> File -> Import, accept overwrite (not the Gateway web page's project import). From
`C:\Users\JacquesPotgieter\Documents\Dev\MPP\.claude\worktrees\release-1204\dist\ignition-exports\`:

1. `Core_aim-refresh-retry_2026-12-04_0947.zip` -- 3 resources, all MODIFIED:
   `ignition/named-query/lots/AimShipperIdPool_ListUnposted`, `ignition/script-python/BlueRidge/Lots/AimPool`,
   `ignition/script-python/BlueRidge/Lots/AimPost`.

No MPP or MPP_Config archive. No screen changes, so no F5 is needed. From the import on, the 44 refused serials
stop being re-sent: the gateway log's `retryTick` stats line drops to the rows that are actually due (or
disappears when nothing is due).

**Check:** in the gateway log, no `retryTick failed` after the import. A `retryTick failed ... too many
arguments` would mean the SQL did not land; import the ROLLBACK archive (section 8) and stop.

## 6. Remediation -- refresh one box, test it, then the rest; then the labels

Every script below rehearses (runs inside a transaction, rolls back) unless given `-Commit`, which asks you to
type `COMMIT`. Use your own AD login (the `AdAccount` on your `AppUser` row); a wrong one lists the valid ones
and stops. Box `1206` (serial `114016991`, completed 12-02) is used as the test box; any 66V box works.

**6.1 Refresh ONE box.**

```powershell
.\sql\scratch\Run-AimRefresh66V.ps1 -Username Ignition -AdAccount <your AD login> -ContainerId 1206
```

Expect `== Rows to refresh: 1`, `StoredPart 1932166VA100 -> NewPart 1932166V A100`, `Status 1 ... now posts as
1932166V A100; requeued for AIM.`, `== Refreshed 1 of 1; refused 0; audit rows 1`, `== REHEARSAL: rolled back`.
Then commit it:

```powershell
.\sql\scratch\Run-AimRefresh66V.ps1 -Username Ignition -AdAccount <your AD login> -ContainerId 1206 -Commit
```

**6.2 Watch it post** (wait about a minute for the retry timer):

```powershell
.\sql\scratch\Run-AimStoredSerials.ps1 -Username Ignition -Serial 14016991
```

Expect section 1: `StoredVsNow same`, `PostState posted`, `PostedET` a minute or so after the commit; section 3:
`Accepted 1`.

- **`OWED (failing)` with `AIM rejected:` again** -- AIM refuses `1932166V A100` too. The box is parked (no
  retry storm). **Stop here**: the part is not what AIM has on the blanket. Ask MPP / AIM for the exact
  customer part, correct the part number, and refresh the box again (the proc allows a refused row).
- **`queued` and no attempt after 2 minutes** -- the retry timer is not running. Check `AimPostTimer` is
  enabled on the gateway.

**6.3 Print that box's label, and have Tom scan it at the shipping tablet.**

```powershell
.\sql\scratch\Run-AimRelabel66V.ps1 -Username Ignition -AdAccount <your AD login> -ContainerId 1206
.\sql\scratch\Run-AimRelabel66V.ps1 -Username Ignition -AdAccount <your AD login> -ContainerId 1206 -Commit
```

Expect the candidate row `1206 ... posted ... OS-66V-TC-A100-T1 ... reprint` (the terminal that printed the box)
and `PBarcodeCorrected yes`, `SameSerial yes`. The label prints at that station's printer within **about 5
minutes** (the gateway print sweep sends unprinted label rows older than 60 s). Put it on box 1206; Tom scans it.
Expected: the tablet finds serial `S014016991`.

- *Label does not print in 10 minutes* -- the station's print-failure banner names the reason.
  `PrintFailureSweepTimer` must be enabled.
- *Tablet still says not on file* -- check 6.2 said `posted`. If it did, stop and send me the tablet screen.

**6.4 Refresh the rest** (rehearse, read, then commit):

```powershell
.\sql\scratch\Run-AimRefresh66V.ps1 -Username Ignition -AdAccount <your AD login>
.\sql\scratch\Run-AimRefresh66V.ps1 -Username Ignition -AdAccount <your AD login> -Commit
```

Expect `== Rows to refresh: 43` (44 minus box 1206; more if more 66V boxes were completed before the part number
was corrected), every row `Status 1`, `refused 0`. A commit run refuses to commit unless every row refreshed.
After a minute:

```powershell
.\sql\scratch\Run-AimStoredSerials.ps1 -Username Ignition -PartLike '%66V%' -Days 45
```

Expect section 2: one line, `same`, `posted`, `Boxes` = all of them.

**6.5 Batch print the labels, boxes from 11/30 on** (rehearse, read, then commit):

```powershell
.\sql\scratch\Run-AimRelabel66V.ps1 -Username Ignition -AdAccount <your AD login>
.\sql\scratch\Run-AimRelabel66V.ps1 -Username Ignition -AdAccount <your AD login> -Commit
```

Expect 21 candidates (containers 1142-1206; 1206 again unless already shipped) with `reprint`, each
`PBarcodeCorrected yes`. They print at the station that printed each box within ~5 minutes. To print them all
at one station instead, add `-TerminalLocationId <id>`.

**6.6 The older boxes (11-05 to 11-25, 23 boxes, still in the building):**

```powershell
.\sql\scratch\Run-AimRelabel66V.ps1 -Username Ignition -AdAccount <your AD login> -SinceEt 2026-11-01
```

Rehearse, read, then `-Commit`. This also lists the 11/30+ boxes again; reprinting one twice only prints a
second identical label.

## 7. Verification (most important first)

1. **Tom's scan in 6.3 finds the serial.** That is the whole point; nothing else proves AIM filed it.
2. **No 66V serial owed:** 6.4's check shows every box `posted`. The owed-to-AIM screen no longer lists them.
3. **The retry storm is over:** the Failure Log (Audit Browser) stops gaining `AimPostFailed` rows every
   minute; the gateway log's `retryTick` line stops listing 44 attempts.
4. **A new 66V box posts on its first try** (the corrected part number at completion): the next box completed
   at the pass-through station shows `posted` within seconds.
5. **Schema:** `SELECT OBJECT_ID('Lots.AimShipperIdPool_RefreshCustomerPart')` is not NULL.

## 8. Rollback

- **Before commit:** nothing to undo.
- **After commit, SQL:** fix forward. To restore the old retry behaviour, deploy from
  `release/2026-11-20-sp-review-scale-packout-cal` (its preview shows `ListUnposted` CHANGED back, and warns
  `RefreshCustomerPart` exists with no file, left untouched). The `[9]` backup only for a catastrophe -- it
  discards plant data written since.
- **Ignition:** import `Core_aim-refresh-retry-ROLLBACK_2026-12-04_0951.zip` (the same 3 resources at prod's
  11-20 versions). Safe with either SQL.
- **Remediation:** a refreshed serial that AIM accepted cannot be un-posted from our side. Before the commit,
  every script only rehearses.

## 9. Outcome -- filled in after the release

_(still to fill in)_ -- date and time ET, preview numbers and fingerprint, lock window, backup path, import,
6.1-6.6 results, Tom's scan.

## 10. Follow-up

- **Merge #39, then #40 and #41** so `main` matches prod.
- **The location seed still spells it the wrong way:** `sql/seeds/011_seed_locations_mpp_plant.sql` names the
  `OS-66V-TC-A100` station's part `19321-66V-A100`. Correct it so a rebuild does not reintroduce the form.
- **A refused post should be seen the minute it happens**, not after two weeks: a station banner or alarm on the
  first `AIM rejected:` for a box. Not built.
- **Delete** the 95 MB report `sql/scratch/2026-12-04_aim_stored_serials_20261204_091248.txt` in the main
  checkout: it holds the AIM token in the clear (written before the runner masked it).
