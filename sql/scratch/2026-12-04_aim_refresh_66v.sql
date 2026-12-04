-- 2026-12-04  One-off remediation: carry the corrected part number onto the
-- 66V boxes whose AIM serials were refused.
--
-- WHY: part 19321-66V -A100 was entered without the space before the last dash.
-- Lots.Container_Complete stored the AIM customer part '1932166VA100' on each
-- box's Lots.AimShipperIdPool row; AIM refused every post (it wants
-- '1932166V A100'), so the serials were never filed and the shipping tablet says
-- "Serial Number not on file". The part number is now corrected, but the stored
-- value is what every retry sends. This runs Lots.AimShipperIdPool_RefreshCustomerPart
-- (audited) on each such row; the retry timer then posts them within a minute.
--
-- WHAT IT TOUCHES: owed rows only (consumed, not posted, not voided) for the part
-- below whose stored customer part differs from the one derived from today's part
-- number. Nothing else.
--
-- @Commit = 0 (the default, and how this file is committed): every proc call RUNS
-- inside a transaction and is ROLLED BACK. It does not skip the writes. Arm a temp
-- copy with Run-AimRefresh66V.ps1 -Commit; never commit this file armed.
--
-- @ContainerId: one box only (do one first, confirm AIM accepts it, then the rest).
--
-- AFTER THE COMMIT: reprint each box's label (same serial, corrected P barcode).
-- The label printed before still carries the old part.

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Commit       BIT           = 0;
DECLARE @AdAccount    NVARCHAR(100) = N'';
DECLARE @PartNumber   NVARCHAR(50)  = N'19321-66V -A100';
DECLARE @ContainerId  BIGINT        = NULL;

-- ---- who is making the change -------------------------------------------
DECLARE @AppUserId BIGINT = (SELECT TOP 1 Id FROM Location.AppUser
                             WHERE AdAccount = @AdAccount AND DeprecatedAt IS NULL ORDER BY Id);
