-- =============================================
-- File: 0049_AimIntegration/060_RefreshCustomerPart.sql
-- Desc: AimShipperIdPool_RefreshCustomerPart re-derives the stored AIM customer
--       part from the container's current part number, re-arms the row (clears
--       LastPostError), audits without copying AIM's echoed request line, and
--       refuses posted / voided / unconsumed / nothing-to-do rows.
--       (2026-12-04 incident: '1932166VA100' stored, AIM wanted '1932166V A100'.)
-- =============================================
EXEC test.BeginTestFile @FileName = N'0049_AimIntegration/060_RefreshCustomerPart.sql';
GO

-- Cleanup (idempotent; mirrors the bottom block). The pool is global and
-- part-agnostic: a blanket clear keeps this file's rows the only ones in play.
DELETE FROM Lots.AimShipperIdPool;
DELETE FROM Audit.ConfigLog WHERE Description LIKE N'%00090060_%';
DELETE tr FROM Lots.ContainerTray tr INNER JOIN Lots.Container ct ON ct.Id = tr.ContainerId
    INNER JOIN Parts.Item i ON i.Id = ct.ItemId WHERE i.PartNumber = N'TST91-66V -A100';
DELETE FROM Lots.Container WHERE ItemId IN (SELECT Id FROM Parts.Item WHERE PartNumber = N'TST91-66V -A100');
GO

DECLARE @Now DATETIME2(3) = SYSUTCDATETIME();
DECLARE @UserId BIGINT = 1;
-- The part as CORRECTED (space before the last dash). Its AIM form is 'TST9166V A100'.
IF NOT EXISTS (SELECT 1 FROM Parts.Item WHERE PartNumber = N'TST91-66V -A100')
    INSERT INTO Parts.Item (ItemTypeId, PartNumber, Description, UomId, CreatedAt, CreatedByUserId)
    VALUES (3, N'TST91-66V -A100', N'AIM refresh fixture part', 1, @Now, 1);
DECLARE @ItemId BIGINT = (SELECT Id FROM Parts.Item WHERE PartNumber = N'TST91-66V -A100');
IF NOT EXISTS (SELECT 1 FROM Parts.ContainerConfig WHERE ItemId = @ItemId AND DeprecatedAt IS NULL)
    INSERT INTO test.ContainerConfigInsert (ItemId, TraysPerContainer, PartsPerTray, IsSerialized, ClosureMethod, CreatedAt)
    VALUES (@ItemId, 1, 6, 0, N'ByCount', @Now);
DECLARE @ConfigId BIGINT = (SELECT TOP 1 Id FROM Parts.ContainerConfig WHERE ItemId = @ItemId AND DeprecatedAt IS NULL);
DECLARE @Cell BIGINT = (SELECT Id FROM Location.Location WHERE Code = N'MA1-COMPBR-AOUT');
DECLARE @O TABLE (Status BIT, Message NVARCHAR(500), NewId BIGINT);
INSERT INTO @O EXEC Lots.Container_Open
    @ItemId = @ItemId, @ContainerConfigId = @ConfigId, @CellLocationId = @Cell, @AppUserId = @UserId;
DECLARE @ContainerId BIGINT = (SELECT NewId FROM @O);

-- Row A: the incident shape -- stored WITHOUT the space, refused by AIM, many attempts.
INSERT INTO Lots.AimShipperIdPool
    (AimShipperId, FetchedAt, ConsumedAt, ConsumedByContainerId, ConsumedByUserId,
     CustomerPartNumber, Quantity, LotNumber, PostAttempts, LastPostError)
VALUES
    (N'000900601', @Now, @Now, @ContainerId, @UserId, N'TST9166VA100', 6, N'MESLTEST601', 2510,
     N'AIM rejected: POST /mes/floor/99/123456789/postserial.csv?\r\n000900601\tTST9166VA100\t6\tMESLTEST601\r\n');
DECLARE @A BIGINT = SCOPE_IDENTITY();
-- Row P: already posted.  Row V: voided.  Row U: in the pool, never used on a container.
INSERT INTO Lots.AimShipperIdPool (AimShipperId, FetchedAt, ConsumedAt, ConsumedByContainerId, ConsumedByUserId,
     CustomerPartNumber, Quantity, LotNumber, PostAttempts, PostedAt)
