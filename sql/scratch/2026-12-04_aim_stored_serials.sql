-- 2026-12-04  READ-ONLY.  The AIM serials stored on completed boxes, and why
-- a box might scan "Serial Number not on file" at the AIM shipping tablet.
--
-- Background: Lots.Container_Complete stores the AIM customer part number
-- (Parts.ufn_AimCustomerPartNumber(Item.PartNumber) at that moment) on the
-- box's Lots.AimShipperIdPool row, and every later post re-sends that stored
-- value. Correcting Item.PartNumber afterwards does NOT change it. So a box
-- completed while the part number was wrong keeps posting the wrong part, AIM
-- refuses it, the serial is never filed, and the tablet says "not on file".
--
-- Edit the three settings, then run against the database you want to inspect.
-- Times are shown Eastern.

SET NOCOUNT ON;
-- A diagnostic read on a live plant: take no shared locks, so it can never
-- hold up a line's writes (or wait behind them). A row mid-write may show.
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
-- Never wait more than 10 s for a lock (a schema lock from a partition job,
-- say): fail with error 1222 instead of hanging.
SET LOCK_TIMEOUT 10000;
-- Progress markers below use RAISERROR ... WITH NOWAIT, which reaches the
-- screen at once (PRINT waits for the whole batch).
DECLARE @t0 DATETIME2(3) = SYSUTCDATETIME();
DECLARE @s INT;

DECLARE @Days     INT           = 14;       -- boxes completed in the last N days
DECLARE @PartLike NVARCHAR(60)  = N'%';     -- e.g. N'%6MA%' (matches current OR stored part)
DECLARE @Serial   NVARCHAR(50)  = NULL;     -- optional: one serial, any form (113906404 / 013906404 / 13906404)

DECLARE @Since DATETIME2(3) = DATEADD(DAY, -@Days, SYSUTCDATETIME());
DECLARE @Last8 NVARCHAR(8)  = CASE WHEN @Serial IS NULL THEN NULL ELSE RIGHT(LTRIM(RTRIM(@Serial)), 8) END;

IF OBJECT_ID('tempdb..#box') IS NOT NULL DROP TABLE #box;

SET @s = DATEDIFF(SECOND, @t0, SYSUTCDATETIME());
RAISERROR(N'-- [%d s] reading the stored serials (Lots.AimShipperIdPool)...', 0, 1, @s) WITH NOWAIT;

SELECT
    p.Id                                                           AS PoolId,
    p.AimShipperId                                                 AS SerialIssued,
    N'0' + RIGHT(p.AimShipperId, 8)                                AS SerialPosted,   -- what AIM files / the tablet looks up
    N'13218001' + RIGHT(p.AimShipperId, 8)                         AS LabelSerial,    -- printed after 1S
    p.ConsumedByContainerId                                        AS ContainerId,
    c.ItemId,
    i.PartNumber                                                   AS PartNumberNow,
    Parts.ufn_AimCustomerPartNumber(i.PartNumber)                  AS AimPartNow,
    p.CustomerPartNumber                                           AS AimPartStored,
    CASE WHEN p.CustomerPartNumber IS NULL THEN N'(none stored)'
         WHEN p.CustomerPartNumber = Parts.ufn_AimCustomerPartNumber(i.PartNumber) COLLATE Latin1_General_CS_AS
              THEN N'same'
         ELSE N'*** DIFFERENT ***' END                             AS StoredVsNow,
    p.Quantity,
    p.LotNumber,
    CAST(p.ConsumedAt        AT TIME ZONE 'UTC' AT TIME ZONE 'Eastern Standard Time' AS DATETIME2(0)) AS CompletedET,
    CAST(p.PostedAt          AT TIME ZONE 'UTC' AT TIME ZONE 'Eastern Standard Time' AS DATETIME2(0)) AS PostedET,
    p.PostAttempts,
    CAST(p.LastPostAttemptAt AT TIME ZONE 'UTC' AT TIME ZONE 'Eastern Standard Time' AS DATETIME2(0)) AS LastAttemptET,
    LEFT(CASE WHEN CHARINDEX(N'/mes/floor/', LEFT(p.LastPostError, 4000)) > 0 AND CHARINDEX(N'/postserial', LEFT(p.LastPostError, 4000)) > CHARINDEX(N'/mes/floor/', LEFT(p.LastPostError, 4000))
            THEN LEFT(LEFT(p.LastPostError, 4000), CHARINDEX(N'/mes/floor/', LEFT(p.LastPostError, 4000)) - 1) + N'/mes/floor/<company>/<token>'
                 + SUBSTRING(LEFT(p.LastPostError, 4000), CHARINDEX(N'/postserial', LEFT(p.LastPostError, 4000)), 4000)
            ELSE LEFT(p.LastPostError, 4000) END, 150)                                     AS LastPostError,
    CAST(p.VoidedAt          AT TIME ZONE 'UTC' AT TIME ZONE 'Eastern Standard Time' AS DATETIME2(0)) AS VoidedET,
    CASE WHEN p.VoidedAt IS NOT NULL THEN N'VOIDED'
         WHEN p.PostedAt IS NOT NULL THEN N'posted'
         WHEN ISNULL(p.PostAttempts, 0) = 0 THEN N'NEVER TRIED'
         ELSE N'OWED (failing)' END                                AS PostState