IF @AppUserId IS NULL
BEGIN
    PRINT N'No active AppUser with AdAccount = ''' + @AdAccount + N'''. Active AD-mapped users:';
    SELECT Id, AdAccount, Initials, DisplayName FROM Location.AppUser
    WHERE AdAccount IS NOT NULL AND DeprecatedAt IS NULL ORDER BY AdAccount;
    RETURN;
END

DECLARE @ItemId BIGINT = (SELECT Id FROM Parts.Item WHERE PartNumber = @PartNumber AND DeprecatedAt IS NULL);
IF @ItemId IS NULL
BEGIN
    PRINT N'Part ''' + @PartNumber + N''' not found (active). Nothing done.';
    RETURN;
END

DECLARE @Derived NVARCHAR(50) = Parts.ufn_AimCustomerPartNumber(@PartNumber);
PRINT N'Part ' + @PartNumber + N' -> AIM customer part [' + @Derived + N']; acting as AppUser '
    + CAST(@AppUserId AS NVARCHAR(20)) + N'; @Commit = ' + CAST(@Commit AS NVARCHAR(1))
    + CASE WHEN @ContainerId IS NULL THEN N'' ELSE N'; container ' + CAST(@ContainerId AS NVARCHAR(20)) + N' only' END;

-- ---- the rows ---------------------------------------------------------------
IF OBJECT_ID('tempdb..#target') IS NOT NULL DROP TABLE #target;
SELECT p.Id AS PoolId, p.AimShipperId, p.ConsumedByContainerId AS ContainerId,
       p.CustomerPartNumber AS StoredPart, p.PostAttempts,
       CAST(p.ConsumedAt AT TIME ZONE 'UTC' AT TIME ZONE 'Eastern Standard Time' AS DATETIME2(0)) AS CompletedET
INTO #target
FROM Lots.AimShipperIdPool p
JOIN Lots.Container c ON c.Id = p.ConsumedByContainerId
WHERE c.ItemId = @ItemId
  AND p.PostedAt IS NULL
  AND p.VoidedAt IS NULL
  AND (p.CustomerPartNumber IS NULL
       OR CAST(p.CustomerPartNumber AS VARBINARY(200)) <> CAST(@Derived AS VARBINARY(200)))
  AND (@ContainerId IS NULL OR p.ConsumedByContainerId = @ContainerId);

DECLARE @N INT = (SELECT COUNT(*) FROM #target);
PRINT N'== Rows to refresh: ' + CAST(@N AS NVARCHAR(10));
SELECT PoolId, AimShipperId, N'0' + RIGHT(AimShipperId, 8) AS SerialAimFiles, ContainerId,
       StoredPart, @Derived AS NewPart, PostAttempts, CompletedET
FROM #target ORDER BY ContainerId;
IF @N = 0
BEGIN
    PRINT N'Nothing to do.';
    RETURN;
END

-- ---- run the proc on each, inside one transaction -------------------------
IF OBJECT_ID('tempdb..#result') IS NOT NULL DROP TABLE #result;
CREATE TABLE #result (PoolId BIGINT, Status BIT, Message NVARCHAR(500));
DECLARE @r TABLE (Status BIT, Message NVARCHAR(500));
DECLARE @PoolId BIGINT;

BEGIN TRANSACTION;

DECLARE cur CURSOR LOCAL FAST_FORWARD FOR SELECT PoolId FROM #target ORDER BY ContainerId;
OPEN cur;
FETCH NEXT FROM cur INTO @PoolId;
WHILE @@FETCH_STATUS = 0
BEGIN
    DELETE FROM @r;
    INSERT INTO @r EXEC Lots.AimShipperIdPool_RefreshCustomerPart @Id = @PoolId, @AppUserId = @AppUserId;
    INSERT INTO #result (PoolId, Status, Message) SELECT @PoolId, Status, Message FROM @r;
    FETCH NEXT FROM cur INTO @PoolId;
END
CLOSE cur;
DEALLOCATE cur;

PRINT N'== Proc results';
SELECT r.PoolId, t.ContainerId, r.Status, r.Message FROM #result r JOIN #target t ON t.PoolId = r.PoolId ORDER BY t.ContainerId;

PRINT N'== Rows as they stand inside the transaction';
SELECT p.Id AS PoolId, p.AimShipperId, p.ConsumedByContainerId AS ContainerId,
       p.CustomerPartNumber AS NowStored,
       CASE WHEN p.LastPostError IS NULL THEN N'requeued' ELSE N'still has an error' END AS RetryState,
       p.PostAttempts
FROM Lots.AimShipperIdPool p JOIN #target t ON t.PoolId = p.Id
ORDER BY p.ConsumedByContainerId;

DECLARE @Ok   INT = (SELECT COUNT(*) FROM #result WHERE Status = 1);
DECLARE @Fail INT = (SELECT COUNT(*) FROM #result WHERE ISNULL(Status, 0) = 0);
DECLARE @Audit INT = (SELECT COUNT(*) FROM Audit.ConfigLog l JOIN #target t ON t.PoolId = l.EntityId
                      WHERE l.LoggedAt >= DATEADD(MINUTE, -5, SYSUTCDATETIME())
                        AND l.Description LIKE N'%' + t.AimShipperId + N'%Customer part%');
PRINT N'== Refreshed ' + CAST(@Ok AS NVARCHAR(10)) + N' of ' + CAST(@N AS NVARCHAR(10))
    + N'; refused ' + CAST(@Fail AS NVARCHAR(10)) + N'; audit rows ' + CAST(@Audit AS NVARCHAR(10));

IF @Commit = 1 AND @Fail = 0 AND @Ok = @N
BEGIN
    COMMIT TRANSACTION;
    PRINT N'== COMMITTED. The AIM retry timer posts these within about a minute.';
END
ELSE
BEGIN
    ROLLBACK TRANSACTION;
    IF @Commit = 1
        PRINT N'== ROLLED BACK: not every row refreshed cleanly. Nothing changed.';
    ELSE
        PRINT N'== REHEARSAL: rolled back. Nothing changed. Re-run with -Commit if the above is right.';
END
