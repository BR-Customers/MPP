-- ============================================================
-- Repeatable:  R__Lots_AimShipperIdPool_RefreshCustomerPart.sql
-- Author:      Blue Ridge Automation
-- Version:     1.0
-- Created:     2026-12-04
-- Description: Re-derives an owed AIM serial's customer part from the container's
--              CURRENT Item.PartNumber and puts the serial back in the retry queue.
--
--              Why it exists (2026-12-04 incident): Lots.Container_Complete stores
--              Parts.ufn_AimCustomerPartNumber(Item.PartNumber) on the pool row at
--              completion and every post re-sends that stored value. Part 19321-66V
--              -A100 was entered without the space before the last dash, so 44 boxes
--              stored '1932166VA100', AIM refused every post (338k attempts), and the
--              serials were never filed -- "Serial Number not on file" at the dock.
--              Correcting the part number afterwards reached none of them. This is
--              the audited way to carry the correction onto the boxes already made.
--
--              What it changes, on one pool row:
--                CustomerPartNumber <- Parts.ufn_AimCustomerPartNumber(current PartNumber)
--                LastPostError      <- NULL   (re-arms it: the retry sweep treats a row
--                                              with no last error as due now)
--              PostAttempts is history and is left alone.
--
--              Refuses (status row, nothing written):
--                - missing @Id / @AppUserId; no such row
--                - not used on a container (nothing to derive from)
--                - already posted, or voided
--                - nothing to do: the derived part equals the stored one AND the row
--                  is not refused by AIM (LastPostError not 'AIM rejected:%')
--              A row AIM refused with an unchanged part IS allowed: that is "retry now"
--              after the cause was fixed on AIM's side.
--
--              The shipping label is NOT reprinted here. A label printed before the
--              refresh still carries the old part in its P barcode; reprint it
--              (Lots.ShippingLabel_Reprint re-renders from the current part).
--
--              The audit row deliberately does not copy LastPostError: AIM's
--              rejection text echoes the request line, AIM token included.
--
--              All validation runs before BEGIN TRANSACTION (callers capture the
--              status row via INSERT-EXEC; see CLAUDE.md, Ignition JDBC rules).
--
-- Parameters:
--   @Id        BIGINT - Lots.AimShipperIdPool.Id
--   @AppUserId BIGINT - who made the change (Location.AppUser.Id)
--
-- Result: one row -- Status BIT, Message NVARCHAR(500).
--
-- Change Log:
--   2026-12-04 - 1.0 - Initial version.
-- ============================================================
CREATE OR ALTER PROCEDURE Lots.AimShipperIdPool_RefreshCustomerPart
    @Id        BIGINT,
    @AppUserId BIGINT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Status  BIT           = 0;
    DECLARE @Message NVARCHAR(500) = N'Unknown error';

    DECLARE @Serial      NVARCHAR(50);
    DECLARE @ContainerId BIGINT;
    DECLARE @PostedAt    DATETIME2(3);
    DECLARE @VoidedAt    DATETIME2(3);
    DECLARE @OldPart     NVARCHAR(50);
    DECLARE @LastError   NVARCHAR(500);
    DECLARE @ItemId      BIGINT;
    DECLARE @PartNumber  NVARCHAR(50);
    DECLARE @NewPart     NVARCHAR(50);
    DECLARE @WasRefused  BIT;
    DECLARE @PartChanged BIT;
    DECLARE @Activity    NVARCHAR(500);
    DECLARE @OldValue    NVARCHAR(MAX);
    DECLARE @NewValue    NVARCHAR(MAX);

    BEGIN TRY
        IF @Id IS NULL OR @AppUserId IS NULL
        BEGIN
            SET @Message = N'Required parameter missing (Id, AppUserId).';
            SELECT @Status AS Status, @Message AS Message;
            RETURN;
        END

        SELECT @Serial      = p.AimShipperId,
               @ContainerId = p.ConsumedByContainerId,
               @PostedAt    = p.PostedAt,
               @VoidedAt    = p.VoidedAt,
               @OldPart     = p.CustomerPartNumber,
               @LastError   = p.LastPostError
        FROM Lots.AimShipperIdPool p
        WHERE p.Id = @Id;

        IF @Serial IS NULL
        BEGIN
            SET @Message = N'AIM pool row not found.';
            SELECT @Status AS Status, @Message AS Message;
            RETURN;
        END

        IF @PostedAt IS NOT NULL
        BEGIN
            SET @Message = N'Shipper ID ' + @Serial + N' is already posted to AIM; nothing to refresh.';
            SELECT @Status AS Status, @Message AS Message;
            RETURN;
        END

        IF @VoidedAt IS NOT NULL
        BEGIN
            SET @Message = N'Shipper ID ' + @Serial + N' is voided; it will never be posted.';
            SELECT @Status AS Status, @Message AS Message;
            RETURN;
        END

        SELECT @ItemId = i.Id, @PartNumber = i.PartNumber
        FROM Lots.Container c
        JOIN Parts.Item i ON i.Id = c.ItemId
        WHERE c.Id = @ContainerId;

        IF @ItemId IS NULL
        BEGIN
            SET @Message = N'Shipper ID ' + @Serial + N' is not used on a container; there is no part to derive.';
            SELECT @Status AS Status, @Message AS Message;
            RETURN;
        END

        SET @NewPart     = Parts.ufn_AimCustomerPartNumber(@PartNumber);
        -- Case- and space-sensitive: the space IS the difference this proc exists for.
        SET @PartChanged = CASE WHEN @OldPart IS NULL THEN 1
                                WHEN CAST(@OldPart AS VARBINARY(200)) = CAST(@NewPart AS VARBINARY(200)) THEN 0
                                ELSE 1 END;
        SET @WasRefused  = CASE WHEN @LastError LIKE N'AIM rejected:%' THEN 1 ELSE 0 END;

        IF @PartChanged = 0 AND @WasRefused = 0
        BEGIN
            SET @Message = N'Shipper ID ' + @Serial + N' already carries ' + @NewPart
                         + N' and AIM has not refused it; nothing to refresh.';
            SELECT @Status AS Status, @Message AS Message;
            RETURN;
        END

        SET @Activity = Audit.ufn_TruncateActivity(
            N'AIM ' + @Serial + N' ' + Audit.ufn_MidDot() + N' Post-back ' + Audit.ufn_MidDot()
            + CASE WHEN @PartChanged = 1
                   THEN N' Customer part "' + ISNULL(@OldPart, N'') + N'" ' + NCHAR(8594)
                        + N' "' + @NewPart + N'"; requeued'
                   ELSE N' Requeued after AIM refusal (part unchanged: "' + @NewPart + N'")' END);
        SET @OldValue = (SELECT @Id AS AimShipperIdPoolId, @Serial AS AimShipperId,
                                @OldPart AS CustomerPartNumber, @WasRefused AS WasRefusedByAim
                         FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES);
        SET @NewValue = (SELECT @Id AS AimShipperIdPoolId, @Serial AS AimShipperId,
                                @NewPart AS CustomerPartNumber,
                                @ContainerId AS ContainerId,
                                JSON_QUERY((SELECT @ItemId AS Id, @PartNumber AS PartNumber
                                            FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS ItemId
                         FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);

        BEGIN TRANSACTION;

        UPDATE Lots.AimShipperIdPool
           SET CustomerPartNumber = @NewPart,
               LastPostError      = NULL
         WHERE Id = @Id
           AND PostedAt IS NULL
           AND VoidedAt IS NULL;

        EXEC Audit.Audit_LogConfigChange
            @AppUserId         = @AppUserId,
            @LogEntityTypeCode = N'AimShipperIdPool',
            @EntityId          = @Id,
            @LogEventTypeCode  = N'Updated',
            @Description       = @Activity,
            @OldValue          = @OldValue,
            @NewValue          = @NewValue;

        COMMIT TRANSACTION;

        SET @Status  = 1;
        SET @Message = CASE WHEN @PartChanged = 1
                            THEN N'Shipper ID ' + @Serial + N' now posts as ' + @NewPart + N'; requeued for AIM.'
                            ELSE N'Shipper ID ' + @Serial + N' requeued for AIM (part unchanged).' END;
        SELECT @Status AS Status, @Message AS Message;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        DECLARE @ErrMsg NVARCHAR(2000) = ERROR_MESSAGE();
        SET @Status  = 0;
        SET @Message = N'Failed to refresh the AIM customer part.';
        SELECT @Status AS Status, @Message AS Message;
        RAISERROR (@ErrMsg, 16, 1);
    END CATCH
END;
GO