INTO #box
FROM Lots.AimShipperIdPool p
JOIN Lots.Container c   ON c.Id = p.ConsumedByContainerId
JOIN Parts.Item     i   ON i.Id = c.ItemId
WHERE p.ConsumedAt >= @Since
  AND (i.PartNumber LIKE @PartLike OR p.CustomerPartNumber LIKE REPLACE(@PartLike, N'-', N''))
  AND (@Last8 IS NULL OR RIGHT(p.AimShipperId, 8) = @Last8);

-- 1. One row per box: the stored serial, the stored vs current part, post state.
SET @s = DATEDIFF(SECOND, @t0, SYSUTCDATETIME());
RAISERROR(N'-- [%d s] boxes read', 0, 1, @s) WITH NOWAIT;
PRINT N'== 1. Stored AIM serials (newest first)';
SELECT b.*,
       (SELECT TOP 1 CAST(s.PrintedAt AT TIME ZONE 'UTC' AT TIME ZONE 'Eastern Standard Time' AS DATETIME2(0))
          FROM Lots.ShippingLabel s
         WHERE s.ContainerId = b.ContainerId AND s.IsVoid = 0
         ORDER BY s.Id DESC)                                       AS LabelPrintedET,
       (SELECT COUNT(*) FROM Lots.ShippingLabel s
         WHERE s.ContainerId = b.ContainerId)                      AS LabelRows
FROM #box b
ORDER BY b.CompletedET DESC;

-- 2. Summary by part: how many boxes are posted / owed / never tried, and
--    how many carry a stored part that differs from today's part number.
PRINT N'== 2. Summary by part';
SELECT PartNumberNow, AimPartStored, StoredVsNow, PostState, COUNT(*) AS Boxes,
       MIN(CompletedET) AS FirstCompletedET, MAX(CompletedET) AS LastCompletedET
FROM #box
GROUP BY PartNumberNow, AimPartStored, StoredVsNow, PostState
ORDER BY PartNumberNow, PostState;

-- 3. What AIM actually answered: postserial calls for these serials.
--    The URL path carries the AIM token: only the text after '?' is shown.
--    The AIM calls are read ONCE (seek on IX_InterfaceLog_System) into #post,
--    then matched to the boxes -- never a text search of the log per box.
SET @s = DATEDIFF(SECOND, @t0, SYSUTCDATETIME());
RAISERROR(N'-- [%d s] reading the AIM postserial calls (Audit.InterfaceLog)...', 0, 1, @s) WITH NOWAIT;
IF OBJECT_ID('tempdb..#post') IS NOT NULL DROP TABLE #post;

-- One pass over the AIM calls: pull the 9-digit serial out of each posted
-- query ONCE, keep only calls for the boxes above, then number them newest
-- first per serial. Matching is then an equality on Last8, never a text
-- search per box (an owed serial is retried about once a minute, so the log
-- holds thousands of calls per refused box).
-- AIM's rejection text ECHOES THE REQUEST LINE, AIM token included: it is
-- masked here before anything is shown or saved.
WITH calls AS (
    SELECT l.LoggedAt, l.ResponsePayload, l.ErrorDescription,
           SUBSTRING(l.RequestPayload, CHARINDEX(N'?', l.RequestPayload) + 1, 300) AS Q
    FROM Audit.InterfaceLog l
    WHERE l.SystemName = N'AIM'
      AND l.LoggedAt >= DATEADD(DAY, -1, @Since)
      AND l.Description = N'AIM postserial'
), keyed AS (
    SELECT c.*,
           CASE WHEN PATINDEX(N'%[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]%', c.Q) > 0
                THEN RIGHT(SUBSTRING(c.Q, PATINDEX(N'%[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]%', c.Q), 9), 8)
           END AS Last8
    FROM calls c
)
SELECT k.Last8, k.LoggedAt, k.ResponsePayload,
       LEFT(CASE WHEN CHARINDEX(N'/mes/floor/', LEFT(k.ErrorDescription, 4000)) > 0 AND CHARINDEX(N'/postserial', LEFT(k.ErrorDescription, 4000)) > CHARINDEX(N'/mes/floor/', LEFT(k.ErrorDescription, 4000))
                   THEN LEFT(LEFT(k.ErrorDescription, 4000), CHARINDEX(N'/mes/floor/', LEFT(k.ErrorDescription, 4000)) - 1) + N'/mes/floor/<company>/<token>'
                        + SUBSTRING(LEFT(k.ErrorDescription, 4000), CHARINDEX(N'/postserial', LEFT(k.ErrorDescription, 4000)), 4000)
                   ELSE LEFT(k.ErrorDescription, 4000) END, 200) AS ErrorDescription,
       LEFT(k.Q, 200) AS PostedQuery,
       ROW_NUMBER() OVER (PARTITION BY k.Last8 ORDER BY k.LoggedAt DESC) AS Rn
