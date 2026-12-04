-- =============================================
-- File: 0049_AimIntegration/070_ListUnposted_retry_cutoff.sql
-- Desc: ListUnposted v1.6 retry cut-off. @RetryableOnly = 1 (the retry sweep)
--       returns only rows DUE for another attempt: never tried / re-armed; or a
--       non-refusal failure with < 10 attempts or none in the last hour. A row AIM
--       REFUSED ('AIM rejected:%') is parked. The default (@RetryableOnly = 0,
--       the screen / tile / alarm) still lists every owed row, parked included.
--       (2026-12-04: 44 refused serials were re-sent every minute for weeks.)
-- =============================================
EXEC test.BeginTestFile @FileName = N'0049_AimIntegration/070_ListUnposted_retry_cutoff.sql';
GO

-- Cleanup (idempotent, run before AND after). The pool is global.
DELETE FROM Lots.AimShipperIdPool;
DELETE FROM Lots.Container WHERE ItemId IN (SELECT Id FROM Parts.Item WHERE PartNumber = N'AIM-RETRY-FK');
GO

DECLARE @Now DATETIME2(3) = SYSUTCDATETIME();
IF NOT EXISTS (SELECT 1 FROM Parts.Item WHERE PartNumber = N'AIM-RETRY-FK')
    INSERT INTO Parts.Item (ItemTypeId, PartNumber, Description, UomId, CreatedAt, CreatedByUserId)
    VALUES (3, N'AIM-RETRY-FK', N'AIM retry cut-off fixture part', 1, @Now, 1);
DECLARE @Item BIGINT = (SELECT Id FROM Parts.Item WHERE PartNumber = N'AIM-RETRY-FK');
IF NOT EXISTS (SELECT 1 FROM Parts.ContainerConfig WHERE ItemId = @Item AND DeprecatedAt IS NULL)
    INSERT INTO test.ContainerConfigInsert (ItemId, TraysPerContainer, PartsPerTray, IsSerialized, ClosureMethod, CreatedAt)
    VALUES (@Item, 1, 15, 0, N'ByCount', @Now);
DECLARE @Config BIGINT = (SELECT TOP 1 Id FROM Parts.ContainerConfig WHERE ItemId = @Item AND DeprecatedAt IS NULL);
DECLARE @Cell BIGINT = (SELECT Id FROM Location.Location WHERE Code = N'MA1-COMPBR-AOUT');
DECLARE @O TABLE (Status BIT, Message NVARCHAR(500), NewId BIGINT);
INSERT INTO @O EXEC Lots.Container_Open
    @ItemId = @Item, @ContainerConfigId = @Config, @CellLocationId = @Cell, @AppUserId = 1;
DECLARE @C BIGINT = (SELECT NewId FROM @O);

-- One row per case. All consumed on the live container, none posted or voided.
INSERT INTO Lots.AimShipperIdPool
    (AimShipperId, FetchedAt, ConsumedAt, ConsumedByContainerId, ConsumedByUserId,
     CustomerPartNumber, Quantity, LotNumber, PostAttempts, LastPostAttemptAt, LastPostError)
VALUES
    -- NEW: never tried                                  -> due
    (N'000900701', @Now, @Now, @C, 1, N'P1', 6, N'L701',    0, NULL, NULL),
    -- REFUSED by AIM, few attempts                      -> parked
    (N'000900702', @Now, @Now, @C, 1, N'P1', 6, N'L702',    2, DATEADD(MINUTE, -1,  @Now), N'AIM rejected: POST /mes/floor/99/x/postserial.csv?...'),
    -- REFUSED by AIM, an hour+ ago, many attempts       -> still parked (refusals never auto-retry)
    (N'000900703', @Now, @Now, @C, 1, N'P1', 6, N'L703', 2510, DATEADD(MINUTE, -120, @Now), N'AIM rejected: Blanket not found'),
    -- TIMEOUT, 3 attempts, 1 min ago                    -> due (first 10 every sweep)
    (N'000900704', @Now, @Now, @C, 1, N'P1', 6, N'L704',    3, DATEADD(MINUTE, -1,  @Now), N'java.net.SocketTimeoutException: Read timed out'),
    -- TIMEOUT, 50 attempts, 5 min ago                   -> backing off
    (N'000900705', @Now, @Now, @C, 1, N'P1', 6, N'L705',   50, DATEADD(MINUTE, -5,  @Now), N'java.net.SocketTimeoutException: Read timed out'),
    -- TIMEOUT, 50 attempts, 90 min ago                  -> due (hourly)
    (N'000900706', @Now, @Now, @C, 1, N'P1', 6, N'L706',   50, DATEADD(MINUTE, -90, @Now), N'HTTP 403: Not logged in - AIM Mobility must be restarted.'),
    -- RE-ARMED after a refusal (error cleared), 2510 attempts -> due now
    (N'000900707', @Now, @Now, @C, 1, N'P1', 6, N'L707', 2510, DATEADD(MINUTE, -1,  @Now), NULL),
    -- Exactly 10 attempts, 59 min ago                   -> backing off (boundary)
    (N'000900708', @Now, @Now, @C, 1, N'P1', 6, N'L708',   10, DATEADD(MINUTE, -59, @Now), N'java.net.ConnectException: Connection refused'),
    -- 9 attempts, 1 min ago                             -> due (boundary)
    (N'000900709', @Now, @Now, @C, 1, N'P1', 6, N'L709',    9, DATEADD(MINUTE, -1,  @Now), N'java.net.ConnectException: Connection refused');