VALUES (N'000900602', @Now, @Now, @ContainerId, @UserId, N'TST9166VA100', 6, N'MESLTEST602', 1, @Now);
DECLARE @P BIGINT = SCOPE_IDENTITY();
INSERT INTO Lots.AimShipperIdPool (AimShipperId, FetchedAt, ConsumedAt, ConsumedByContainerId, ConsumedByUserId,
     CustomerPartNumber, Quantity, LotNumber, PostAttempts, VoidedAt, VoidedByUserId, VoidReason)
VALUES (N'000900603', @Now, @Now, @ContainerId, @UserId, N'TST9166VA100', 6, N'MESLTEST603', 3, @Now, @UserId, N'test');
DECLARE @V BIGINT = SCOPE_IDENTITY();
INSERT INTO Lots.AimShipperIdPool (AimShipperId, FetchedAt, PostAttempts)
VALUES (N'000900604', @Now, 0);
DECLARE @U BIGINT = SCOPE_IDENTITY();

DECLARE @R TABLE (Status BIT, Message NVARCHAR(500));
DECLARE @S NVARCHAR(10);

-- Guards
INSERT INTO @R EXEC Lots.AimShipperIdPool_RefreshCustomerPart @Id = NULL, @AppUserId = @UserId;
SET @S = (SELECT CAST(Status AS NVARCHAR(10)) FROM @R);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh rejects a NULL Id', @Expected = N'0', @Actual = @S;

DELETE FROM @R;
INSERT INTO @R EXEC Lots.AimShipperIdPool_RefreshCustomerPart @Id = @A, @AppUserId = NULL;
SET @S = (SELECT CAST(Status AS NVARCHAR(10)) FROM @R);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh rejects a NULL AppUserId', @Expected = N'0', @Actual = @S;

DELETE FROM @R;
INSERT INTO @R EXEC Lots.AimShipperIdPool_RefreshCustomerPart @Id = -1, @AppUserId = @UserId;
SET @S = (SELECT CAST(Status AS NVARCHAR(10)) FROM @R);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh rejects an unknown row', @Expected = N'0', @Actual = @S;

DELETE FROM @R;
INSERT INTO @R EXEC Lots.AimShipperIdPool_RefreshCustomerPart @Id = @P, @AppUserId = @UserId;
SET @S = (SELECT CAST(Status AS NVARCHAR(10)) FROM @R);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh rejects a posted row', @Expected = N'0', @Actual = @S;

DELETE FROM @R;
INSERT INTO @R EXEC Lots.AimShipperIdPool_RefreshCustomerPart @Id = @V, @AppUserId = @UserId;
SET @S = (SELECT CAST(Status AS NVARCHAR(10)) FROM @R);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh rejects a voided row', @Expected = N'0', @Actual = @S;

DELETE FROM @R;
INSERT INTO @R EXEC Lots.AimShipperIdPool_RefreshCustomerPart @Id = @U, @AppUserId = @UserId;
SET @S = (SELECT CAST(Status AS NVARCHAR(10)) FROM @R);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh rejects a row not used on a container', @Expected = N'0', @Actual = @S;

-- Refused rows changed nothing
SET @S = (SELECT CASE WHEN CustomerPartNumber = N'TST9166VA100' THEN N'1' ELSE N'0' END
          FROM Lots.AimShipperIdPool WHERE Id = @P);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh leaves a posted row untouched', @Expected = N'1', @Actual = @S;

-- The fix: row A
DELETE FROM @R;
INSERT INTO @R EXEC Lots.AimShipperIdPool_RefreshCustomerPart @Id = @A, @AppUserId = @UserId;
SET @S = (SELECT CAST(Status AS NVARCHAR(10)) FROM @R);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh succeeds on the refused incident row', @Expected = N'1', @Actual = @S;

SET @S = (SELECT CASE WHEN CAST(CustomerPartNumber AS VARBINARY(200)) = CAST(N'TST9166V A100' AS VARBINARY(200))
                      THEN N'1' ELSE N'0' END FROM Lots.AimShipperIdPool WHERE Id = @A);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh stores the part derived from the current part number (space kept)',
    @Expected = N'1', @Actual = @S;

SET @S = (SELECT CASE WHEN LastPostError IS NULL THEN N'1' ELSE N'0' END FROM Lots.AimShipperIdPool WHERE Id = @A);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh clears LastPostError (re-armed)', @Expected = N'1', @Actual = @S;