INTO #post
FROM keyed k
WHERE k.Last8 IN (SELECT RIGHT(SerialIssued, 8) FROM #box);

SET @s = DATEDIFF(SECOND, @t0, SYSUTCDATETIME());
RAISERROR(N'-- [%d s] AIM calls read', 0, 1, @s) WITH NOWAIT;
PRINT N'== 3. AIM postserial calls per box (latest reply shown)';
SELECT b.SerialPosted, b.ContainerId, b.AimPartStored,
       COUNT(p.LoggedAt)                                                   AS Calls,
       SUM(CASE WHEN p.ResponsePayload = N'OK' THEN 1 ELSE 0 END)          AS Accepted,
       CAST(MIN(p.LoggedAt) AT TIME ZONE 'UTC' AT TIME ZONE 'Eastern Standard Time' AS DATETIME2(0)) AS FirstCallET,
       CAST(MAX(p.LoggedAt) AT TIME ZONE 'UTC' AT TIME ZONE 'Eastern Standard Time' AS DATETIME2(0)) AS LastCallET,
       MAX(CASE WHEN p.Rn = 1 THEN p.ErrorDescription END)                 AS LastError,
       MAX(CASE WHEN p.Rn = 1 THEN p.PostedQuery END)                      AS LastPostedQuery
FROM #box b
LEFT JOIN #post p ON p.Last8 = RIGHT(b.SerialIssued, 8)
GROUP BY b.SerialPosted, b.ContainerId, b.AimPartStored
ORDER BY b.ContainerId DESC;

-- 4. The AIM Failure Log rows (Audit Browser > Failure Log) for these boxes.
SET @s = DATEDIFF(SECOND, @t0, SYSUTCDATETIME());
RAISERROR(N'-- [%d s] reading Audit.FailureLog...', 0, 1, @s) WITH NOWAIT;
PRINT N'== 4. AimPostFailed rows in Audit.FailureLog, per box';
SELECT f.EntityId AS ContainerId,
       COUNT(*)                                                            AS FailureRows,
       CAST(MIN(f.AttemptedAt) AT TIME ZONE 'UTC' AT TIME ZONE 'Eastern Standard Time' AS DATETIME2(0)) AS FirstET,
       CAST(MAX(f.AttemptedAt) AT TIME ZONE 'UTC' AT TIME ZONE 'Eastern Standard Time' AS DATETIME2(0)) AS LastET,
       LEFT(MAX(CASE WHEN CHARINDEX(N'/mes/floor/', LEFT(f.FailureReason, 4000)) > 0 AND CHARINDEX(N'/postserial', LEFT(f.FailureReason, 4000)) > CHARINDEX(N'/mes/floor/', LEFT(f.FailureReason, 4000))
            THEN LEFT(LEFT(f.FailureReason, 4000), CHARINDEX(N'/mes/floor/', LEFT(f.FailureReason, 4000)) - 1) + N'/mes/floor/<company>/<token>'
                 + SUBSTRING(LEFT(f.FailureReason, 4000), CHARINDEX(N'/postserial', LEFT(f.FailureReason, 4000)), 4000)
            ELSE LEFT(f.FailureReason, 4000) END), 200) AS SampleReason
FROM Audit.FailureLog f
JOIN Audit.LogEventType  et ON et.Id = f.LogEventTypeId AND et.Code = N'AimPostFailed'
JOIN Audit.LogEntityType en ON en.Id = f.LogEntityTypeId AND en.Code = N'Container'
WHERE f.AttemptedAt >= @Since
  AND f.EntityId IN (SELECT ContainerId FROM #box)
GROUP BY f.EntityId
ORDER BY f.EntityId DESC;

DROP TABLE #post;
DROP TABLE #box;
SET @s = DATEDIFF(SECOND, @t0, SYSUTCDATETIME());
RAISERROR(N'-- [%d s] done', 0, 1, @s) WITH NOWAIT;

