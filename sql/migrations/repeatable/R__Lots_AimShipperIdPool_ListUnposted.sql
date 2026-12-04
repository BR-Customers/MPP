-- ============================================================
-- Repeatable:  R__Lots_AimShipperIdPool_ListUnposted.sql
-- Author:      Blue Ridge Automation
-- Version:     1.6 (2026-12-04) - @RetryableOnly: the retry sweep's cut-off (see v1.6 below).
-- Version:     1.5 (2026-11-04, container-as-LOT spec docs/superpowers/specs/2026-11-04-container-as-lot-and-lot-volume-design.md) - D8: the container's finished-good LOT(s) are read in BOTH shapes through Lots.ufn_ContainerLots (tray LOTs before migration 0119, the container LOT after, both for a mixed container).
-- Version:     1.4
-- Description: Rows owed to AIM - consumed but not yet reported. Serves BOTH the
--              retry sweep (BlueRidge.Lots.AimPost.retryTick) and the supervisor
--              list on /aim-pool. Oldest-first; order is a fairness choice only,
--              NOT a requirement - AIM accepts serials in any order (verified
--              2026-07-31). Timestamps returned in ET for display. Read proc:
--              empty rowset when nothing is owed.
--              v1.2 (2026-08-04, Migration 0054): CustomerPartNumber is
--              COALESCE(p.CustomerPartNumber, Parts.ufn_AimCustomerPartNumber(
--              i.PartNumber)) via the same LEFT JOIN self-heal as _GetForPost --
--              the supervisor /aim-pool list always shows a derived customer part
--              for a row whose snapshot came back NULL, since the derivation is a
--              pure function of the NOT NULL Item.PartNumber.
--              v1.3 (2026-08-18): Controlled Run Tag hold. This proc is the SINGLE
--              query behind AimPost.retryTick, the owed-to-AIM backlog screen and
--              alarmTick's age escalation, so excluding CRT-held serials here holds
--              the post back in all three at once. Without this the 60s sweep posts
--              a CRT container within a minute of completion, defeating the feature.
--              v1.4 (2026-09-11): orphans excluded. A consumed serial whose
--              container no longer exists is not owed to anyone -- there is no
--              shipment behind it. The 2026-09-09 prod FAT purge left exactly
--              that shape (999000001-007: consumed, unposted, container FK NULLed,
--              frozen Quantity/LotNumber intact), and v1.3 listed them, so the
--              retry sweep would have POSTed never-issued serials with FAT data to
--              live AIM the moment AimPostTimer was enabled. The rows are left as
--              they are (still consumed, still unposted) -- only no longer offered.
--              v1.6 (2026-12-04): RETRY CUT-OFF. 44 boxes of one part stored a wrong
--              customer part; AIM refused every post and the 60 s sweep retried each
--              of them every minute for up to a month (338k refusals in 14 days).
--              @RetryableOnly = 1 (passed ONLY by AimPost.retryTick) returns just the
--              rows that are due:
--                - REFUSED BY AIM (LastPostError 'AIM rejected:%' -- AIM answered, but
--                  not with our serial) is PARKED: never retried automatically.
--                  Retrying cannot change AIM's answer; a person must fix the cause.
--                  Lots.AimShipperIdPool_RefreshCustomerPart re-arms it (clears
--                  LastPostError) after the part is corrected or AIM is fixed.
--                - Any other failure (timeout, HTTP error, posting off) is retried
--                  every sweep for the first 10 attempts, then once an hour.
--                - A row with no LastPostError (never tried, or re-armed) is due now.
--              @RetryableOnly = 0 (the default; the backlog screen, tile and alarm)
--              returns EVERY owed row as before, parked ones included, so a refused
--              box stays visible and keeps aging into the alarm; its LastPostError
--              ('AIM rejected: ...') says why. RESULT SET UNCHANGED (same columns, same
--              order) -- eight tests and three Ignition callers capture it by shape.
--              The thresholds are constants here, not settings.
-- ============================================================
CREATE OR ALTER PROCEDURE Lots.AimShipperIdPool_ListUnposted
    @Top           INT = 50,
    @RetryableOnly BIT = 0
AS
BEGIN
    SET NOCOUNT ON;

    IF @Top IS NULL OR @Top < 1
        SET @Top = 50;

    SELECT TOP (@Top)
        p.Id                                                                          AS Id,
        p.AimShipperId                                                                AS AimShipperId,
        p.ConsumedByContainerId                                                       AS ContainerId,
        COALESCE(p.CustomerPartNumber, Parts.ufn_AimCustomerPartNumber(i.PartNumber))  AS CustomerPartNumber,
        p.Quantity                                                AS Quantity,
        p.LotNumber                                               AS LotNumber,
        p.PostAttempts                                            AS PostAttempts,
        p.LastPostError                                           AS LastPostError,
        CAST(p.ConsumedAt AT TIME ZONE 'UTC' AT TIME ZONE 'Eastern Standard Time'
             AS DATETIME2(3)) AS ConsumedAtEt,
        CAST(p.LastPostAttemptAt AT TIME ZONE 'UTC' AT TIME ZONE 'Eastern Standard Time'
             AS DATETIME2(3)) AS LastPostAttemptAtEt,
        DATEDIFF(MINUTE, p.ConsumedAt, SYSUTCDATETIME()) AS AgeMinutes
    FROM Lots.AimShipperIdPool p
    LEFT JOIN Lots.Container c ON c.Id = p.ConsumedByContainerId
    LEFT JOIN Parts.Item i ON i.Id = c.ItemId
    WHERE p.ConsumedAt IS NOT NULL AND p.PostedAt IS NULL
      -- Voided (0111): the container was opened for rework and this serial will never be
      -- used. It must not be posted; the container posts its NEW serial when it completes again.
      AND p.VoidedAt IS NULL
      -- Orphan guard (v1.4): no container, nothing owed. c is the LEFT JOIN above,
      -- so this also covers a dangling id, not just a NULLed one.
      AND c.Id IS NOT NULL
      -- Controlled Run Tag hold. This proc is the SINGLE query behind AimPost.retryTick,
      -- the owed-to-AIM backlog screen and alarmTick's age escalation, so excluding held
      -- serials here holds the post back in all three at once. Without this the 60s sweep
      -- posts a CRT container within a minute of completion.
      AND NOT EXISTS (
          SELECT 1
          FROM Lots.ufn_ContainerLots(p.ConsumedByContainerId) cl   -- 0119: both shapes
          JOIN Lots.Lot fgl ON fgl.Id = cl.LotId
          WHERE fgl.CrtActive = 1)
      -- v1.6 retry cut-off, applied only for the retry sweep.
      AND (ISNULL(@RetryableOnly, 0) = 0
           OR p.LastPostError IS NULL                                       -- never tried, or re-armed
           OR (p.LastPostError NOT LIKE N'AIM rejected:%'                   -- refusals are parked
               AND (p.PostAttempts < 10                                     -- first 10: every sweep
                    OR p.LastPostAttemptAt IS NULL
                    OR p.LastPostAttemptAt <= DATEADD(MINUTE, -60, SYSUTCDATETIME()))))   -- then hourly
    ORDER BY p.ConsumedAt, p.Id;
END;
GO