SET @S = (SELECT CAST(PostAttempts AS NVARCHAR(10)) FROM Lots.AimShipperIdPool WHERE Id = @A);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh keeps PostAttempts as history', @Expected = N'2510', @Actual = @S;

SET @S = (SELECT CASE WHEN PostedAt IS NULL AND VoidedAt IS NULL THEN N'1' ELSE N'0' END
          FROM Lots.AimShipperIdPool WHERE Id = @A);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh leaves the row owed (not posted, not voided)', @Expected = N'1', @Actual = @S;

SET @S = (SELECT CAST(COUNT(*) AS NVARCHAR(10)) FROM Audit.ConfigLog
          WHERE Description LIKE N'%000900601%' AND Description LIKE N'%TST9166VA100%'
            AND Description LIKE N'%TST9166V A100%' AND EntityId = @A);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh writes one audit row naming the serial, old and new part',
    @Expected = N'1', @Actual = @S;

SET @S = (SELECT CAST(COUNT(*) AS NVARCHAR(10)) FROM Audit.ConfigLog
          WHERE EntityId = @A AND Description LIKE N'%000900601%'
            AND (ISNULL(OldValue, N'') LIKE N'%/mes/floor/%' OR ISNULL(NewValue, N'') LIKE N'%/mes/floor/%'
                 OR Description LIKE N'%/mes/floor/%'));
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh audit carries no AIM request line (no token)',
    @Expected = N'0', @Actual = @S;

SET @S = (SELECT CASE WHEN JSON_VALUE(NewValue, N'$.ItemId.PartNumber') = N'TST91-66V -A100' THEN N'1' ELSE N'0' END
          FROM Audit.ConfigLog WHERE EntityId = @A AND Description LIKE N'%000900601%');
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh audit NewValue resolves the item', @Expected = N'1', @Actual = @S;

-- Nothing to do: same part, not refused
DELETE FROM @R;
INSERT INTO @R EXEC Lots.AimShipperIdPool_RefreshCustomerPart @Id = @A, @AppUserId = @UserId;
SET @S = (SELECT CAST(Status AS NVARCHAR(10)) FROM @R);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh refuses a no-op (part current, not refused)', @Expected = N'0', @Actual = @S;

-- Refused again with the part already right: allowed, as "retry now"
UPDATE Lots.AimShipperIdPool SET LastPostError = N'AIM rejected: Blanket not found' WHERE Id = @A;
DELETE FROM @R;
INSERT INTO @R EXEC Lots.AimShipperIdPool_RefreshCustomerPart @Id = @A, @AppUserId = @UserId;
SET @S = (SELECT CAST(Status AS NVARCHAR(10)) FROM @R);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh requeues a refused row whose part is already right', @Expected = N'1', @Actual = @S;
SET @S = (SELECT CASE WHEN LastPostError IS NULL THEN N'1' ELSE N'0' END FROM Lots.AimShipperIdPool WHERE Id = @A);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh requeue clears LastPostError', @Expected = N'1', @Actual = @S;

-- A transport failure (not a refusal) with the part right is NOT re-armed by hand:
-- the retry sweep's backoff owns it.
UPDATE Lots.AimShipperIdPool SET LastPostError = N'java.net.SocketTimeoutException: Read timed out' WHERE Id = @A;
DELETE FROM @R;
INSERT INTO @R EXEC Lots.AimShipperIdPool_RefreshCustomerPart @Id = @A, @AppUserId = @UserId;
SET @S = (SELECT CAST(Status AS NVARCHAR(10)) FROM @R);
EXEC test.Assert_IsEqual @TestName = N'[0049] Refresh refuses a timed-out row whose part is already right', @Expected = N'0', @Actual = @S;
GO

EXEC test.EndTestFile;
GO

-- Cleanup (idempotent; mirrors the top block).
DELETE FROM Lots.AimShipperIdPool;
DELETE FROM Audit.ConfigLog WHERE Description LIKE N'%00090060_%';
DELETE tr FROM Lots.ContainerTray tr INNER JOIN Lots.Container ct ON ct.Id = tr.ContainerId
    INNER JOIN Parts.Item i ON i.Id = ct.ItemId WHERE i.PartNumber = N'TST91-66V -A100';
DELETE FROM Lots.Container WHERE ItemId IN (SELECT Id FROM Parts.Item WHERE PartNumber = N'TST91-66V -A100');
GO
