-- 2026-12-04  One-off: reprint the shipping labels of the 66V boxes whose AIM
-- customer part was refreshed (2026-12-04_aim_refresh_66v.sql), so the label's
-- P barcode carries the corrected part. Same serial; Lots.ShippingLabel_Reprint
-- re-renders the label from the CURRENT part number and appends a new label row
-- (Initial = 0, reason ReprintDamaged). The original row is untouched.
--
-- HOW IT PRINTS: this script only writes the reprint rows, through the proc. The
-- gateway's PrintFailureSweepTimer (every ~5 min) sends any label row that is
-- unprinted, not failed and older than 60 s to its terminal's printer -- in
-- gateway scope, so USB-queue printers work. Expect the labels within ~5 minutes
-- of the commit, at the terminal named in TerminalCode below. A label that fails
-- to send shows on that station's print-failure banner.
--
-- WHICH BOXES: containers of @PartNumber, status Complete (not shipped / void),
-- completed on or after @SinceEt (Eastern), with a non-void label; the newest
-- label is the one reprinted. @RequirePosted = 1 (default) skips a box whose
-- serial AIM has not yet accepted: a label for an unfiled serial still scans
-- "not on file". @ContainerId = one box only (print one for the shipping test).
--
-- @Commit = 0 (the default, and how this file is committed): the proc calls RUN
-- inside a transaction and are ROLLED BACK. Arm a temp copy with
-- Run-AimRelabel66V.ps1 -Commit; never commit this file armed.

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Commit             BIT           = 0;
DECLARE @AdAccount          NVARCHAR(100) = N'';
DECLARE @PartNumber         NVARCHAR(50)  = N'19321-66V -A100';
DECLARE @SinceEt            DATE          = '2026-11-30';
DECLARE @ContainerId        BIGINT        = NULL;
DECLARE @TerminalLocationId BIGINT        = NULL;   -- NULL = the terminal that printed the box's label
DECLARE @RequirePosted      BIT           = 1;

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
IF @TerminalLocationId IS NOT NULL AND NOT EXISTS (SELECT 1 FROM Location.Location WHERE Id = @TerminalLocationId AND DeprecatedAt IS NULL)
BEGIN
    PRINT N'Terminal location ' + CAST(@TerminalLocationId AS NVARCHAR(20)) + N' not found. Nothing done.';
    RETURN;
END

DECLARE @Derived  NVARCHAR(50) = Parts.ufn_AimCustomerPartNumber(@PartNumber);
DECLARE @SinceUtc DATETIME2(3) = CAST(CAST(@SinceEt AS DATETIME2(3)) AT TIME ZONE 'Eastern Standard Time' AT TIME ZONE 'UTC' AS DATETIME2(3));
DECLARE @Complete BIGINT = (SELECT Id FROM Lots.ContainerStatusCode WHERE Code = N'Complete');

PRINT N'Part ' + @PartNumber + N' (label P barcode should read P' + @Derived + N'); since '
    + CONVERT(NVARCHAR(10), @SinceEt, 120) + N' ET; RequirePosted = ' + CAST(@RequirePosted AS NVARCHAR(1))
    + N'; @Commit = ' + CAST(@Commit AS NVARCHAR(1))
    + CASE WHEN @ContainerId IS NULL THEN N'' ELSE N'; container ' + CAST(@ContainerId AS NVARCHAR(20)) + N' only' END;

IF OBJECT_ID('tempdb..#box') IS NOT NULL DROP TABLE #box;
SELECT c.Id AS ContainerId,
       lbl.Id AS LabelId, lbl.AimShipperId,
       N'13218001' + RIGHT(lbl.AimShipperId, 8) AS LabelSerial,
       ISNULL(@TerminalLocationId, lbl.TerminalLocationId) AS PrintTerminalId,
       CAST(c.CompletedAt AT TIME ZONE 'UTC' AT TIME ZONE 'Eastern Standard Time' AS DATETIME2(0)) AS CompletedET,
       CASE WHEN p.PostedAt IS NOT NULL THEN N'posted'
            WHEN p.Id IS NULL THEN N'(no pool row)'
            WHEN p.LastPostError IS NULL THEN N'queued'
            ELSE N'NOT POSTED' END AS AimState,
       p.CustomerPartNumber AS AimPartStored
INTO #box
FROM Lots.Container c
CROSS APPLY (SELECT TOP 1 s.Id, s.AimShipperId, s.TerminalLocationId
             FROM Lots.ShippingLabel s
             WHERE s.ContainerId = c.Id AND s.IsVoid = 0
             ORDER BY s.Id DESC) lbl