DECLARE @L TABLE (Id BIGINT, AimShipperId NVARCHAR(50), ContainerId BIGINT,
                  CustomerPartNumber NVARCHAR(50), Quantity INT, LotNumber NVARCHAR(50),
                  PostAttempts INT, LastPostError NVARCHAR(500),
                  ConsumedAtEt DATETIME2(3), LastPostAttemptAtEt DATETIME2(3), AgeMinutes INT);
DECLARE @S NVARCHAR(400);

-- Default: every owed row, parked ones included (the screen and the alarm see them).
INSERT INTO @L EXEC Lots.AimShipperIdPool_ListUnposted @Top = 50;
SET @S = (SELECT CAST(COUNT(*) AS NVARCHAR(10)) FROM @L);
EXEC test.Assert_IsEqual @TestName = N'[0049] ListUnposted default lists every owed row (9)', @Expected = N'9', @Actual = @S;
SET @S = (SELECT CAST(COUNT(*) AS NVARCHAR(10)) FROM @L WHERE AimShipperId IN (N'000900702', N'000900703'));
EXEC test.Assert_IsEqual @TestName = N'[0049] ListUnposted default still lists AIM-refused rows', @Expected = N'2', @Actual = @S;

-- Explicit 0 behaves as the default.
DELETE FROM @L;
INSERT INTO @L EXEC Lots.AimShipperIdPool_ListUnposted @Top = 50, @RetryableOnly = 0;
SET @S = (SELECT CAST(COUNT(*) AS NVARCHAR(10)) FROM @L);
EXEC test.Assert_IsEqual @TestName = N'[0049] ListUnposted @RetryableOnly = 0 lists every owed row', @Expected = N'9', @Actual = @S;

-- Retry sweep: only the due rows.
DELETE FROM @L;
INSERT INTO @L EXEC Lots.AimShipperIdPool_ListUnposted @Top = 50, @RetryableOnly = 1;
SET @S = (SELECT STRING_AGG(RIGHT(AimShipperId, 3), N',') WITHIN GROUP (ORDER BY AimShipperId) FROM @L);
EXEC test.Assert_IsEqual @TestName = N'[0049] ListUnposted @RetryableOnly = 1 returns exactly the due rows',
    @Expected = N'701,704,706,707,709', @Actual = @S;

SET @S = (SELECT CAST(COUNT(*) AS NVARCHAR(10)) FROM @L WHERE LastPostError LIKE N'AIM rejected:%');
EXEC test.Assert_IsEqual @TestName = N'[0049] retry sweep never sees an AIM-refused row', @Expected = N'0', @Actual = @S;

-- Re-arming a parked row (what RefreshCustomerPart does) makes it due again.
UPDATE Lots.AimShipperIdPool SET LastPostError = NULL WHERE AimShipperId = N'000900703';
DELETE FROM @L;
INSERT INTO @L EXEC Lots.AimShipperIdPool_ListUnposted @Top = 50, @RetryableOnly = 1;
SET @S = (SELECT CAST(COUNT(*) AS NVARCHAR(10)) FROM @L WHERE AimShipperId = N'000900703');
EXEC test.Assert_IsEqual @TestName = N'[0049] a re-armed row (error cleared) is due again', @Expected = N'1', @Actual = @S;

-- A refused row that fails again only re-parks: RecordPostResult writes the new
-- refusal and the next sweep skips it.
DECLARE @Id703 BIGINT = (SELECT Id FROM Lots.AimShipperIdPool WHERE AimShipperId = N'000900703');
DECLARE @RR TABLE (Status BIT, Message NVARCHAR(500));
INSERT INTO @RR EXEC Lots.AimShipperIdPool_RecordPostResult
    @Id = @Id703, @Success = 0, @Error = N'AIM rejected: still wrong';
DELETE FROM @L;
INSERT INTO @L EXEC Lots.AimShipperIdPool_ListUnposted @Top = 50, @RetryableOnly = 1;
SET @S = (SELECT CAST(COUNT(*) AS NVARCHAR(10)) FROM @L WHERE AimShipperId = N'000900703');
EXEC test.Assert_IsEqual @TestName = N'[0049] a re-armed row refused again is parked again', @Expected = N'0', @Actual = @S;

-- @Top still caps the retry list.
DELETE FROM @L;
INSERT INTO @L EXEC Lots.AimShipperIdPool_ListUnposted @Top = 2, @RetryableOnly = 1;
SET @S = (SELECT CAST(COUNT(*) AS NVARCHAR(10)) FROM @L);
EXEC test.Assert_IsEqual @TestName = N'[0049] ListUnposted @Top caps the retry list', @Expected = N'2', @Actual = @S;
GO

EXEC test.EndTestFile;
GO

DELETE FROM Lots.AimShipperIdPool;
DELETE FROM Lots.Container WHERE ItemId IN (SELECT Id FROM Parts.Item WHERE PartNumber = N'AIM-RETRY-FK');
GO