LEFT JOIN Lots.AimShipperIdPool p ON p.AimShipperId = lbl.AimShipperId
WHERE c.ItemId = @ItemId
  AND c.ContainerStatusCodeId = @Complete
  AND c.CompletedAt >= @SinceUtc
  AND (@ContainerId IS NULL OR c.Id = @ContainerId);

PRINT N'== Candidate boxes';
SELECT b.ContainerId, b.LabelSerial, b.CompletedET, b.AimState, b.AimPartStored,
       b.PrintTerminalId, t.Code AS TerminalCode,
       CASE WHEN @RequirePosted = 1 AND b.AimState <> N'posted' THEN N'SKIP (AIM has not accepted the serial)'
            WHEN b.PrintTerminalId IS NULL THEN N'SKIP (no terminal to print at)'
            ELSE N'reprint' END AS Action
FROM #box b LEFT JOIN Location.Location t ON t.Id = b.PrintTerminalId
ORDER BY b.ContainerId;

IF OBJECT_ID('tempdb..#do') IS NOT NULL DROP TABLE #do;
SELECT * INTO #do FROM #box
WHERE PrintTerminalId IS NOT NULL AND (@RequirePosted = 0 OR AimState = N'posted');
DECLARE @N INT = (SELECT COUNT(*) FROM #do);
PRINT N'== Labels to reprint: ' + CAST(@N AS NVARCHAR(10));
IF @N = 0
BEGIN
    PRINT N'Nothing to do.';
    RETURN;
END

IF OBJECT_ID('tempdb..#result') IS NOT NULL DROP TABLE #result;
CREATE TABLE #result (ContainerId BIGINT, Status BIT, Message NVARCHAR(500), NewLabelId BIGINT);
DECLARE @r TABLE (Status BIT, Message NVARCHAR(500), NewId BIGINT);
DECLARE @Cid BIGINT, @Lid BIGINT, @Tid BIGINT;

BEGIN TRANSACTION;

DECLARE cur CURSOR LOCAL FAST_FORWARD FOR SELECT ContainerId, LabelId, PrintTerminalId FROM #do ORDER BY ContainerId;
OPEN cur;
FETCH NEXT FROM cur INTO @Cid, @Lid, @Tid;
WHILE @@FETCH_STATUS = 0
BEGIN
    DELETE FROM @r;
    INSERT INTO @r EXEC Lots.ShippingLabel_Reprint
        @ShippingLabelId = @Lid, @PrintReasonCode = N'ReprintDamaged',
        @AppUserId = @AppUserId, @TerminalLocationId = @Tid;
    INSERT INTO #result (ContainerId, Status, Message, NewLabelId) SELECT @Cid, Status, Message, NewId FROM @r;
    FETCH NEXT FROM cur INTO @Cid, @Lid, @Tid;
END
CLOSE cur;
DEALLOCATE cur;

PRINT N'== New label rows (inside the transaction)';
SELECT r.ContainerId, r.Status, r.Message, r.NewLabelId,
       CASE WHEN s.ZplContent LIKE N'%^FDP' + @Derived + N'^FS%' THEN N'yes' ELSE N'*** NO ***' END AS PBarcodeCorrected,
       CASE WHEN s.ZplContent LIKE N'%13218001' + RIGHT(s.AimShipperId, 8) + N'%' THEN N'yes' ELSE N'*** NO ***' END AS SameSerial
FROM #result r LEFT JOIN Lots.ShippingLabel s ON s.Id = r.NewLabelId
ORDER BY r.ContainerId;

DECLARE @Ok   INT = (SELECT COUNT(*) FROM #result r JOIN Lots.ShippingLabel s ON s.Id = r.NewLabelId
                     WHERE r.Status = 1 AND s.ZplContent LIKE N'%^FDP' + @Derived + N'^FS%');
DECLARE @Fail INT = @N - @Ok;
PRINT N'== Reprinted ' + CAST(@Ok AS NVARCHAR(10)) + N' of ' + CAST(@N AS NVARCHAR(10))
    + N' with the corrected P barcode; problems ' + CAST(@Fail AS NVARCHAR(10));

IF @Commit = 1 AND @Fail = 0
BEGIN
    COMMIT TRANSACTION;
    PRINT N'== COMMITTED. The gateway print sweep sends these to the printer within ~5 minutes.';
END
ELSE
BEGIN
    ROLLBACK TRANSACTION;
    IF @Commit = 1
        PRINT N'== ROLLED BACK: not every label came out right. Nothing changed.';
    ELSE
        PRINT N'== REHEARSAL: rolled back. Nothing changed. Re-run with -Commit if the above is right.';
END
